import XCTest
@testable import CodexReset

final class MockRecoveryRPC: AppServerRPC {
    var submissionGeneration = 0
    func startTurn(params: [String: Any], generation: Int) async throws -> [String: Any] {
        guard generation == submissionGeneration else { throw AppServerSubmissionCancelled() }
        return try await request("turn/start", params: params, timeoutSeconds: 20)
    }

    var calls: [(String, [String: Any])] = []
    var quotaUsed = 0
    var quotaReads = 0
    var failure: (String, Error)?
    var runtimeStatus = "idle"
    var latestStatus = "failed"
    var latestIds: [String: String] = [:]
    var account = "synthetic-account"
    var user = "synthetic-user"
    var wrongThread = false
    var directInput = true
    var onCall: ((String) -> Void)?
    var onCallAsync: ((String) async -> Void)?
    var starts: [[String: Any]] { calls.filter { $0.0 == "turn/start" }.map(\.1) }
    func request(_ method: String, params: [String: Any]?, timeoutSeconds: UInt64?) async throws -> [String: Any] {
        let params = params ?? [:]
        calls.append((method, params))
        onCall?(method)
        await onCallAsync?(method)
        await Task.yield()
        if let failure, failure.0 == method { throw failure.1 }
        let id = params["threadId"] as? String ?? "one"
        switch method {
        case "account/read": return ["userId": user, "account": ["type": "chatgpt"], "workspaceRouting": ["chatgptAccountId": account]]
        case "account/rateLimits/read":
            quotaReads += 1
            return ["rateLimits": ["planType": "plus", "secondary": ["usedPercent": quotaUsed, "windowDurationMins": 10080]]]
        case "thread/read", "thread/resume":
            return ["thread": ["id": wrongThread ? "wrong" : id, "cwd": "/tmp/project-\(id)", "modelProvider": "openai", "status": ["type": runtimeStatus], "canAcceptDirectInput": directInput, "parentThreadId": NSNull(), "attachedToThreadId": NSNull()]]
        case "thread/turns/list":
            return ["data": [["id": latestIds[id] ?? "failure-\(id)", "status": latestStatus, "error": ["codexErrorInfo": "usageLimitExceeded"]]]]
        case "turn/start":
            let count = starts.filter { $0["threadId"] as? String == id }.count
            let turn = count == 1 ? "accepted-\(id)" : "accepted-\(id)-\(count)"
            return ["turn": ["id": turn, "status": "inProgress"]]
        default: return [:]
        }
    }
}

@MainActor
final class RecoveryIntegrationTests: XCTestCase {
    private var suite: String!
    private var preferences: UserDefaults!
    private var store: SyntheticRecoveryStore!
    override func setUp() async throws {
        suite = "recovery-tests-" + UUID().uuidString
        preferences = UserDefaults(suiteName: suite)!
        store = try SyntheticRecoveryStore()
        try store.add()
        try store.add("two")
    }
    override func tearDown() async throws {
        preferences.removePersistentDomain(forName: suite)
        preferences = nil
        store = nil
    }
    private func model() -> AppModel {
        AppModel(codexHome: store.directory.path, preferences: preferences, recoveryJournalURL: store.directory.appendingPathComponent("recovery.json"))
    }

    func testSameWorkspaceRequiresVerifiedCreatorUser() async throws {
        for mode in 0..<3 {
            let id = "identity\(mode)"
            try store.add(id)
            let model = model()
            model.selectedThreadIds = [id]
            let rpc = MockRecoveryRPC()
            if mode == 0 { rpc.user = "another-user" }
            if mode == 1 { rpc.user = "" }
            if mode == 2 { try store.execute("UPDATE threads SET creator_user_id=NULL WHERE id='\(id)'") }
            await model.reconcileRecovery(using: rpc)
            XCTAssertTrue(rpc.starts.isEmpty, "Unverified creator user mode \(mode)")
        }
    }

