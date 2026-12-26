import Foundation
import AppKit
import CryptoKit

/// 一条日志：同时保存中英文，展示时按当前语言渲染（切换语言后旧日志也会跟随切换）
struct LogEntry {
    let time: String
    let zh: String
    let en: String
    /// 按当前语言取展示文案
    var display: String { L(zh, en) }
}

/// 全局应用状态与编排：连接 app-server → 轮询用量 → 定位暂停线程 → 到点自动继续
@MainActor
final class AppModel: ObservableObject {
    @Published var connectionMode: String = "connecting"
    @Published var rateLimits: AccountRateLimits?
    @Published var lastError: String?
    /// 所有因用量暂停的对话（最新在前）
    @Published var pausedThreads: [PausedThread] = []
    /// 所有对话（含未暂停），可按项目勾选任意对话参与自动继续
    @Published var allThreads: [PausedThread] = []
    @Published private var selection = ChatSelection()
    var usageLimitedThreads: [PausedThread] { pausedThreads.filter(\.hasRecoveryMetadata) }
    var otherPausedThreads: [PausedThread] { pausedThreads.filter { !$0.hasRecoveryMetadata } }
    var interruptionsCurrent: Bool { selection.current }

    var automaticallySelectLimited: Bool {
        get { selection.enabled }
        set {
            preferences.set(newValue, forKey: "automaticallySelectLimited")
            selection.enabled = newValue
            client?.revokeQueuedSubmissions()
            if newValue { refreshPausedThreads() }
        }
    }

    func isSelected(_ id: String) -> Bool {
        selection.isSelected(id)
    }

    var selectedThreadIds: Set<String> {
        get { selection.selected }
        set {
            let previous = selection.selected
            setSelected(previous.subtracting(newValue), false)
            setSelected(newValue.subtracting(previous), true)
        }
    }

