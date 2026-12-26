import Foundation

struct AppServerRequestTimeout: Swift.Error {}
struct AppServerSubmissionCancelled: Swift.Error {}

/// app-server JSON-RPC 错误
struct JSONRPCError: Swift.Error, CustomStringConvertible {
    let code: Int
    let message: String
    let data: Any?

    var description: String { "App-server error (code \(code))" }
}

protocol RPCTextTransport: AnyObject {
    var onText: ((String) -> Void)? { get set }
    var onClose: ((Swift.Error?) -> Void)? { get set }
    func connect() throws
    func sendText(_ text: String) throws
    func close()
}

protocol AppServerRPC: AnyObject {
    var submissionGeneration: Int { get }
    func startTurn(params: [String: Any], generation: Int) async throws -> [String: Any]
    func request(_ method: String, params: [String: Any]?, timeoutSeconds: UInt64?) async throws -> [String: Any]
}

extension AppServerRPC {
    var submissionGeneration: Int { 0 }
    func startTurn(params: [String: Any], generation: Int) async throws -> [String: Any] {
        try await call("turn/start", params)
    }

    func call(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        try await request(method, params: params, timeoutSeconds: 20)
    }
}

/// 基于 WebSocket 的 Codex app-server JSON-RPC 客户端。
/// 消息为 JSON-RPC 2.0，但不带 "jsonrpc" 字段；先 initialize 再 initialized。
// Request state and notification access are locked; transport writes use sendQueue.
final class AppServerClient: AppServerRPC, @unchecked Sendable {
    private let ws: RPCTextTransport
    private var nextId = 1
    private var generation = 0
    var submissionGeneration: Int {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }
    func revokeQueuedSubmissions() {
        lock.lock()
        generation += 1
        lock.unlock()
    }
    func startTurn(params: [String: Any], generation: Int) async throws -> [String: Any] {
        try await performRequest("turn/start", params: params, timeoutSeconds: 20, authorizationGeneration: generation)
    }

    private var pending: [Int: CheckedContinuation<[String: Any], Swift.Error>] = [:]
    private let sendQueue = DispatchQueue(label: "app-server-send")
    private let lock = NSLock()
    private var timeoutTasks: [Int: Task<Void, Never>] = [:]

    /// 收到的服务端通知回调 (method, params)
    private var notificationHandler: ((String, [String: Any]) -> Void)?
    var onNotification: ((String, [String: Any]) -> Void)? {
        get { lock.withLock { notificationHandler } }
        set { lock.withLock { notificationHandler = newValue } }
    }

    init(ws: RPCTextTransport) {
        self.ws = ws
        ws.onText = { [weak self] text in self?.handle(text) }
        ws.onClose = { [weak self] _ in self?.failPending() }
    }

    deinit { ws.close() }

    /// 建立 WebSocket 连接并完成握手
    func connect() throws {
        try ws.connect()
    }

    func close() {
        ws.close()
    }

    /// 协议握手：initialize 请求 + initialized 通知
    func initialize() async throws {
        _ = try await request("initialize", params: [
            "clientInfo": ["name": "CodexReset", "version": "1.0.0"],
            "capabilities": ["experimentalApi": true]
        ])
        try notify("initialized", params: [:])
    }

    /// 发送请求并等待响应
    func request(_ method: String, params: [String: Any]? = nil, timeoutSeconds: UInt64? = 20) async throws -> [String: Any] {
        try await performRequest(method, params: params, timeoutSeconds: timeoutSeconds, authorizationGeneration: nil)
    }

    private final class RequestState: @unchecked Sendable {
        // Accessed only while the client's lock is held.
        var cancelled = false
        var beganSending = false
    }

