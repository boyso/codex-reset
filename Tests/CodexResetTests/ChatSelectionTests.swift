import XCTest
@testable import CodexReset

@MainActor
final class ChatSelectionTests: XCTestCase {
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

    func testDefaultSelectionMigrationAndScopedOverridesAcrossRestart() throws {
        preferences.set(["manual", "two"], forKey: "selectedThreadIds")
        let first = model()
        XCTAssertTrue(first.automaticallySelectLimited)
        first.refreshPausedThreads()
        XCTAssertEqual(first.usageLimitedThreads.count, 2)
        XCTAssertTrue(first.otherPausedThreads.isEmpty)
        XCTAssertEqual(first.selectedThreadIds, ["manual", "one", "two"])
        first.automaticallySelectLimited = false
        XCTAssertEqual(first.selectedThreadIds, ["manual", "two"])
        let next = model()
        XCTAssertFalse(next.automaticallySelectLimited)
        next.refreshPausedThreads()
        XCTAssertEqual(next.usageLimitedThreads.count, 2)
        next.automaticallySelectLimited = true
        next.setSelected(["one", "two"], false)
        try store.execute("UPDATE threads SET title='Renamed'")
        let restarted = model()
        restarted.refreshPausedThreads()
        restarted.automaticallySelectLimited = false
        restarted.automaticallySelectLimited = true
        XCTAssertEqual(restarted.selectedThreadIds, ["manual"])
        try store.execute("UPDATE thread_turns SET turn_id='later' WHERE thread_id='one'", history: true)
        restarted.refreshPausedThreads()
        XCTAssertEqual(restarted.selectedThreadIds, ["manual", "one"])
        restarted.setSelected(["two"], true)
        restarted.automaticallySelectLimited = false
        XCTAssertEqual(restarted.selectedThreadIds, ["manual", "two"])
    }

    func testAutomaticSelectionTracksNewAndResolvedFailuresAndReadErrors() throws {
        let app = model()
        app.refreshPausedThreads()
        app.setSelected(["one"], false)
        try store.add("new")
        app.refreshPausedThreads()
        XCTAssertEqual(app.selectedThreadIds, ["two", "new"])
        try store.execute("ALTER TABLE threads RENAME TO unavailable")
        app.refreshPausedThreads()
        XCTAssertFalse(app.interruptionsCurrent)
        XCTAssertTrue(app.selectedThreadIds.isEmpty)
        try store.execute("ALTER TABLE unavailable RENAME TO threads")
        app.refreshPausedThreads()
        XCTAssertEqual(app.selectedThreadIds, ["two", "new"])
        try store.execute("UPDATE thread_turns SET status='completed'", history: true)
        app.refreshPausedThreads()
        XCTAssertTrue(app.interruptionsCurrent)
        XCTAssertTrue(app.usageLimitedThreads.isEmpty)
        XCTAssertTrue(app.selectedThreadIds.isEmpty)
    }

    func testDismissalWhileOwnershipIsMissingAppliesWhenMetadataReturns() throws {
        let app = model()
        app.setSelected(["one"], true)
        try store.execute("UPDATE threads SET creator_user_id=NULL WHERE id='one'")
        app.refreshPausedThreads()
        XCTAssertEqual(app.otherPausedThreads.map(\.threadId), ["one"])
        app.setSelected(["one"], false)
        try store.execute("UPDATE threads SET creator_user_id='synthetic-user'")
        let next = model()
        next.refreshPausedThreads()
        XCTAssertEqual(next.usageLimitedThreads.count, 2)
        XCTAssertEqual(next.selectedThreadIds, ["two"])
    }

    func testAutomaticChecksUseExistingQuotaAndEpisodeGuards() async throws {
        let app = model()
        app.refreshPausedThreads()
        let rpc = MockRecoveryRPC()
        app.autoContinue = false
        await app.reconcileRecovery(using: rpc)
        XCTAssertTrue(rpc.calls.isEmpty)
        app.autoContinue = true
        rpc.quotaUsed = 100
        await app.reconcileRecovery(using: rpc)
        XCTAssertTrue(rpc.starts.isEmpty)
        rpc.quotaUsed = 0
        try store.execute("UPDATE thread_turns SET turn_id='new' WHERE thread_id='two'", history: true)
        rpc.latestIds["two"] = "new"
        await app.reconcileRecovery(using: rpc)
        XCTAssertEqual(rpc.starts.count, 1)
        let restarted = model()
        restarted.refreshPausedThreads()
        await restarted.reconcileRecovery(using: rpc)
        await restarted.reconcileRecovery(using: rpc)
        XCTAssertEqual(rpc.starts.compactMap { $0["threadId"] as? String }, ["one", "two"])
    }

    func testDisableAutomaticChecksDuringPreflight() async {
        let app = model()
        app.refreshPausedThreads()
        let rpc = MockRecoveryRPC()
        rpc.onCall = { if $0 == "thread/resume" { app.automaticallySelectLimited = false } }
        await app.reconcileRecovery(using: rpc)
        XCTAssertTrue(rpc.starts.isEmpty)
    }

    func testContinueNowDoesNotTreatDerivedChecksAsManualPicks() async throws {
        let app = model()
        app.setSelected(["two"], true)
        app.refreshPausedThreads()
        try store.execute("UPDATE thread_turns SET status='completed'", history: true)
        let rpc = MockRecoveryRPC()
        rpc.latestStatus = "completed"
        await app.reconcileRecovery(using: rpc, manual: true)
        XCTAssertEqual(rpc.starts.compactMap { $0["threadId"] as? String }, ["two"])
    }
}
