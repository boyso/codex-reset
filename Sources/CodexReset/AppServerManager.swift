import Foundation


/// 管理 app-server 连接：
/// 1. 优先连接桌面 Codex app 的 remote-control socket（同一实例，可无缝继续桌面持有的线程）
/// 2. 否则自起一个独立 app-server 实例（共享同一 CODEX_HOME 的 auth 与 sqlite）
final class AppServerManager {
    enum Mode: String {
        case desktopControl = "desktop-control"
        case ownServer = "own-server"
        case none = "none"
    }

    let codexHome: String
    private weak var ownClient: AppServerClient?
    private(set) var mode: Mode = .none

    init(codexHome: String) {
        self.codexHome = codexHome
    }

    /// remote-control 控制 socket 路径
    var controlSocketPath: String {
        codexHome + "/app-server-control/app-server-control.sock"
    }

    func controlSocketExists() -> Bool {
        FileManager.default.fileExists(atPath: controlSocketPath)
    }

    /// 尝试连接桌面 app 的控制 socket（Path A）
    func connectToDesktopControl() throws -> AppServerClient? {
        guard controlSocketExists() else { return nil }
        let ws = ControlProxyTransport(binary: Self.codexBinaryPath(), socketPath: controlSocketPath, codexHome: codexHome)
        let client = AppServerClient(ws: ws)
        do {
            try client.connect()
            mode = .desktopControl
            return client
        } catch {
            return nil
        }
    }

    // A private stdio channel avoids opening a control port on localhost.
    func startOwnServer() throws -> AppServerClient {
        stopOwnServer()
        let pipe = ControlProxyTransport(binary: Self.codexBinaryPath(), socketPath: nil, codexHome: codexHome)
        let client = AppServerClient(ws: pipe)
        try client.connect()
        ownClient = client
        mode = .ownServer
        return client
    }

    func stopOwnServer() {
        ownClient?.close()
        ownClient = nil
        if mode == .ownServer { mode = .none }
    }

    static func codexBinaryPath() -> String {
        // 优先使用真实的原生二进制，避免 node 包装器在 launchd 等最小环境下找不到 node
        let vendorBinary = "/usr/local/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex"
        let candidates: [String?] = [
            ProcessInfo.processInfo.environment["CODEX_CLI_PATH"].flatMap { $0.hasPrefix("/") ? $0 : nil },
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            NSHomeDirectory() + "/.local/bin/codex",
            vendorBinary,
            "/usr/local/bin/codex",
            "/opt/homebrew/bin/codex",
            "/Applications/Codex.app/Contents/Resources/codex"
        ]
        for path in candidates.compactMap({ $0 }) where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return "/usr/local/bin/codex"
    }
}
