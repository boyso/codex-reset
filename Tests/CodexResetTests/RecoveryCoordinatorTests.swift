import XCTest
#if SWIFT_PACKAGE
@testable import CodexReset
#endif

@MainActor
final class RecoveryCoordinatorTests: XCTestCase {
    private var directory: URL!
    private var date = Date(timeIntervalSince1970: 1_000)

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func coordinator() -> RecoveryCoordinator {
        RecoveryCoordinator(journal: RecoveryJournal(url: directory.appendingPathComponent("recovery.json")), now: { self.date })
    }

    private func candidate(_ thread: String = "one", turn: String = "failure") -> RecoveryCandidate {
        RecoveryCandidate(episode: RecoveryEpisode(context: "synthetic-account", threadId: thread, failedTurnId: turn), cwd: "/tmp/project-\(thread)")
    }

    func testMissedResetMultipleProjectsExactCommandAndDurableDeduplication() async {
        let candidates = [candidate(), candidate("two"), candidate()]
        let selected: Set<String> = ["one", "two"]
        var sent: [(String, String)] = []
        let submit: (RecoveryCandidate, String, @escaping () -> Bool) async -> RecoveryOutcome = { c, command, allowed in
            XCTAssertTrue(allowed())
            sent.append((c.episode.threadId, command))
            return .accepted(turnId: "accepted-\(c.episode.threadId)")
        }
        let first = coordinator()
        await first.reconcile(candidates: candidates, enabled: { true }, selected: { selected }, command: { "Resume precisely\nwith custom text" }, eligible: { _ in true }, quota: { false }, submit: submit)
        XCTAssertTrue(sent.isEmpty)
        // A current available snapshot suffices; no observed reset edge is needed.
        await first.reconcile(candidates: candidates, enabled: { true }, selected: { selected }, command: { "Resume precisely\nwith custom text" }, eligible: { _ in true }, quota: { true }, submit: submit)
        await coordinator().reconcile(candidates: candidates, enabled: { true }, selected: { selected }, command: { "Resume precisely\nwith custom text" }, eligible: { _ in true }, quota: { true }, submit: submit)
        XCTAssertEqual(sent.map(\.0), ["one", "two"])
        XCTAssertEqual(sent.map(\.1), Array(repeating: "Resume precisely\nwith custom text", count: 2))
    }

    func testToggleAndDeselectionDuringAsyncQuotaReadPreventSend() async {
        for toggle in [true, false] {
            var enabled = true
            var selected: Set<String> = ["one"]
            var sent = 0
            await coordinator().reconcile(candidates: [candidate()], enabled: { enabled }, selected: { selected }, command: { "Continue" }, eligible: { _ in true }, quota: {
                if toggle { enabled = false } else { selected.removeAll() }
                return true
            }, submit: { _, _, _ in sent += 1; return .uncertain })
            XCTAssertEqual(sent, 0)
        }
    }

    func testQuotaIsRecheckedBetweenSendsAndPendingWorkSurvives() async {
        var reads = 0
        var sent: [String] = []
        let coordinator = coordinator()
        let submit: (RecoveryCandidate, String, @escaping () -> Bool) async -> RecoveryOutcome = { c, _, _ in
            sent.append(c.episode.threadId)
            return .accepted(turnId: "accepted")
        }
        await coordinator.reconcile(candidates: [candidate(), candidate("two")], enabled: { true }, selected: { ["one", "two"] }, command: { "Continue" }, eligible: { _ in true }, quota: { reads += 1; return reads == 1 }, submit: submit)
        XCTAssertEqual(sent, ["one"])
        await coordinator.reconcile(candidates: [candidate(), candidate("two")], enabled: { true }, selected: { ["one", "two"] }, command: { "Continue" }, eligible: { _ in true }, quota: { true }, submit: submit)
        XCTAssertEqual(sent, ["one", "two"])
    }

    func testUncertainDeliveryAndCrashIntentNeverBlindlyRetry() async throws {
        let c = candidate()
        let journal = RecoveryJournal(url: directory.appendingPathComponent("recovery.json"))
        XCTAssertTrue(try journal.acquire())
        try journal.set(RecoveryRecord(phase: .inFlight), for: c.episode)
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("recovery.json").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        journal.release()
        var sends = 0
        var phases: [RecoveryPhase] = []
        let recovery = coordinator()
        recovery.onStatus = { phases.append($0) }
        await recovery.reconcile(candidates: [c], enabled: { true }, selected: { ["one"] }, command: { "Continue" }, eligible: { _ in true }, quota: { true }, submit: { _, _, _ in sends += 1; return .uncertain })
        XCTAssertEqual(sends, 0)
        XCTAssertEqual(phases, [.uncertain])
        // A later, verified failure is a distinct recovery episode.
        await recovery.reconcile(candidates: [candidate(turn: "new-failure")], enabled: { true }, selected: { ["one"] }, command: { "Continue" }, eligible: { _ in true }, quota: { true }, submit: { _, _, _ in sends += 1; return .uncertain })
        await coordinator().reconcile(candidates: [candidate(turn: "new-failure")], enabled: { true }, selected: { ["one"] }, command: { "Continue" }, eligible: { _ in true }, quota: { true }, submit: { _, _, _ in sends += 1; return .uncertain })
        XCTAssertEqual(sends, 1)
    }

