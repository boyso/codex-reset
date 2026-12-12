import XCTest
@testable import CodexReset

private final class LoopbackTextTransport: RPCTextTransport {
    var onText: ((String) -> Void)?
    var onClose: ((Error?) -> Void)?
    var send: ((String) throws -> Void)?
    func connect() throws {}
    func sendText(_ text: String) throws { try send?(text) }
    func close() { onClose?(nil) }
}

final class RPCClientTests: XCTestCase {
    func testDisconnectDuringWriteResumesRequestOnlyOnce() async {
        let transport = LoopbackTextTransport()
        let client = AppServerClient(ws: transport)
        transport.send = { _ in
            transport.onClose?(WebSocketClient.Error.closed)
            throw WebSocketClient.Error.closed
        }
        do {
            _ = try await client.request("turn/start", params: ["threadId": "synthetic"], timeoutSeconds: 1)
            XCTFail("Disconnect should fail request")
        } catch { XCTAssertTrue(error is WebSocketClient.Error) }
    }

    func testResponseIsNotConfusedWithSubmissionOrNotification() async throws {
        let transport = LoopbackTextTransport()
        let client = AppServerClient(ws: transport)
        transport.send = { text in
            let request = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
            let response: [String: Any] = ["id": request["id"]!, "result": ["turn": ["id": "new", "status": "inProgress"]]]
            let bytes = try JSONSerialization.data(withJSONObject: response)
            transport.onText?(String(data: bytes, encoding: .utf8)!)
        }
        let result = try await client.request("turn/start", timeoutSeconds: 1)
        XCTAssertEqual((result["turn"] as? [String: String])?["id"], "new")
        client.close()
    }

    func testUnacknowledgedRequestTimesOut() async {
        let transport = LoopbackTextTransport()
        let client = AppServerClient(ws: transport)
        do {
            _ = try await client.request("turn/start", timeoutSeconds: 0)
            XCTFail("Missing acknowledgment should time out")
        } catch { XCTAssertTrue(error is AppServerRequestTimeout) }
    }

    func testQueuedSubmissionIsRevokedBeforeActualTransportWrite() async throws {
        let transport = LoopbackTextTransport()
        let client = AppServerClient(ws: transport)
        let started = expectation(description: "prior write occupies queue")
        let release = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var methods: [String] = []
        transport.send = { text in
            let request = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
            let method = request["method"] as! String
            lock.lock(); methods.append(method); lock.unlock()
            if method == "synthetic/read" {
                started.fulfill()
                _ = release.wait(timeout: .now() + 2)
            }
            let response: [String: Any] = ["id": request["id"]!, "result": [:]]
            transport.onText?(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)!)
        }
        let first = Task { try await client.request("synthetic/read", timeoutSeconds: 3) }
        await fulfillment(of: [started], timeout: 1)
        let generation = client.submissionGeneration
        let second = Task { try await client.startTurn(params: ["threadId": "synthetic"], generation: generation) }
        client.revokeQueuedSubmissions()
        release.signal()
        _ = try await first.value
        do { _ = try await second.value; XCTFail("Revoked request must not send") }
        catch { XCTAssertTrue(error is AppServerSubmissionCancelled) }
        let sent = lock.withLock { methods }
        XCTAssertEqual(sent, ["synthetic/read"])
        client.close()
    }


    func testCancellingQueuedSubmissionPreventsTransportWrite() async throws {
        let transport = LoopbackTextTransport()
        let client = AppServerClient(ws: transport)
        let started = expectation(description: "read occupies send queue")
        let release = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var methods: [String] = []
        transport.send = { text in
            let request = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
            let method = request["method"] as! String
            lock.lock(); methods.append(method); lock.unlock()
            if method == "synthetic/read" { started.fulfill(); _ = release.wait(timeout: .now() + 2) }
            transport.onText?(String(data: try JSONSerialization.data(withJSONObject: ["id": request["id"]!, "result": [:]]), encoding: .utf8)!)
        }
        let first = Task { try await client.request("synthetic/read", timeoutSeconds: 3) }
        await fulfillment(of: [started], timeout: 1)
        let second = Task { try await client.startTurn(params: ["threadId": "synthetic"], generation: client.submissionGeneration) }
        second.cancel()
        release.signal()
        _ = try await first.value
        do { _ = try await second.value; XCTFail("Cancelled turn must not send") }
        catch { XCTAssertTrue(error is AppServerSubmissionCancelled) }
        let sent = lock.withLock { methods }
        XCTAssertEqual(sent, ["synthetic/read"])
        client.close()
    }

}

final class ControlProxyTests: XCTestCase {
    func testProxyFramesJSONAndStopsOnlyItsOwnedChild() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("synthetic-proxy")
        let script = """
        #!/bin/sh
        echo $$ > '\(directory.path)/pid'
        while IFS= read -r line; do
            printf '%s\\n' '{"id":1,"result":{"synthetic":true}}'
        done
        """
        try Data(script.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let transport = ControlProxyTransport(binary: binary.path, socketPath: directory.appendingPathComponent("synthetic.sock").path, codexHome: directory.path)
        let client = AppServerClient(ws: transport)
        defer { client.close() }
        try client.connect()
        let response = try await client.request("synthetic/read", timeoutSeconds: 2)
        XCTAssertEqual(response["synthetic"] as? Bool, true)
        let pid = Int32(try String(contentsOf: directory.appendingPathComponent("pid"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
        client.close()
        let deadline = Date().addingTimeInterval(2)
        while kill(pid, 0) == 0 && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNotEqual(kill(pid, 0), 0)
    }

    func testProxyExitingDuringLargeWriteDoesNotRaiseSIGPIPE() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("closing-proxy")
        let script = "#!/bin/sh\n/bin/dd bs=1 count=1 >/dev/null 2>&1\n"
        try Data(script.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let client = AppServerClient(ws: ControlProxyTransport(binary: binary.path, socketPath: "/tmp/synthetic.sock", codexHome: directory.path))
        defer { client.close() }
        try client.connect()
        do {
            _ = try await client.request("synthetic/write", params: ["synthetic": String(repeating: "x", count: 2 * 1024 * 1024)], timeoutSeconds: 2)
            XCTFail("Closed proxy must reject the write")
        } catch { XCTAssertTrue(error is WebSocketClient.Error || error is AppServerRequestTimeout) }
    }

}
