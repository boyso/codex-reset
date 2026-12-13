import Foundation
import Darwin

enum TransportError: Error { case closed, notConnected }

/// The current CLI exposes desktop control as newline-delimited JSON through
/// `app-server proxy`. This child is only a proxy; closing it never stops the daemon.
final class ControlProxyTransport: RPCTextTransport {
    var onText: ((String) -> Void)?
    var onClose: ((Swift.Error?) -> Void)?
    private let binary: String
    private let socketPath: String?
    private let codexHome: String
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let lock = NSLock()
    private var closed = false

    init(binary: String, socketPath: String?, codexHome: String) {
        self.binary = binary
        self.socketPath = socketPath
        self.codexHome = codexHome
    }

    func connect() throws {
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = socketPath.map { ["app-server", "proxy", "--sock", $0] } ?? ["app-server", "--listen", "stdio://"]
        var environment = ProcessInfo.processInfo.environment
        environment["CODEX_HOME"] = codexHome
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting.fileDescriptor
        guard fcntl(writer, F_SETNOSIGPIPE, 1) == 0,
              fcntl(writer, F_SETFL, fcntl(writer, F_GETFL) | O_NONBLOCK) == 0 else { throw TransportError.notConnected }
        try process.run()
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        let reader = Thread { [weak self] in self?.readMessages() }
        reader.name = "control-proxy-read"
        reader.start()
    }

    func sendText(_ text: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, process.isRunning else { throw TransportError.closed }
        let data = Data((text + "\n").utf8)
        let writer = input.fileHandleForWriting.fileDescriptor
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                guard DispatchTime.now().uptimeNanoseconds < deadline else { throw AppServerRequestTimeout() }
                let count = Darwin.write(writer, base.advanced(by: offset), raw.count - offset)
                if count > 0 { offset += count; continue }
                if count < 0 && errno == EINTR { continue }
                if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    var descriptor = pollfd(fd: writer, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&descriptor, 1, 100)
                    continue
                }
                throw TransportError.closed
            }
        }
    }

    func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        lock.unlock()
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        onClose?(nil)
    }

    private func readMessages() {
        var buffer = Data()
        var bytes = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = Darwin.read(output.fileHandleForReading.fileDescriptor, &bytes, bytes.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            buffer.append(contentsOf: bytes.prefix(count))
            guard buffer.count <= 16 * 1024 * 1024 else { break }
            while let newline = buffer.firstIndex(of: 10) {
                let line = buffer[..<newline]
                if let message = String(data: line, encoding: .utf8) { onText?(message) }
                buffer.removeSubrange(...newline)
            }
        }
        try? output.fileHandleForReading.close()
        close()
    }
}