    func setSelected(_ ids: Set<String>, _ selected: Bool) {
        guard !ids.isEmpty else { return }
        selection.set(ids, selected: selected)
        preferences.set(selection.dismissed, forKey: selectionKey + ".dismissed")
        preferences.set(selection.manual.sorted(), forKey: selectionKey)
        client?.revokeQueuedSubmissions()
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
    @Published var remoteControlEnabled: Bool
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
    /// 本 App 是否已获得辅助功能授权（GUI 兜底通道所需；无参检测不弹窗）
    @Published var accessibilityAuthorized: Bool = false
    /// 5 小时窗口时间线（每次用量重置记录一个点）
    @Published var resetHistory: [UsageResetEvent] = []

    private let recoveryJournalURL: URL?
    private let preferences: UserDefaults
    private var selectionKey: String { "selectedThreadIds." + Self.contextHash(codexHome) }
    private lazy var recovery: RecoveryCoordinator = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CodexReset/Recovery", isDirectory: true)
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
    private var refreshGeneration = 0
    private var quotaEpoch = 0
    private var quotaReadInFlight = false
    private var quotaRefreshPending = false
    private var isUpgradingSocket = false
    private var isReconnecting = false
    private var automaticRecoveryAllowed = true
    private var reconnectAttempts = 0
    private var started = false

    init(codexHome: String = AppModel.defaultCodexHome(), preferences: UserDefaults = .standard, recoveryJournalURL: URL? = nil) {
        self.recoveryJournalURL = recoveryJournalURL
        self.preferences = preferences
        let canonicalHome = URL(fileURLWithPath: codexHome, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath().path
        self.codexHome = canonicalHome
        self.manager = AppServerManager(codexHome: canonicalHome)
        self.reader = SQLiteReader(codexHome: canonicalHome)
        self.engine = AutoContinueEngine(codexHome: canonicalHome)
        self.autoContinue = preferences.object(forKey: "autoContinue") as? Bool ?? true
        self.continueCommand = preferences.string(forKey: "continueCommand") ?? L("继续", "Continue")
        self.remoteControlEnabled = CodexConfig.load(codexHome: codexHome).remoteControlEnabled
        self.language = preferences.string(forKey: "language") ?? "system"
        engine.onLog = { [weak self] zh, en in
            Task { @MainActor in self?.appendLog(zh, en) }
        }
        selection.enabled = preferences.object(forKey: "automaticallySelectLimited") as? Bool ?? true
        selection.dismissed = preferences.dictionary(forKey: selectionKey + ".dismissed") as? [String: String] ?? [:]
        selection.manual = Set(preferences.stringArray(forKey: selectionKey) ?? preferences.stringArray(forKey: "selectedThreadIds") ?? [])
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

    func connectAndBegin() async {
        if engine.hasOutstandingTurns {
            do {
                if let existing = try manager.reconnectOwnServer() {
                    try await existing.initialize()
                    client = existing
                    observeNotifications(from: existing)
                    connectionMode = "own-server"
                    startPolling()
                    return
                }
            } catch {
                connectionMode = "none"
                appendLog("连接丢失，保留运行中的服务；请检查日志", "Connection lost; preserving the running server. Check the log")
                startPolling()
                return
            }
        }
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
            print("primary.usedPercent=\(rl.rateLimits.primary?.usedPercent ?? -1) resetsAt=\(rl.rateLimits.primary?.resetsAt ?? 0) windowMins=\(rl.rateLimits.primary?.windowDurationMins ?? 0)")
            print("secondary.usedPercent=\(rl.rateLimits.secondary?.usedPercent ?? -1) resetsAt=\(rl.rateLimits.secondary?.resetsAt ?? 0) windowMins=\(rl.rateLimits.secondary?.windowDurationMins ?? 0)")
            print("reached=\(rl.rateLimits.rateLimitReachedType ?? "nil") credits=\(rl.rateLimits.credits?.balance ?? "nil")")
        }
        for entry in logLines { print("log: [\(entry.time)] \(entry.display)") }
        refreshPausedThreads()
        print("pausedCount=\(pausedThreads.count)")
        for p in pausedThreads {
            print("pausedThread=\(p.threadId) | \(p.title) | \(p.cwd) | \(p.recoveryHint ?? "")")
        }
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
        accessibilityMonitorTimer?.invalidate()
        client?.close()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        manager.stopOwnServer()
        NSApp.terminate(nil)
    }

    /// 收到终止信号时的清理（launchd 停止 / kill）
    func stopAndExit() {
        timer?.invalidate()
        quotaDeadlineTimer?.invalidate()
        accessibilityMonitorTimer?.invalidate()
        client?.close()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        manager.stopOwnServer()
        exit(0)
    }

    /// 开关 remote_control（写入 config.toml，需重启 Codex 桌面 app 后生效）
    func setRemoteControl(_ enabled: Bool) {
        if CodexConfig.setRemoteControl(codexHome: codexHome, enabled: enabled) {
            remoteControlEnabled = enabled
            let v = enabled ? "true" : "false"
            appendLog("已写入 [features] remote_control = \(v)，请重启 Codex 桌面 app 后生效",
                      "Wrote [features] remote_control = \(v); restart the Codex desktop app to take effect")
            notify(title: enabled ? "已启用 remote_control" : "已关闭 remote_control",
                   body: enabled ? "请重启 Codex 桌面 app，之后即可通过官方协议自动继续对话" : "已关闭，之后使用 app-server + GUI 兜底通道")
        } else {
            appendLog("写入 config.toml 失败", "Failed to write config.toml")
        }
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
                connectionMode = "none"
                appendLog("独立 app-server 初始化失败: \(error)", "Standalone app-server init failed: \(error)")
            }
        } catch {
            connectionMode = "none"
            let zhMsg = "app-server 启动失败: \(error)"
            let enMsg = "app-server failed to start: \(error)"
            lastError = zhMsg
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
        refreshPausedThreads()
        // 全部对话列表同样定时刷新，对话标题保持最新（在 Codex 里重命名后自动跟上）
        refreshAllThreads()
        accessibilityAuthorized = AppleScriptAutomation.hasAccessibilityPermission()
        checkControlSocketUpgrade()
        warnRestartCodexIfNeeded()
        guard let client else {
            if reconnectAttempts < 3 { scheduleReconnect() }
            return
        }
        requestRateLimits(from: client)
    }

    /// 是否已提示过重启 Codex（避免每 30s 重复弹）
    private var warnedRestartCodex = false

    /// remote_control 已配置但 socket 未出现：提示用户重启 Codex 桌面 app
    private func warnRestartCodexIfNeeded() {
        guard !warnedRestartCodex, connectionMode != "desktop-control" else { return }
        if remoteControlEnabled && !manager.controlSocketExists() {
            warnedRestartCodex = true
            appendLog("桌面控制套接字不可用；旧版 remote_control 设置可能不受支持", "Desktop control socket unavailable; the legacy remote_control setting may be unsupported")
        }
    }

    private func notifyRestartCodex() {
        appendLog("remote_control 已启用但未生效：请重启 Codex 桌面 app，之后自动继续将走官方协议（无需辅助功能权限）",
                  "remote_control is enabled but not active yet: restart the Codex desktop app so auto-continue uses the official protocol (no accessibility permission needed)")
        notify(title: "请重启 Codex 桌面 app", body: "remote_control 已开启，重启后本 App 会自动切换到官方协议通道继续对话")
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
                guard client === source, connectionMode != "desktop-control" else {
                    desktop.close()
                    return
                }
                let old = client
                client = desktop
                observeNotifications(from: desktop)
                refreshGeneration += 1
                quotaEpoch += 1
                snapshotClient = nil
                lastResetsAt = nil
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
                if method == "turn/started" || method == "turn/completed" {
                    self.refreshPausedThreads()
                }
                guard method == "account/updated" || method == "account/rateLimits/updated" else { return }
                client.revokeQueuedSubmissions()
                if method == "account/updated" {
                    self.refreshGeneration += 1
                    self.quotaEpoch += 1
                    self.rateLimits = nil
                    self.snapshotClient = nil
                    self.lastError = nil
                    self.lastResetsAt = nil
                }
                self.refreshPausedThreads()
                self.requestRateLimits(from: client)
            }
        }
    }

    private func sameRecoveryCapabilities(_ current: AccountRateLimits, _ previous: AccountRateLimits) -> Bool {
        current.rateLimits.planType == previous.rateLimits.planType &&
        current.rateLimits.limitId == previous.rateLimits.limitId &&
        current.rateLimits.primary?.windowDurationMins == previous.rateLimits.primary?.windowDurationMins &&
        current.rateLimits.secondary?.windowDurationMins == previous.rateLimits.secondary?.windowDurationMins
    }

    private func refreshRateLimits(client: AppServerClient, generation: Int) async {
        defer { finishQuotaRead() }
        do {
            let rl = try await client.requestDecoded("account/rateLimits/read", as: AccountRateLimits.self, timeoutSeconds: 20)
            guard self.client === client, refreshGeneration == generation else { return }
            let previous = snapshotClient === client ? rateLimits : nil
            if let previous, !sameRecoveryCapabilities(rl, previous) {
                quotaEpoch += 1
                lastResetsAt = nil
            }
            if !AutoContinueEngine.quotaAllowsRecovery(rl) { client.revokeQueuedSubmissions() }
            rateLimits = rl
            scheduleQuotaDeadline(rl)
            snapshotClient = client
            lastError = nil
            reconnectAttempts = 0
            await engine.reconcileOutstanding(client: client)
            checkRecovery(rl, after: previous)
            trackWindowReset(rl)
        } catch {
            guard self.client === client, refreshGeneration == generation else { return }
            client.revokeQueuedSubmissions()
            lastError = "读取用量失败: \(error)"
            appendLog("读取用量失败: \(error)", "Failed to read usage: \(error)")
            if error is WebSocketClient.Error || error is AppServerRequestTimeout {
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
        let delay = Double(reset) - Date().timeIntervalSince1970 + 1
        guard delay > 0, delay < 30 else { return }
        quotaDeadlineTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.refreshNow() }
        }
    }

    private func scheduleReconnect() {
        guard !isReconnecting, reconnectAttempts < 3 else { return }
        isReconnecting = true
        reconnectAttempts += 1
        quotaEpoch += 1
        refreshGeneration += 1
        client?.close()
        if !engine.hasOutstandingTurns { manager.stopOwnServer() }
        client = nil
        snapshotClient = nil
        lastResetsAt = nil
        connectionMode = "connecting"
        Task {
            try? await Task.sleep(nanoseconds: UInt64(reconnectAttempts == 1 ? 2 : 30) * 1_000_000_000)
            await connectAndBegin()
            isReconnecting = false
        }
    }

    // MARK: - 用量历史（5h 窗口时间线）

    /// 上次观测到的 primary 窗口重置时间（Unix 秒）
    private var lastResetsAt: Int?

    /// 检测 5 小时窗口重置：resetsAt 变化即记录一个新窗口点
    private func trackWindowReset(_ rl: AccountRateLimits) {
        guard let primary = rl.rateLimits.primary, let resetsAt = primary.resetsAt else { return }
        guard lastResetsAt != resetsAt else { return }
        // 5 小时窗口起点 = 下次重置时间 - 5h
        let windowStart = resetsAt - 5 * 3600
        appendResetEvent(windowStart: windowStart, nextResetAt: resetsAt, usedPercent: Double(primary.usedPercent))
        lastResetsAt = resetsAt
    }

    /// 追加一个窗口点并持久化（保留最近 200 条）
    private func appendResetEvent(windowStart: Int, nextResetAt: Int, usedPercent: Double) {
        let evt = UsageResetEvent(
            windowStart: Date(timeIntervalSince1970: TimeInterval(windowStart)),
            nextResetAt: Date(timeIntervalSince1970: TimeInterval(nextResetAt)),
            usedPercent: usedPercent
        )
        resetHistory.insert(evt, at: 0)
        if resetHistory.count > 200 {
            resetHistory.removeLast(resetHistory.count - 200)
        }
        saveResetHistory()
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        appendLog("记录用量窗口：\(f.string(from: evt.windowStart)) 开始，下次重置 \(f.string(from: evt.nextResetAt))（用量 \(Int(usedPercent))%）",
                  "Recorded usage window: start \(f.string(from: evt.windowStart)), next reset \(f.string(from: evt.nextResetAt)) (usage \(Int(usedPercent))%)")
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

    /// Keep the last visible list on read failure and suspend automatic checks.
    func refreshPausedThreads() {
        let snapshot = reader.interruptionSnapshot()
        let previous = selection.turns
        selection.observe(snapshot)
        if let snapshot { pausedThreads = snapshot }
        if snapshot == nil || previous != selection.turns { client?.revokeQueuedSubmissions() }
    }

    /// 刷新「全部对话」列表（面板每次打开时调用）
    func refreshAllThreads() {
        allThreads = reader.allThreads()
    }

    /// Reconcile current availability rather than depending on a reset edge.
    private func checkRecovery(_ rl: AccountRateLimits, after previous: AccountRateLimits?) {
        guard automaticRecoveryAllowed else { return }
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
            // Continue Now may target idle manual picks. A derived check is valid
            // only for its unresolved interruption, even during an explicit batch.
            let manualIDs = manual ? (explicitThreadId.map { Set([$0]) } ?? selection.manual) : []
            let candidates = targets.sorted().compactMap {
                reader.recoveryCandidate(threadId: $0, accountId: accountId, userId: userId, context: context, manual: manualIDs.contains($0))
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
                    let episode = candidate.episode
                    guard let self, explicitThreadId != nil || self.selection.permits(episode.threadId, turn: episode.failedTurnId) else { return false }
                    return self.reader.recoveryCandidate(threadId: episode.threadId, accountId: accountId, userId: userId, context: context, manual: manualIDs.contains(episode.threadId)) == candidate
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
                    return await self.engine.submit(client: client, candidate: candidate, command: command, accountId: accountId, userId: userId, manual: manualIDs.contains(candidate.episode.threadId), allowed: allowed)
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
        guard let url = URL(string: "codex://threads/\(threadId)") else { return }
        NSWorkspace.shared.open(url)
        appendLog("已在 Codex 中打开对话 \(threadId)", "Opened chat \(threadId) in Codex")
    }

    // MARK: - 辅助功能授权监控（授权后自动重启生效）

    private var accessibilityMonitorTimer: Timer?

    /// 辅助功能未授权时的通知（不自动弹系统设置，避免反复打扰）
    func notifyNeedAccessibility() {
        accessibilityAuthorized = AppleScriptAutomation.hasAccessibilityPermission()
        let note = NSUserNotification()
        note.title = "CodexReset"
        note.informativeText = "辅助功能未授权，无法在 Codex 中输入「继续」。请点面板「授权辅助功能」勾选本 App（若勾选过仍提示，请重新勾选一次）。"
        NSUserNotificationCenter.default.deliver(note)
    }

    /// 手动打开系统设置引导授权，并轮询检测；一旦授权完成自动重启本 App
    func openAccessibilitySettings() {
        guard !AppleScriptAutomation.hasAccessibilityPermission() else {
            appendLog("辅助功能已授权", "Accessibility granted")
            return
        }
        AppleScriptAutomation.openAccessibilitySettings()
        appendLog("请在「系统设置 → 隐私与安全性 → 辅助功能」中勾选本 App，授权后会自动重启生效",
                  "Please check this app in System Settings → Privacy & Security → Accessibility; it will restart automatically once granted")
        accessibilityMonitorTimer?.invalidate()
        accessibilityMonitorTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if AppleScriptAutomation.hasAccessibilityPermission() {
                    self.accessibilityMonitorTimer?.invalidate()
                    self.accessibilityMonitorTimer = nil
                    self.restartAfterAuthorization()
                }
            }
        }
    }

    /// 授权完成：清理子进程并用 launchctl 重启（由 LaunchAgent 管理）
    private func restartAfterAuthorization() {
        appendLog("检测到辅助功能已授权，自动重启生效…", "Accessibility granted detected; restarting to apply…")
        manager.stopOwnServer()
        let uid = getuid()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = ["kickstart", "-k", "gui/\(uid)/com.codexreset.CodexReset"]
        do {
            try proc.run()
        } catch {
            appendLog("自动重启失败，请手动重启：\(error)", "Auto-restart failed; please restart manually: \(error)")
            return
        }
        exit(0)
    }

    // MARK: - 工具

    private func appendLog(_ zh: String, _ en: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let stamp = formatter.string(from: Date())
        logLines.append(LogEntry(time: stamp, zh: zh, en: en))
        if logLines.count > 100 { logLines.removeFirst(logLines.count - 100) }
    }

    private func notify(title: String, body: String) {
        let escapedTitle = title.replacingOccurrences(of: "\"", with: "\\\"")
        let escapedBody = body.replacingOccurrences(of: "\"", with: "\\\"")
        _ = try? AppleScriptAutomation.runAppleScript(
            #"display notification "\#(escapedBody)" with title "\#(escapedTitle)""#
        )
    }

    /// 格式化恢复倒计时
    func countdownText() -> String? {
        guard let primary = rateLimits?.rateLimits.primary,
              let resetsAt = primary.resetsAt else { return nil }
        let now = Date().timeIntervalSince1970
        let remain = Double(resetsAt) - now
        if remain <= 0 { return L("已恢复", "recovered") }
        let totalMinutes = Int(remain) / 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 { return L("\(hours)小时\(minutes)分", "\(hours)h \(minutes)m") }
        return L("\(minutes)分钟", "\(minutes)m")
    }
}