    func testUserChangeDuringPreflightDefersUntilOwnerReturns() async {
        let model = model()
        model.selectedThreadIds = ["one"]
        let rpc = MockRecoveryRPC()
        rpc.onCall = { method in if method == "thread/resume" { rpc.user = "another-user" } }
        await model.reconcileRecovery(using: rpc)
        XCTAssertTrue(rpc.starts.isEmpty)
        rpc.onCall = nil
        rpc.user = "synthetic-user"
        await model.reconcileRecovery(using: rpc)
        XCTAssertEqual(rpc.starts.count, 1)
    }

    func testRealModelExhaustionRecoveryMissedResetRestartAndExactDispatch() async {
        let first = model()
        first.selectedThreadIds = ["one", "two"]
        first.continueCommand = "Resume the original task\nexactly"
        let rpc = MockRecoveryRPC()
        rpc.quotaUsed = 100
        await first.reconcileRecovery(using: rpc)
        XCTAssertTrue(rpc.starts.isEmpty)
        // Startup after a missed reset, with settings restored before reconciliation.
        let restarted = model()
        XCTAssertEqual(restarted.selectedThreadIds, ["one", "two"])
        rpc.quotaUsed = 0
        await restarted.reconcileRecovery(using: rpc)
        XCTAssertEqual(rpc.starts.compactMap { $0["threadId"] as? String }, ["one", "two"])
        for start in rpc.starts {
            XCTAssertEqual((start["input"] as? [[String: String]])?.first?["text"], "Resume the original task\nexactly")
            XCTAssertNil(start["cwd"])
            XCTAssertNil(start["approvalPolicy"])
            XCTAssertNil(start["sandboxPolicy"])
        }
        await restarted.reconcileRecovery(using: rpc)
        await model().reconcileRecovery(using: rpc)
        XCTAssertEqual(rpc.starts.count, 2)
    }

    func testToggleAndDeselectionDuringTransportPreflight() async {
        for deselect in [false, true] {
            let model = model()
            model.selectedThreadIds = ["one"]
            let rpc = MockRecoveryRPC()
            rpc.onCall = { method in
                if method == "thread/resume" {
                    if deselect { model.selectedThreadIds = [] } else { model.autoContinue = false }
                }
            }
            await model.reconcileRecovery(using: rpc)
            XCTAssertTrue(rpc.starts.isEmpty)
            model.autoContinue = true
        }
    }

    func testExhaustionDuringBatchRetainsSecondThread() async {
        let model = model()
        model.selectedThreadIds = ["one", "two"]
        let rpc = MockRecoveryRPC()
        rpc.onCall = { method in if method == "account/rateLimits/read", rpc.quotaReads >= 2 { rpc.quotaUsed = 100 } }
        await model.reconcileRecovery(using: rpc)
        XCTAssertEqual(rpc.starts.count, 1)
        rpc.onCall = nil
        rpc.quotaUsed = 0
        await model.reconcileRecovery(using: rpc)
        XCTAssertEqual(rpc.starts.count, 2)
    }

    func testTimeoutAfterSubmissionDoesNotRetryOrFallbackAfterRestart() async {
        let model = model()
        model.selectedThreadIds = ["one"]
        let rpc = MockRecoveryRPC()
        rpc.failure = ("turn/start", AppServerRequestTimeout())
        await model.reconcileRecovery(using: rpc)
        await self.model().reconcileRecovery(using: rpc)
        XCTAssertEqual(rpc.starts.count, 1)
        XCTAssertTrue(model.logLines.contains { $0.en.contains("uncertain") })
    }

    func testActiveWrongThreadPermissionAndUnsupportedProtocolNeverSend() async throws {
        for mode in 0..<4 {
            let model = model()
            let id = "mode\(mode)"
            try store.add(id)
            model.selectedThreadIds = [id]
            let rpc = MockRecoveryRPC()
            if mode == 0 { rpc.runtimeStatus = "active" }
            if mode == 1 { rpc.wrongThread = true }
            if mode == 2 { rpc.failure = ("thread/resume", JSONRPCError(code: -32001, message: "permission denied", data: nil)) }
            if mode == 3 { rpc.directInput = false }
            await model.reconcileRecovery(using: rpc)
            XCTAssertTrue(rpc.starts.isEmpty)
        }
    }

