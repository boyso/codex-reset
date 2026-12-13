import Foundation
import AppKit
import CryptoKit

/// 一条日志：同时保存中英文，展示时按当前语言渲染（切换语言后旧日志也会跟随切换）
struct LogEntry {
    let time: Date
    let zh: String
    let en: String
    var resetWindow: UsageResetEvent? = nil
    /// 按当前语言取展示文案
    var display: String { display(using: TimePresentation()) }

    func display(using dates: TimePresentation) -> String {
        guard let resetWindow else { return L(zh, en) }
        let start = dates.dateAndTime(resetWindow.windowStart)
        let next = dates.dateAndTime(resetWindow.nextResetAt)
        return L("记录用量窗口：\(start) 开始，下次重置 \(next)（用量 \(Int(resetWindow.usedPercent))%）",
                 "Recorded usage window: start \(start), next reset \(next) (usage \(Int(resetWindow.usedPercent))%)")
    }
}

/// 全局应用状态与编排：连接 app-server → 轮询用量 → 定位暂停线程 → 到点自动继续
@MainActor
final class AppModel: ObservableObject {
    @Published var connectionMode: String = "connecting"
    @Published var rateLimits: AccountRateLimits?
    @Published var quotaIsStale = false
    @Published var lastError: String?
    /// 所有因用量暂停的对话（最新在前）
    @Published var pausedThreads: [PausedThread] = []
    /// 所有对话（含未暂停），可按项目勾选任意对话参与自动继续
    @Published var allThreads: [PausedThread] = []
    /// 勾选、需要在恢复后自动继续的对话
    @Published var selectedThreadIds: Set<String> = [] {
        didSet {
            preferences.set(Array(selectedThreadIds).sorted(), forKey: selectionKey)
            client?.revokeQueuedSubmissions()
        }
    }
    @Published var logLines: [LogEntry] = []
    @Published var autoContinue: Bool {
        didSet {
            preferences.set(autoContinue, forKey: "autoContinue")
            client?.revokeQueuedSubmissions()
        }
    }
    @Published var continueCommand: String {
        didSet {
            preferences.set(continueCommand, forKey: "continueCommand")
            client?.revokeQueuedSubmissions()
        }
    }
    @Published var isWorking = false
    /// 语言设置：system / zh / en（切换后写回 UserDefaults 并通过 objectWillChange 触发界面刷新）
    @Published var language: String {
        didSet {
            preferences.set(language, forKey: "language")
            // 默认指令跟随语言：仅当指令仍为内置默认值（继续/Continue）时自动同步切换，用户自定义指令不受影响
            if continueCommand == "继续" || continueCommand == "Continue" {
                continueCommand = L("继续", "Continue")
            }
        }
    }
    /// 5 小时窗口时间线（每次用量重置记录一个点）
    @Published var resetHistory: [UsageResetEvent] = []
    @Published private(set) var presentationRevision = 0