    func testBoundedBackoffOnlyForEstablishedNonDelivery() async {
        let recovery = coordinator()
        var sends = 0
        let submit: (RecoveryCandidate, String, @escaping () -> Bool) async -> RecoveryOutcome = { _, _, _ in
            sends += 1
            return .notDelivered(retryable: true)
        }
        for offset in [0.0, 0, 29, 30, 31, 150, 1_000] {
            date = Date(timeIntervalSince1970: 1_000 + offset)
            await recovery.reconcile(candidates: [candidate()], enabled: { true }, selected: { ["one"] }, command: { "Continue" }, eligible: { _ in true }, quota: { true }, submit: submit)
        }
        XCTAssertEqual(sends, 3)
    }

    func testEligibilityNoSelectionAndDisabledPreventEvenQuotaRead() async {
        for mode in 0..<3 {
            var reads = 0
            await coordinator().reconcile(candidates: [candidate()], enabled: { mode != 0 }, selected: { mode == 1 ? [] : ["one"] }, command: { "Continue" }, eligible: { _ in mode != 2 }, quota: { reads += 1; return true }, submit: { _, _, _ in XCTFail("Unexpected send"); return .uncertain })
            XCTAssertEqual(reads, 0)
        }
    }

    func testConcurrentCallbacksAreSerialized() async {
        let recovery = coordinator()
        var sends = 0
        @MainActor @Sendable func run() async {
            await recovery.reconcile(candidates: [candidate()], enabled: { true }, selected: { ["one"] }, command: { "Continue" }, eligible: { _ in true }, quota: { await Task.yield(); return true }, submit: { _, _, _ in
                sends += 1
                await Task.yield()
                return .accepted(turnId: "accepted")
            })
        }
        async let first: Void = run()
        async let second: Void = run()
        _ = await (first, second)
        XCTAssertEqual(sends, 1)
    }

    func testJournalLockAndCorruptStateFailClosed() async throws {
        let url = directory.appendingPathComponent("recovery.json")
        let first = RecoveryJournal(url: url)
        let second = RecoveryJournal(url: url)
        XCTAssertTrue(try first.acquire())
        XCTAssertFalse(try first.acquire())
        XCTAssertFalse(try second.acquire())
        first.release()
        try Data("not json".utf8).write(to: url)
        var sends = 0
        await coordinator().reconcile(candidates: [candidate()], enabled: { true }, selected: { ["one"] }, command: { "Continue" }, eligible: { _ in true }, quota: { true }, submit: { _, _, _ in sends += 1; return .uncertain })
        XCTAssertEqual(sends, 0)
    }

    func testDeferralDoesNotConsumeRetriesAndCommandEditInvalidatesPermission() async {
        let recovery = coordinator()
        var text = "Original command"
        var outcomes: [RecoveryPhase] = []
        recovery.onStatus = { outcomes.append($0) }
        for _ in 0..<4 {
            await recovery.reconcile(candidates: [candidate()], enabled: { true }, selected: { ["one"] }, command: { text }, eligible: { _ in true }, quota: { true }, submit: { _, command, allowed in
                XCTAssertEqual(command, text)
                text += " changed"
                XCTAssertFalse(allowed())
                return .deferred
            })
        }
        await recovery.reconcile(candidates: [candidate()], enabled: { true }, selected: { ["one"] }, command: { text }, eligible: { _ in true }, quota: { true }, submit: { _, _, _ in .notDelivered(retryable: true) })
        XCTAssertEqual(outcomes.last, .retryable)
    }

    func testCancellationDuringQuotaReadPreventsSubmission() async {
        let recovery = coordinator()
        var task: Task<Void, Never>!
        var sends = 0
        task = Task {
            await recovery.reconcile(candidates: [self.candidate()], enabled: { true }, selected: { ["one"] }, command: { "Continue" }, eligible: { _ in true }, quota: {
                task.cancel()
                return true
            }, submit: { _, _, _ in sends += 1; return .uncertain })
        }
        await task.value
        XCTAssertEqual(sends, 0)
    }


    func testConfirmedHistoryDoesNotReportANewAcceptance() async {
        let first = coordinator()
        await first.reconcile(candidates: [candidate()], enabled: { true }, selected: { ["one"] }, command: { "Continue" }, eligible: { _ in true }, quota: { true }, submit: { _, _, _ in .accepted(turnId: "accepted") })
        let restarted = coordinator()
        var phases: [RecoveryPhase] = []
        restarted.onStatus = { phases.append($0) }
        await restarted.reconcile(candidates: [candidate()], enabled: { true }, selected: { ["one"] }, command: { "Continue" }, eligible: { _ in true }, quota: { true }, submit: { _, _, _ in XCTFail("Confirmed episode must not send"); return .uncertain })
        XCTAssertTrue(phases.isEmpty, "Historical confirmation is not a new acceptance event")
        await restarted.reconcile(candidates: [candidate(turn: "later-failure")], enabled: { true }, selected: { ["one"] }, command: { "Continue" }, eligible: { _ in true }, quota: { true }, submit: { _, _, _ in .accepted(turnId: "new-accepted") })
        XCTAssertEqual(phases.filter { $0 == .confirmed }.count, 1)
    }

}