    func testAccountMismatchAndUnavailableMetadataNeverSend() async throws {
        let model = model()
        model.selectedThreadIds = ["one"]
        let rpc = MockRecoveryRPC()
        rpc.account = "other-account"
        await model.reconcileRecovery(using: rpc)
        XCTAssertTrue(rpc.starts.isEmpty)
        rpc.account = "synthetic-account"
        try store.execute("UPDATE threads SET creator_account_id=NULL")
        await model.reconcileRecovery(using: rpc)
        XCTAssertTrue(rpc.starts.isEmpty)
        try store.execute("UPDATE threads SET creator_account_id='synthetic-account'")
        await model.reconcileRecovery(using: rpc)
        XCTAssertEqual(rpc.starts.count, 1)
    }

    func testCompletedCancelledArchivedAndSupersededFailuresNeverAutoSend() async throws {
        let model = model()
        model.selectedThreadIds = ["one", "two"]
        let rpc = MockRecoveryRPC()
        try store.execute("INSERT INTO thread_turns VALUES ('one','later',2,'completed',NULL,200)", history: true)
        try store.execute("UPDATE threads SET archived=1 WHERE id='two'")
        await model.reconcileRecovery(using: rpc)
        XCTAssertTrue(rpc.starts.isEmpty)
        try store.execute("UPDATE threads SET archived=0")
        try store.execute("UPDATE thread_turns SET status='interrupted' WHERE thread_id='two'", history: true)
        await model.reconcileRecovery(using: rpc)
        XCTAssertTrue(rpc.starts.isEmpty)
    }

    func testManualIdleChatAndCLIExplicitTargetPreserveSelectionAndQuotaGate() async throws {
        let model = model()
        model.selectedThreadIds = ["two"]
        model.autoContinue = false
        try store.execute("UPDATE thread_turns SET status='completed' WHERE thread_id='one'", history: true)
        let rpc = MockRecoveryRPC()
        rpc.latestStatus = "completed"
        rpc.quotaUsed = 100
        await model.reconcileRecovery(using: rpc, manual: true, explicitThreadId: "one")
        XCTAssertTrue(rpc.starts.isEmpty)
        rpc.quotaUsed = 0
        await model.reconcileRecovery(using: rpc, manual: true, explicitThreadId: "one")
        XCTAssertEqual(rpc.starts.count, 1)
        XCTAssertEqual(rpc.starts[0]["threadId"] as? String, "one")
        XCTAssertEqual(model.selectedThreadIds, ["two"])
    }

    func testGUIFallbackRefusesUnverifiableTargetWithoutTyping() {
        XCTAssertThrowsError(try AppleScriptAutomation.sendContinue(threadId: "synthetic", command: "Continue"))
    }

    func testAdditionalQuotaBucketAndUnknownSnapshotBlockRecovery() {
        XCTAssertFalse(AutoContinueEngine.quotaAllowsRecovery(["rateLimits": [:]]))
        XCTAssertTrue(AutoContinueEngine.quotaAllowsRecovery(["rateLimits": ["secondary": ["usedPercent": 0, "windowDurationMins": 10080]]]))
        XCTAssertFalse(AutoContinueEngine.quotaAllowsRecovery(["rateLimits": ["primary": ["usedPercent": 0]], "rateLimitsByLimitId": ["other": ["primary": ["usedPercent": 100]]]]))
        XCTAssertFalse(AutoContinueEngine.quotaAllowsRecovery(["rateLimits": ["primary": ["usedPercent": 100], "secondary": ["usedPercent": 0]]]))
    }