    private let recoveryJournalURL: URL?
    private let preferences: UserDefaults
    private let presentationCenter: NotificationCenter
    private var selectionKey: String { "selectedThreadIds." + Self.contextHash(codexHome) }
    private lazy var recovery: RecoveryCoordinator = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CodexResetRDZ/Recovery", isDirectory: true)
        let coordinator = RecoveryCoordinator(journal: RecoveryJournal(url: recoveryJournalURL ?? base.appendingPathComponent(Self.contextHash(codexHome) + ".json")))
        coordinator.onStatus = { [weak self] phase in self?.reportRecovery(phase) }
        return coordinator
    }()
    private var lastRecoveryPhase: RecoveryPhase?

    nonisolated private static func contextHash(_ context: String) -> String {
        SHA256.hash(data: Data(context.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    let codexHome: String
    let manager: AppServerManager
    private let reader: SQLiteReader
    private let engine: AutoContinueEngine
    private var client: AppServerClient?
    private var snapshotClient: AppServerClient?
    private var timer: Timer?
    private var quotaDeadlineTimer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var timeZoneObserver: NSObjectProtocol?
    private var localeObserver: NSObjectProtocol?
    private var refreshGeneration = 0
    private var quotaEpoch = 0
    private var quotaReadInFlight = false
    private var quotaRefreshPending = false
    private var isUpgradingSocket = false
    private var isReconnecting = false
    private var automaticRecoveryAllowed = true
    private var reconnectAttempts = 0
    private var started = false

    init(codexHome: String = AppModel.defaultCodexHome(), preferences: UserDefaults = .standard,
         recoveryJournalURL: URL? = nil, presentationCenter: NotificationCenter = .default) {
        self.recoveryJournalURL = recoveryJournalURL
        self.preferences = preferences
        self.presentationCenter = presentationCenter
        let canonicalHome = URL(fileURLWithPath: codexHome, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath().path
        self.codexHome = canonicalHome
        self.manager = AppServerManager(codexHome: canonicalHome)
        self.reader = SQLiteReader(codexHome: canonicalHome)
        self.engine = AutoContinueEngine(codexHome: canonicalHome)
        self.autoContinue = preferences.object(forKey: "autoContinue") as? Bool ?? false
        self.continueCommand = preferences.string(forKey: "continueCommand") ?? L("继续", "Continue")
        self.language = preferences.string(forKey: "language") ?? "system"
        engine.onLog = { [weak self] zh, en in
            Task { @MainActor in self?.appendLog(zh, en) }
        }
        selectedThreadIds = Set(preferences.stringArray(forKey: selectionKey) ?? [])
        loadResetHistory()
    }

    nonisolated static func defaultCodexHome() -> String {
        if let home = ProcessInfo.processInfo.environment["CODEX_HOME"], !home.isEmpty {
            return home
        }
        return NSHomeDirectory() + "/.codex"
    }

    // MARK: - 启动

    func start() {
        guard !started else { return }
        started = true
        observePresentationChanges()
        appendLog("CodexReset 启动，CODEX_HOME=\(codexHome)", "CodexReset started, CODEX_HOME=\(codexHome)")
        // 暂停对话列表来自本地 sqlite，不依赖 app-server，立即加载
        refreshPausedThreads()
        refreshAllThreads()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.reconnectAttempts = 0
                self?.refreshNow()
            }
        }
        Task { await connectAndBegin() }
    }

    func observePresentationChanges() {
        guard timeZoneObserver == nil, localeObserver == nil else { return }
        let center = presentationCenter
        for name in [NSNotification.Name.NSSystemTimeZoneDidChange, NSLocale.currentLocaleDidChangeNotification] {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.presentationRevision &+= 1 }
            }
            if name == NSNotification.Name.NSSystemTimeZoneDidChange {
                timeZoneObserver = observer
            } else {
                localeObserver = observer
            }
        }
    }

    private func removePresentationObservers() {
        let center = presentationCenter
        if let timeZoneObserver { center.removeObserver(timeZoneObserver) }
        if let localeObserver { center.removeObserver(localeObserver) }
        timeZoneObserver = nil
        localeObserver = nil
    }

    func connectAndBegin() async {
        // 1) Prefer the existing desktop control socket when compatible.
        if let desktop = try? manager.connectToDesktopControl() {
            client = desktop
            do {
                try await desktop.initialize()
                observeNotifications(from: desktop)
                connectionMode = "desktop-control"
                appendLog("已连接桌面 Codex app-server（remote-control）", "Connected to the desktop Codex app-server (remote-control)")
            } catch {
                appendLog("桌面 control 初始化失败，改用独立实例: \(error)", "Desktop control init failed; falling back to a standalone instance: \(error)")
                desktop.close()
                client = nil
                await startOwnServerFallback()
            }
        } else {
            await startOwnServerFallback()
        }
        startPolling()
    }

    /// 无头查询：连接、读取用量与暂停线程并打印
    func runHeadlessQuery() async {
        automaticRecoveryAllowed = false
        await connectAndBegin()
        // 轮询等待用量返回（最多 20 秒）
        for _ in 0..<20 {
            if rateLimits != nil || connectionMode == "none" { break }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        print("mode=\(connectionMode)")
        print("lastError=\(lastError ?? "nil")")
        if let rl = rateLimits {
            print("plan=\(rl.rateLimits.planType ?? "?")")
            print("availability=\(rl.availability) stale=\(quotaIsStale)")
            for (index, window) in rl.rateLimits.windows.enumerated() {
                print("window[\(index)].usedPercent=\(window.usedPercent) resetsAt=\(window.resetsAt.map(String.init) ?? "unknown") windowMins=\(window.windowDurationMins.map(String.init) ?? "unknown")")
            }
            print("reached=\(rl.rateLimits.rateLimitReachedType ?? "nil") credits=\(rl.rateLimits.credits?.balance ?? "nil")")
        } else {
            print("availability=unknown stale=false")
        }
        refreshPausedThreads()
        print("pausedCount=\(pausedThreads.count)")
        manager.stopOwnServer()
    }

    /// 无头模式：连接后立即继续指定线程，打印结果
    func runHeadlessContinue(threadId: String) async {
        automaticRecoveryAllowed = false
        await connectAndBegin()
        await reconcileRecovery(manual: true, explicitThreadId: threadId)
        print("continueResult=\(lastRecoveryPhase == .confirmed)")
        if lastRecoveryPhase == .uncertain { print("Outcome uncertain; inspect the original thread. No automatic resend will occur.") }
        fflush(stdout)
        // A private server must stay alive while its accepted task runs. Exiting
        // immediately after turn/start would terminate the resumed work.
        while manager.mode == .ownServer && engine.hasOutstandingTurns && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            if let client { await engine.reconcileOutstanding(client: client) }
        }
        manager.stopOwnServer()
    }

    /// 退出：清理自起的 app-server 子进程
    func quit() {
        timer?.invalidate()
        quotaDeadlineTimer?.invalidate()
        client?.close()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        removePresentationObservers()
        manager.stopOwnServer()
        NSApp.terminate(nil)
    }

    /// 收到终止信号时的清理（launchd 停止 / kill）
    func stopAndExit() {
        timer?.invalidate()
        quotaDeadlineTimer?.invalidate()
        client?.close()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        removePresentationObservers()
        manager.stopOwnServer()
        exit(0)
    }

    private func startOwnServerFallback() async {
        do {
            let own = try manager.startOwnServer()
            client = own
            do {
                try await own.initialize()
                observeNotifications(from: own)
                connectionMode = "own-server"
                appendLog("已自起独立 app-server 实例", "Started a standalone app-server instance")
            } catch {
                own.close()
                client = nil
                connectionMode = "none"
                appendLog("独立 app-server 初始化失败: \(error)", "Standalone app-server init failed: \(error)")
            }
        } catch {
            connectionMode = "none"
            let zhMsg = "app-server 启动失败: \(error)"
            let enMsg = "app-server failed to start: \(error)"
            lastError = L(zhMsg, enMsg)
            appendLog(zhMsg, enMsg)
        }
    }

    private func startPolling() {
        refreshNow()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshNow() }
        }
    }

    // MARK: - 刷新

    /// 刷新用量与暂停列表（暂停列表本地读取，不依赖 app-server 连接）
    func refreshNow() {
        if automaticRecoveryAllowed { refreshPausedThreads() }
        // 全部对话列表同样定时刷新，对话标题保持最新（在 Codex 里重命名后自动跟上）
        if automaticRecoveryAllowed { refreshAllThreads() }
        guard let client else {
            if automaticRecoveryAllowed { scheduleReconnect() }
            return
        }
        checkControlSocketUpgrade()
        requestRateLimits(from: client)
    }

    /// 检测到 remote_control socket 出现时，自动从独立实例切换到桌面 app-server
    private func checkControlSocketUpgrade() {
        guard connectionMode != "desktop-control", !isUpgradingSocket, !isReconnecting, !isWorking, !engine.hasOutstandingTurns else { return }
        guard manager.controlSocketExists(),
              let desktop = try? manager.connectToDesktopControl() else { return }
        isUpgradingSocket = true
        let source = client
        Task {
            defer { isUpgradingSocket = false }
            do {
                try await desktop.initialize()
                guard client === source, connectionMode != "desktop-control", !isWorking, !engine.hasOutstandingTurns else {
                    desktop.close()
                    return
                }
                let old = client
                client = desktop
                observeNotifications(from: desktop)
                refreshGeneration += 1
                quotaEpoch += 1
                quotaIsStale = rateLimits != nil
                snapshotClient = nil
                resetTracker.clear()
                connectionMode = "desktop-control"
                appendLog("检测到 Codex remote-control socket，已切换到桌面 app-server 通道",
                          "Detected the Codex remote-control socket; switched to the desktop app-server channel")
                old?.close()
                manager.stopOwnServer()
                requestRateLimits(from: desktop)
            } catch {
                desktop.close()
                appendLog("连接桌面 control socket 失败: \(error)", "Failed to connect to the desktop control socket: \(error)")
            }
        }
    }

    private func requestRateLimits(from client: AppServerClient) {
        guard !quotaReadInFlight else {
            quotaRefreshPending = true
            return
        }
        quotaReadInFlight = true
        refreshGeneration += 1
        let generation = refreshGeneration
        Task { await refreshRateLimits(client: client, generation: generation) }
    }

    private func finishQuotaRead() {
        quotaReadInFlight = false
        guard quotaRefreshPending else { return }
        quotaRefreshPending = false
        if let client { requestRateLimits(from: client) }
    }

    private func observeNotifications(from client: AppServerClient) {
        client.onNotification = { [weak self, weak client] method, params in
            Task { @MainActor in
                guard let self, let client, self.client === client else { return }
                if method.hasSuffix("/requestApproval") {
                    self.appendLog("继续轮次需要权限确认；未授予任何权限", "Continuation requires permission review; no approval was granted")
                    if !self.automaticRecoveryAllowed { print("Permission review required; no approval was granted. Inspect the original thread.") }
                }
                await self.engine.observe(method: method, params: params, client: client)
                guard method == "account/updated" || method == "account/rateLimits/updated" else { return }
                client.revokeQueuedSubmissions()
                if method == "account/updated" {
                    self.refreshGeneration += 1
                    self.quotaEpoch += 1
                    self.rateLimits = nil
                    self.snapshotClient = nil
                    self.quotaIsStale = false
                    self.lastError = nil
                    self.resetTracker.clear()
                }
                self.requestRateLimits(from: client)
            }
        }
    }

    private func refreshRateLimits(client: AppServerClient, generation: Int) async {
        defer { finishQuotaRead() }
        do {
            let rl = try await client.requestDecoded("account/rateLimits/read", as: AccountRateLimits.self, timeoutSeconds: 20)
            guard self.client === client, refreshGeneration == generation else { return }
            let previous = snapshotClient === client ? rateLimits : nil
            if let previous, !rl.hasSameCapabilities(as: previous) {
                quotaEpoch += 1
                resetTracker.clear()
            }
            if !AutoContinueEngine.quotaAllowsRecovery(rl) { client.revokeQueuedSubmissions() }
            rateLimits = rl
            scheduleQuotaDeadline(rl)
            snapshotClient = client
            quotaIsStale = rl.hasExpiredWindow(at: Date())
            lastError = nil
            reconnectAttempts = 0
            await engine.reconcileOutstanding(client: client)
            checkRecovery(rl, after: previous)
            trackWindowReset(rl)
        } catch {
            guard self.client === client, refreshGeneration == generation else { return }
            client.revokeQueuedSubmissions()
            quotaIsStale = rateLimits != nil
            lastError = "读取用量失败: \(error)"
            appendLog("读取用量失败: \(error)", "Failed to read usage: \(error)")
            // A slow quota request must never terminate a running private turn.
            if error is TransportError || (error is AppServerRequestTimeout && !engine.hasOutstandingTurns && !isWorking) {
                scheduleReconnect()
            }
        }
    }

    /// The normal 30-second refresh handles distant deadlines. Near a known reset,
    /// request one authoritative snapshot promptly; a timer never authorizes dispatch.
    private func scheduleQuotaDeadline(_ snapshot: AccountRateLimits) {
        quotaDeadlineTimer?.invalidate()
        quotaDeadlineTimer = nil
        let windows = [snapshot.rateLimits.primary, snapshot.rateLimits.secondary].compactMap { $0 }
        guard automaticRecoveryAllowed,
              let reset = windows.filter({ $0.usedPercent == 100 }).compactMap(\.resetsAt).max() else { return }
        let delay = TimePresentation.remainingSeconds(until: reset, now: Date()) + 1
        guard delay > 0, delay < 30 else { return }
        quotaDeadlineTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.refreshNow() }
        }
    }

    private func scheduleReconnect() {
        guard !isReconnecting else { return }
        isReconnecting = true
        reconnectAttempts += 1
        quotaEpoch += 1
        refreshGeneration += 1
        client?.close()
        manager.stopOwnServer()
        client = nil
        snapshotClient = nil
        resetTracker.clear()
        connectionMode = "connecting"
        Task {
            try? await Task.sleep(nanoseconds: UInt64(reconnectAttempts == 1 ? 2 : 30) * 1_000_000_000)
            isReconnecting = false
            await connectAndBegin()
        }
    }

    // MARK: - 用量历史（5h 窗口时间线）

    private var resetTracker = FiveHourResetTracker()

    /// 检测 5 小时窗口重置：resetsAt 变化即记录一个新窗口点
    private func trackWindowReset(_ rl: AccountRateLimits) {
        if let event = resetTracker.observe(rl, now: Int(Date().timeIntervalSince1970)) {
            appendResetEvent(windowStart: event.start, nextResetAt: event.next, usedPercent: event.used)
        }
    }

    /// 追加一个窗口点并持久化（保留最近 200 条）
    private func appendResetEvent(windowStart: Int, nextResetAt: Int, usedPercent: Double) {
        let evt = UsageResetEvent(
            windowStart: CodexTimestamp.seconds(windowStart),
            nextResetAt: CodexTimestamp.seconds(nextResetAt),
            usedPercent: usedPercent
        )
        resetHistory.insert(evt, at: 0)
        if resetHistory.count > 200 {
            resetHistory.removeLast(resetHistory.count - 200)
        }
        saveResetHistory()
        logLines.append(LogEntry(time: Date(), zh: "", en: "", resetWindow: evt))
        if logLines.count > 100 { logLines.removeFirst(logLines.count - 100) }
    }

    private func loadResetHistory() {
        guard let data = preferences.data(forKey: "usageResetHistory"),
              let history = try? JSONDecoder().decode([UsageResetEvent].self, from: data) else {
            return
        }
        resetHistory = history
    }

    private func saveResetHistory() {
        if let data = try? JSONEncoder().encode(resetHistory) {
            preferences.set(data, forKey: "usageResetHistory")
        }
    }

    /// 刷新暂停对话列表（不自动勾选；勾选完全由用户控制）
    func refreshPausedThreads() {
        pausedThreads = reader.usageLimitedThreads()
    }

    /// 刷新「全部对话」列表（面板每次打开时调用）
    func refreshAllThreads() {
        allThreads = reader.allThreads()
    }

    /// Reconcile current availability rather than depending on a reset edge.
    private func checkRecovery(_ rl: AccountRateLimits, after previous: AccountRateLimits?) {
        guard automaticRecoveryAllowed, autoContinue else { return }
        guard AutoContinueEngine.quotaAllowsRecovery(rl) else {
            if !selectedThreadIds.isEmpty { reportRecovery(.waiting) }
            return
        }
        Task { await reconcileRecovery() }
    }

    func reconcileRecovery(using injectedClient: AppServerRPC? = nil, manual: Bool = false, explicitThreadId: String? = nil) async {
        let targets = explicitThreadId.map { Set([$0]) } ?? selectedThreadIds
        guard !isWorking, manual || (automaticRecoveryAllowed && autoContinue), !targets.isEmpty, let client = injectedClient ?? client else { return }
        let sourceIsCurrent = { [weak self] in injectedClient != nil || self?.client === client }
        isWorking = true
        defer { isWorking = false }
        let epoch = quotaEpoch
        do {
            let identity = try await client.call("account/read")
            guard let accountId = AutoContinueEngine.accountId(from: identity),
                  let userId = AutoContinueEngine.userId(from: identity) else {
                appendLog("账户或协议版本无法验证；自动继续已推迟", "Account ownership or protocol version cannot be verified; continuation deferred")
                return
            }
            let context = Self.contextHash(codexHome + "\n" + accountId)
            let candidates = targets.sorted().compactMap {
                reader.recoveryCandidate(threadId: $0, accountId: accountId, userId: userId, context: context, manual: manual)
            }
            guard !candidates.isEmpty else {
                appendLog("没有可验证的待恢复中断", "No verified eligible interruption; check selection and thread ownership")
                return
            }
            await recovery.reconcile(candidates: candidates,
                enabled: { [weak self] in
                    guard let self else { return false }
                    return (manual || self.autoContinue) && sourceIsCurrent() && self.quotaEpoch == epoch
                }, selected: { [weak self] in explicitThreadId.map { Set([$0]) } ?? self?.selectedThreadIds ?? [] },
                command: { [weak self] in self?.continueCommand ?? "" },
                eligible: { [weak self] candidate in
                    self?.reader.recoveryCandidate(threadId: candidate.episode.threadId, accountId: accountId, userId: userId, context: context, manual: manual) == candidate
                }, quota: { [weak self] in
                    guard let self, sourceIsCurrent(), self.quotaEpoch == epoch else { return false }
                    do {
                        let currentIdentity = try await client.call("account/read")
                        guard AutoContinueEngine.accountId(from: currentIdentity) == accountId,
                              AutoContinueEngine.userId(from: currentIdentity) == userId else { return false }
                        let response = try await client.call("account/rateLimits/read")
                        return sourceIsCurrent() && self.quotaEpoch == epoch && AutoContinueEngine.quotaAllowsRecovery(response)
                    } catch { return false }
                }, submit: { [weak self] candidate, command, allowed in
                    guard let self else { return .deferred }
                    return await self.engine.submit(client: client, candidate: candidate, command: command, accountId: accountId, userId: userId, manual: manual, allowed: allowed)
                })
        } catch {
            appendLog("协议检查失败，未发送指令", "Protocol check failed; no command submitted")
        }
    }

    private func reportRecovery(_ phase: RecoveryPhase) {
        guard phase != lastRecoveryPhase else { return }
        lastRecoveryPhase = phase
        switch phase {
        case .pending: appendLog("恢复待处理", "Recovery pending")
        case .waiting: appendLog("等待已确认可用的配额或对话状态", "Waiting for confirmed quota or eligible thread state")
        case .eligible: appendLog("配额已确认可用，恢复已排队", "Quota availability verified; recovery queued")
        case .inFlight: appendLog("正在检查并提交恢复指令", "Recovery preflight/submission in flight")
        case .confirmed: appendLog("已确认接受新的继续轮次", "New continuation turn acceptance confirmed")
        case .retryable: appendLog("确认未送达；将在 30–120 秒后重试", "Confirmed non-delivery; retry in 30–120 seconds")
        case .uncertain: appendLog("结果未知，自动重发已阻止；请检查原对话", "Outcome uncertain; automatic resend blocked. Inspect the original chat")
        case .terminal: appendLog("恢复已停止；请检查协议版本、权限或对话状态", "Recovery stopped; check protocol compatibility, permissions and thread state")
        }
    }

    func manualContinue() async {
        await reconcileRecovery(manual: true)
    }

    /// 在 Codex 桌面 app 中打开指定对话（官方深链 codex://threads/<id>）
    func openInCodex(threadId: String) {
        guard UUID(uuidString: threadId) != nil, let url = URL(string: "codex://threads/\(threadId)") else { return }
        NSWorkspace.shared.open(url)
        appendLog("已在 Codex 中打开对话 \(threadId)", "Opened chat \(threadId) in Codex")
    }

    // MARK: - 工具

    private func appendLog(_ zh: String, _ en: String) {
        logLines.append(LogEntry(time: Date(), zh: zh, en: en))
        if logLines.count > 100 { logLines.removeFirst(logLines.count - 100) }
    }

    /// 格式化恢复倒计时
    func countdownText(now: Date = Date()) -> String? {
        let nowSeconds = now.timeIntervalSince1970
        guard !quotaIsStale, let rl = rateLimits, rl.availability == .exhausted,
              !rl.exhaustedWindows.isEmpty,
              rl.rateLimits.rateLimitReachedType == nil || rl.rateLimits.rateLimitReachedType == "none",
              rl.rateLimits.spendControlReached != true else { return nil }
        let resets = rl.exhaustedWindows.compactMap(\.resetsAt)
        guard resets.count == rl.exhaustedWindows.count,
              resets.allSatisfy({ Double($0) > nowSeconds }),
              let resetsAt = resets.max() else { return nil }
        let remain = TimePresentation.remainingSeconds(until: resetsAt, now: now)
        if remain <= 0 { return nil }
        let totalMinutes = Int(ceil(remain / 60))
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours >= 24 {
            return L("\(hours / 24)天\(hours % 24)小时", "\(hours / 24)d \(hours % 24)h")
        }
        if hours > 0 { return L("\(hours)小时\(minutes)分", "\(hours)h \(minutes)m") }
        return L("\(minutes)分钟", "\(minutes)m")
    }
}