    private func performRequest(_ method: String, params: [String: Any]?, timeoutSeconds: UInt64?, authorizationGeneration: Int?) async throws -> [String: Any] {
        let id = nextRequestId()
        let state = RequestState()
        let serialized = try Self.jsonText(["method": method, "id": id, "params": params ?? [:]])
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                if state.cancelled || Task.isCancelled {
                    lock.unlock()
                    cont.resume(throwing: AppServerSubmissionCancelled())
                    return
                }
                pending[id] = cont
                lock.unlock()
                if let timeoutSeconds {
                    let task = Task.detached { [weak self] in
                        do { try await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000) }
                        catch { return }
                        self?.timeoutRequest(id)
                    }
                    lock.lock()
                    if pending[id] != nil { timeoutTasks[id] = task } else { task.cancel() }
                    lock.unlock()
                }
                // Validate revocation again after waiting for the serial write queue.
                sendQueue.async { [self] in
                    lock.lock()
                    let waiting = pending[id] != nil
                    let authorized = !state.cancelled && (authorizationGeneration.map { $0 == generation } ?? true)
                    let cancelled = authorized ? nil : pending.removeValue(forKey: id)
                    if !authorized { timeoutTasks.removeValue(forKey: id)?.cancel() }
                    if waiting && authorized { state.beganSending = true }
                    lock.unlock()
                    cancelled?.resume(throwing: AppServerSubmissionCancelled())
                    guard waiting, authorized else { return }
                    do { try ws.sendText(serialized) }
                    catch {
                        lock.lock()
                        let continuation = pending.removeValue(forKey: id)
                        timeoutTasks.removeValue(forKey: id)?.cancel()
                        lock.unlock()
                        continuation?.resume(throwing: error)
                    }
                }
            }
        }, onCancel: { [self] in
            lock.lock()
            state.cancelled = true
            let continuation = pending.removeValue(forKey: id)
            timeoutTasks.removeValue(forKey: id)?.cancel()
            let began = state.beganSending
            lock.unlock()
            // Once writing began, cancellation cannot establish non-delivery.
            if began { continuation?.resume(throwing: AppServerRequestTimeout()) }
            else { continuation?.resume(throwing: AppServerSubmissionCancelled()) }
        })
    }

    /// 发送请求并解码为指定模型
    func requestDecoded<T: Decodable>(_ method: String, params: [String: Any]? = nil, as type: T.Type, timeoutSeconds: UInt64? = 20) async throws -> T {
        let dict = try await request(method, params: params, timeoutSeconds: timeoutSeconds)
        let data = try JSONSerialization.data(withJSONObject: dict)
        return try JSONDecoder().decode(type, from: data)
    }

    /// 发送通知（无需响应）
    func notify(_ method: String, params: [String: Any]) throws {
        var body: [String: Any] = ["method": method]
        if !params.isEmpty { body["params"] = params }
        try ws.sendText(try Self.jsonText(body))
    }

    // MARK: - 内部

    private static func jsonText(_ obj: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: obj)
        guard let text = String(data: data, encoding: .utf8) else {
            throw JSONRPCError(code: -1, message: "JSON 编码失败", data: nil)
        }
        return text
    }

    private func timeoutRequest(_ id: Int) {
        lock.lock()
        let cont = pending.removeValue(forKey: id)
        timeoutTasks.removeValue(forKey: id)?.cancel()
        lock.unlock()
        cont?.resume(throwing: AppServerRequestTimeout())
    }

    private func failPending() {
        lock.lock()
        let continuations = Array(pending.values)
        pending.removeAll()
        timeoutTasks.values.forEach { $0.cancel() }
        timeoutTasks.removeAll()
        lock.unlock()
        continuations.forEach { $0.resume(throwing: WebSocketClient.Error.closed) }
    }

    private func nextRequestId() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let id = nextId
        nextId += 1
        return id
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        if let method = obj["method"] as? String {
            onNotification?(method, obj["params"] as? [String: Any] ?? [:])
            return
        }
        guard let id = obj["id"] as? Int else { return }

        lock.lock()
        let cont = pending.removeValue(forKey: id)
        timeoutTasks.removeValue(forKey: id)?.cancel()
        lock.unlock()

        if let error = obj["error"] as? [String: Any] {
            cont?.resume(throwing: JSONRPCError(
                code: error["code"] as? Int ?? -1,
                message: error["message"] as? String ?? "未知错误",
                data: error["data"]
            ))
        } else if let result = obj["result"] as? [String: Any] {
            cont?.resume(returning: result)
        } else {
            cont?.resume(returning: [:])
        }
    }
}