    func testLatestTurnChangesDuringQuotaReadEvenWithStaleSQLite() async {
        let model = model()
        model.selectedThreadIds = ["one"]
        let rpc = MockRecoveryRPC()
        rpc.onCall = { method in
            if method == "account/rateLimits/read", rpc.quotaReads == 1 {
                rpc.latestIds["one"] = "newer-completed-turn"
                rpc.latestStatus = "completed"
            }
        }
        await model.reconcileRecovery(using: rpc)
        XCTAssertTrue(rpc.starts.isEmpty)
    }

    func testLaterVerifiedInterruptionCreatesNewRecoveryEpisode() async throws {
        let model = model()
        model.selectedThreadIds = ["one"]
        let rpc = MockRecoveryRPC()
        await model.reconcileRecovery(using: rpc)
        try store.execute("INSERT INTO thread_turns VALUES ('one','second-failure',2,'failed','{\"codexErrorInfo\":\"usageLimitExceeded\"}',200)", history: true)
        rpc.latestIds["one"] = "second-failure"
        await model.reconcileRecovery(using: rpc)
        XCTAssertEqual(rpc.starts.count, 2)
    }

    func testUnknownAndExpiredQuotaAreNotPermission() {
        let response: [String: Any] = ["rateLimits": ["primary": ["usedPercent": 0, "resetsAt": 100]]]
        XCTAssertFalse(AutoContinueEngine.quotaAllowsRecovery(response, now: Date(timeIntervalSince1970: 200)))
    }


    func testCompletionNotificationMustMatchKnownAcceptedTurn() async {
        let engine = AutoContinueEngine(codexHome: store.directory.path)
        let rpc = MockRecoveryRPC()
        let candidate = RecoveryCandidate(episode: RecoveryEpisode(context: "synthetic", threadId: "one", failedTurnId: "failure-one"), cwd: "/tmp/project-one")
        let outcome = await engine.submit(client: rpc, candidate: candidate, command: "Continue", accountId: "synthetic-account", userId: "synthetic-user", allowed: { true })
        XCTAssertEqual(outcome, .accepted(turnId: "accepted-one"))
        await engine.observe(method: "turn/completed", params: ["threadId": "one", "turn": ["id": "unrelated"]], client: rpc)
        XCTAssertTrue(engine.hasOutstandingTurns)
        await engine.observe(method: "turn/completed", params: ["threadId": "one", "turn": ["id": "accepted-one"]], client: rpc)
        XCTAssertFalse(engine.hasOutstandingTurns)
    }

    func testUnknownSubmissionIgnoresDelayedUnrelatedCompletion() async {
        let engine = AutoContinueEngine(codexHome: store.directory.path)
        let rpc = MockRecoveryRPC()
        rpc.failure = ("turn/start", AppServerRequestTimeout())
        let candidate = RecoveryCandidate(episode: RecoveryEpisode(context: "synthetic", threadId: "one", failedTurnId: "failure-one"), cwd: "/tmp/project-one")
        let outcome = await engine.submit(client: rpc, candidate: candidate, command: "Continue", accountId: "synthetic-account", userId: "synthetic-user", allowed: { true })
        XCTAssertEqual(outcome, .uncertain)
        await engine.observe(method: "turn/completed", params: ["threadId": "one", "turn": ["id": "old-unrelated"]], client: rpc)
        XCTAssertTrue(engine.hasOutstandingTurns)
    }

    func testReconciliationReleasesCompletedTurnAfterMissedNotification() async {
        let engine = AutoContinueEngine(codexHome: store.directory.path)
        let rpc = MockRecoveryRPC()
        let candidate = RecoveryCandidate(episode: RecoveryEpisode(context: "synthetic", threadId: "one", failedTurnId: "failure-one"), cwd: "/tmp/project-one")
        _ = await engine.submit(client: rpc, candidate: candidate, command: "Continue", accountId: "synthetic-account", userId: "synthetic-user", allowed: { true })
        rpc.latestIds["one"] = "accepted-one"
        rpc.latestStatus = "completed"
        await engine.reconcileOutstanding(client: rpc)
        XCTAssertFalse(engine.hasOutstandingTurns)
        XCTAssertTrue(rpc.calls.contains { $0.0 == "thread/unsubscribe" })
    }


