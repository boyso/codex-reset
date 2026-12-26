import SwiftUI

/// 强调橙：浅色主题下的主色（按钮/恢复时间高亮），保证白字按钮对比与文字可读
private let highlightOrange = Color(red: 0.72, green: 0.33, blue: 0.10)

/// 主面板：单屏展示用量、倒计时、暂停对话与操作（浅色轻拟物主题）
struct ContentView: View {
    @EnvironmentObject var model: AppModel
    /// 右上角「设置」回调（由 MenuBarController 注入：打开独立设置窗口）
    private let onOpenSettings: (() -> Void)?
    /// 全部对话模块展开状态（默认收起）
    @State private var allExpanded = false
    /// 自定义指令输入区展开状态（默认收起）
    @State private var commandExpanded = false
    /// 当前 Tab：0=概览 1=用量历史 2=日志
    @State private var selectedTab = 0
    /// 是否在概览中显示「全部对话」模块
    @AppStorage("showAllThreads") private var showAllThreads = true

    init(onOpenSettings: (() -> Void)? = nil) {
        self.onOpenSettings = onOpenSettings
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            // 用量摘要固定在顶部，切换 Tab 时仍保留
            usageSection
            Divider()
            Picker("", selection: $selectedTab) {
                Text(L("概览", "Overview")).tag(0)
                Text(L("用量历史", "Usage History")).tag(1)
                Text(L("日志", "Log")).tag(2)
            }
            .pickerStyle(.segmented)
            // Tab 内容占满剩余高度：顶部对齐，概览内「立即继续」卡片置底
            tabContent
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 380, height: 720, alignment: .top)
        // 浅色主题：全不透明浅色背景
        .background(Color(red: 0.95, green: 0.945, blue: 0.93))
        .preferredColorScheme(.light)
        .onAppear { model.refreshAllThreads() }
    }

    @ViewBuilder
    private var tabContent: some View {
        switch selectedTab {
        case 0: overviewTab
        case 1: historyTab
        default: logTab
        }
    }

    /// 概览：暂停对话 + 全部对话（可隐藏）+ 自动继续模块（沉底）
    private var overviewTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if !model.interruptionsCurrent {
                        Text(L("无法刷新暂停状态", "Couldn’t refresh paused chats"))
                            .font(.caption)
                    }
                    pausedSection(model.usageLimitedThreads, limited: true)
                    Divider()
                    pausedSection(model.otherPausedThreads, limited: false)
                    if showAllThreads {
                        Divider()
                        allSection
                    }
                }
            }
            controlsSection
        }
    }

    /// 用量历史：5 小时窗口时间线
    private var historyTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("5小时窗口时间线", "5-hour window timeline"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(L("共 \(model.resetHistory.count) 个窗口", "\(model.resetHistory.count) windows"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if model.resetHistory.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("暂无记录", "No records yet"))
                    Text(L("App 启动后每 30 秒采样一次，用量窗口重置时自动记录一个点",
                           "Sampled every 30s after launch; a point is recorded automatically when a usage window resets."))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(model.resetHistory.enumerated()), id: \.element.id) { idx, evt in
                            HStack(alignment: .top, spacing: 8) {
                                VStack(spacing: 0) {
                                    Circle()
                                        .fill(idx == 0 ? Color.blue : Color.gray.opacity(0.6))
                                        .frame(width: 8, height: 8)
                                    if idx < model.resetHistory.count - 1 {
                                        Rectangle()
                                            .fill(Color.gray.opacity(0.25))
                                            .frame(width: 2, height: 30)
                                    }
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(L("\(timeText(evt.windowStart)) 窗口开始", "\(timeText(evt.windowStart)) window start"))
                                            .font(.subheadline)
                                        if idx == 0 {
                                            Text(L("当前", "Now"))
                                                .font(.caption2)
                                                .foregroundStyle(.blue)
                                        }
                                    }
                                    Text(L("下次重置：\(timeText(evt.nextResetAt)) · 记录时用量 \(Int(evt.usedPercent))%",
                                           "Next reset: \(timeText(evt.nextResetAt)) · usage at record: \(Int(evt.usedPercent))%"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
                .frame(maxHeight: 380)
            }
        }
    }

    private func timeText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }

    /// 底部：辅助功能状态（左）+ 退出（右）
    private var footer: some View {
        HStack(spacing: 8) {
            if model.accessibilityAuthorized {
                Label(L("辅助功能已授权", "Accessibility granted"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Label(L("辅助功能未授权", "Accessibility not granted"),
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Button(L("授权", "Grant")) {
                    model.openAccessibilitySettings()
                }
                .font(.caption)
            }
            Spacer()
            Button(L("退出", "Quit")) {
                model.quit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .font(.caption)
        .lineLimit(1)
    }

    // MARK: - 状态头

    private var header: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(statusText)
                .font(.headline)
                .lineLimit(1)
            Spacer()
            // 右上角：设置（打开独立设置窗口）
            Button {
                onOpenSettings?()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(L("设置", "Settings"))
        }
    }

    private var statusColor: Color {
        guard let primary = model.rateLimits?.rateLimits.primary else { return .gray }
        return primary.usedPercent >= 100 ? .red : (primary.usedPercent >= 80 ? .orange : .green)
    }

    private var statusText: String {
        guard let rl = model.rateLimits else {
            return model.lastError ?? L("连接中…", "Connecting…")
        }
        let used = rl.rateLimits.primary?.usedPercent ?? 0
        if used >= 100 {
            if let cd = model.countdownText() {
                return L("已到用量上限 · \(cd)后恢复", "Usage limit reached · resets in \(cd)")
            }
            return L("已到用量上限", "Usage limit reached")
        }
        return L("用量正常", "Usage OK")
    }

    // MARK: - 用量（固定显示在顶部）

    private var usageSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let rl = model.rateLimits {
                windowBar(title: L("5小时用量", "5h usage"), window: rl.rateLimits.primary, color: .orange)
                windowBar(title: L("1周用量", "1 week"), window: rl.rateLimits.secondary, color: .blue)
                HStack {
                    Text(L("计划：", "Plan: ") + (rl.rateLimits.planType ?? "?"))
                    Spacer()
                    if let balance = rl.rateLimits.credits?.balance {
                        Text(L("点数余额：", "Credit balance: ") + balance)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(L("读取用量中…", "Reading usage…")).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func windowBar(title: String, window: RateLimitWindow?, color: Color) -> some View {
        let percent = window?.usedPercent ?? 0
        return HStack(spacing: 8) {
            Text(title)
                .font(.caption)
                .frame(width: 64, alignment: .leading)
            ProgressView(value: Double(percent), total: 100)
                .tint(percent >= 100 ? .red : color)
            Text("\(percent)%")
                .font(.caption)
                .monospacedDigit()
                .frame(width: 38, alignment: .trailing)
            Text(resetText(window))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 92, alignment: .trailing)
        }
    }

    private func resetText(_ window: RateLimitWindow?) -> String {
        guard let resetsAt = window?.resetsAt else { return "--" }
        let date = Date(timeIntervalSince1970: Double(resetsAt))
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }

    // MARK: - 暂停对话（按项目分组）

    /// 按项目路径分组，保留「最新在前」的原始顺序
    private func groupByProject(_ threads: [PausedThread]) -> [(name: String, threads: [PausedThread])] {
        let groups = Dictionary(grouping: threads, by: \.cwd)
        var seen = Set<String>()
        return threads.compactMap { chat in
            let key = chat.cwd
            guard seen.insert(key).inserted else { return nil }
            let name = key.isEmpty ? L("未分类", "Uncategorized") : (key as NSString).lastPathComponent
            return (name, groups[key] ?? [])
        }
    }

    private func selectionButton(_ chats: [PausedThread]) -> some View {
        let ids = Set(chats.map(\.threadId))
        let checked = ids.isSubset(of: model.selectedThreadIds)
        return Button(checked ? L("取消全选", "Deselect all") : L("全选", "Select all")) {
            model.setSelected(ids, !checked)
        }
        .font(.caption)
    }

    private func pausedSection(_ chats: [PausedThread], limited: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                if limited {
                    Label(L("用量受限的对话（\(chats.count)）", "Usage-limited chats (\(chats.count))"),
                          systemImage: "pause.circle.fill")
                        .font(.subheadline.bold())
                        .foregroundStyle(highlightOrange)
                } else {
                    Text(L("其他暂停的对话（\(chats.count)）", "Other paused chats (\(chats.count))"))
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !chats.isEmpty { selectionButton(chats) }
            }
            if limited && chats.isEmpty && model.interruptionsCurrent {
                Text(L("没有因用量限制中断的对话", "No chats interrupted by a usage limit"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !chats.isEmpty {
                Text(limited ? L("右侧为中断时的恢复提示", "Recovery hint at failure shown on the right")
                     : L("无法确认自动选择所需的信息", "Missing details for automatic selection"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                threadGroups(chats, showRecovery: true)
            }
        }
    }

    private func threadGroups(_ chats: [PausedThread], showRecovery: Bool) -> some View {
        ForEach(Array(groupByProject(chats).enumerated()), id: \.offset) { _, group in
            Text(group.name)
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            ForEach(group.threads, id: \.threadId) { chat in
                threadRow(chat, showRecovery: showRecovery)
            }
        }
    }

    // MARK: - 全部对话（默认收起，可勾选任意对话参与自动继续）

    private var allSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                // 标题行：点击折叠/展开
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { allExpanded.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: allExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(L("全部对话（\(model.allThreads.count)）", "All chats (\(model.allThreads.count))"))
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(allExpanded
                      ? L("收起", "Collapse")
                      : L("展开全部对话", "Expand all chats"))

                Spacer()

                if allExpanded, !model.allThreads.isEmpty {
                    selectionButton(model.allThreads)
                }
            }

            if allExpanded {
                threadGroups(model.allThreads, showRecovery: false)
            }
        }
    }

    private func threadRow(_ paused: PausedThread, showRecovery: Bool) -> some View {
        Toggle(isOn: Binding(
            get: { model.isSelected(paused.threadId) },
            set: { model.setSelected([paused.threadId], $0) }
        )) {
            HStack(spacing: 6) {
                Text("–")
                    .foregroundStyle(.secondary)
                Text(paused.title)
                    .font(.subheadline)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if showRecovery, let hint = paused.recoveryHint {
                    Text(cleanHint(hint))
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(highlightOrange)
                }
            }
            .contentShape(Rectangle())
            // 双击在 Codex 中打开该对话
            .onTapGesture(count: 2) {
                model.openInCodex(threadId: paused.threadId)
            }
            .help(L("双击在 Codex 中打开该对话", "Double-click to open in Codex"))
        }
        .toggleStyle(.checkbox)
    }

    /// 去掉恢复提示末尾的句点，如 "7:27 PM." -> "7:27 PM"
    private func cleanHint(_ hint: String) -> String {
        hint.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    }

    // MARK: - 控制（自动继续模块，轻拟物主卡片：纯白、不使用阴影）

    /// 轻拟物卡片：纯白背景 + 细描边（无渐变、无阴影）
    private func softCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10, content: content)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white, Color.black.opacity(0.06)],
                            startPoint: .top, endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            )
    }

    private var controlsSection: some View {
        softCard {
            // 主开关：用量恢复后自动继续
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("用量恢复后自动继续", "Auto-continue after usage resets"))
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    Text(L("配额确认可用后，仅恢复已勾选且最新轮次因用量失败的对话",
                           "After quota is confirmed available, resume selected chats whose latest turn failed at the usage limit."))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: $model.autoContinue)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            Divider()
                .overlay(Color.black.opacity(0.05))

            // 指令输入（默认收起，点标题展开）
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { commandExpanded.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: commandExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(L("指令", "Command"))
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !commandExpanded, !model.continueCommand.isEmpty {
                            Text(model.continueCommand)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .frame(maxWidth: 140, alignment: .trailing)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("展开自定义指令", "Show custom command"))

                if commandExpanded {
                    TextField(L("继续", "Continue"), text: $model.continueCommand)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                }
            }

            // 立即继续（大按钮）
            Button {
                Task { await model.manualContinue() }
            } label: {
                HStack(spacing: 6) {
                    if model.isWorking {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text(L("继续中…", "Continuing…"))
                    } else {
                        Image(systemName: "paperplane.fill")
                        Text(L("立即继续", "Continue Now"))
                    }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color(red: 0.86, green: 0.45, blue: 0.15), highlightOrange],
                                startPoint: .top, endPoint: .bottom
                            )
                        )
                )
            }
            .buttonStyle(.plain)
            .disabled(model.isWorking)
            .opacity(model.isWorking ? 0.75 : 1)
        }
    }

    // MARK: - 日志 Tab（文案按当前语言显示，切换语言后旧日志也会跟随切换）

    private var logTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("运行日志", "Activity log"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(L("共 \(model.logLines.count) 条", "\(model.logLines.count) entries"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if model.logLines.isEmpty {
                Text(L("暂无日志", "No logs yet"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(model.logLines.enumerated().reversed()), id: \.offset) { _, entry in
                            Text("[\(entry.time)] \(entry.display)")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxHeight: 400)
                .frame(maxWidth: .infinity)
                .background(Color.black.opacity(0.03))
                .cornerRadius(6)
            }
        }
    }
}