    func testLostResumeResponseReleasesPreflightOwnershipWithoutStartingTurn() async {
        let rpc = MockRecoveryRPC()
        rpc.failure = ("thread/resume", AppServerRequestTimeout())
        let model = model()
        model.selectedThreadIds = ["one"]
        await model.reconcileRecovery(using: rpc)
        XCTAssertTrue(rpc.starts.isEmpty)
        XCTAssertTrue(rpc.calls.contains { $0.0 == "thread/unsubscribe" })
    }


    func testQuotaRevocationDuringFinalPreflightPreventsDispatch() async {
        let model = model()
        model.selectedThreadIds = ["one"]
        let rpc = MockRecoveryRPC()
        rpc.onCall = { method in
            if method == "thread/read", rpc.quotaReads == 2 {
                rpc.quotaUsed = 100
                rpc.submissionGeneration += 1
            }
        }
        await model.reconcileRecovery(using: rpc)
        XCTAssertTrue(rpc.starts.isEmpty)
    }


    func testOutstandingReconciliationDefersSameThreadSubmissionUntilCleanup() async {
        let engine = AutoContinueEngine(codexHome: store.directory.path)
        let rpc = MockRecoveryRPC()
        let old = RecoveryCandidate(episode: RecoveryEpisode(context: "synthetic", threadId: "one", failedTurnId: "failure-one"), cwd: "/tmp/project-one")
        _ = await engine.submit(client: rpc, candidate: old, command: "Continue", accountId: "synthetic-account", userId: "synthetic-user", allowed: { true })
        rpc.latestIds["one"] = "accepted-one"
        rpc.latestStatus = "completed"
        let started = expectation(description: "completion lookup is delayed")
        var resume: CheckedContinuation<Void, Never>?
        rpc.onCallAsync = { method in
            if method == "thread/turns/list" {
                await withCheckedContinuation { continuation in resume = continuation; started.fulfill() }
            }
        }
        let reconciliation = Task { await engine.reconcileOutstanding(client: rpc) }
        await fulfillment(of: [started], timeout: 1)
        let next = RecoveryCandidate(episode: RecoveryEpisode(context: "synthetic", threadId: "one", failedTurnId: "next-failure"), cwd: "/tmp/project-one")
        let deferred = await engine.submit(client: rpc, candidate: next, command: "Continue", accountId: "synthetic-account", userId: "synthetic-user", allowed: { true })
        XCTAssertEqual(deferred, .deferred)
        resume?.resume()
        await reconciliation.value
        rpc.onCallAsync = nil
        rpc.latestIds["one"] = "next-failure"
        rpc.latestStatus = "failed"
        let accepted = await engine.submit(client: rpc, candidate: next, command: "Continue", accountId: "synthetic-account", userId: "synthetic-user", allowed: { true })
        XCTAssertEqual(accepted, .accepted(turnId: "accepted-one-2"))
        XCTAssertTrue(engine.hasOutstandingTurns)
    }

}

extension RecoveryIntegrationTests {
    func testConflictingTurnDuringPreflightBlocksRecovery() async throws {
        let app = model()
        app.selectedThreadIds = ["one"]
        let rpc = MockRecoveryRPC()
        let database = try XCTUnwrap(store)
        rpc.onCall = { method in
            if method == "thread/resume" {
                do {
                    try database.execute("INSERT INTO thread_turns VALUES ('one','conflict',1,'completed',NULL,200)", history: true)
                } catch { XCTFail("Could not insert conflicting turn: \(error)") }
            }
        }
        await app.reconcileRecovery(using: rpc)
        XCTAssertTrue(rpc.calls.contains { $0.0 == "thread/resume" })
        XCTAssertTrue(rpc.starts.isEmpty)
    }
}
