import XCTest
#if SWIFT_PACKAGE
@testable import CodexReset
#endif

final class QuotaSnapshotTests: XCTestCase {
    private func snapshot(_ primary: String = "null", _ secondary: String = "null", reached: String = "null", plan: String = "plus", limit: String = "codex") throws -> AccountRateLimits {
        let json = """
        {"rateLimits":{"planType":"\(plan)","limitId":"\(limit)","primary":\(primary),"secondary":\(secondary),"rateLimitReachedType":\(reached)}}
        """
        return try JSONDecoder().decode(AccountRateLimits.self, from: Data(json.utf8))
    }

    func testFullSnapshotsOmitAbsentWindowsWithoutInventingCapacity() throws {
        let fiveHour = "{\"usedPercent\":0,\"windowDurationMins\":300}"
        let weekly = "{\"usedPercent\":41,\"windowDurationMins\":10080}"
        let both = try snapshot(fiveHour, weekly)
        XCTAssertEqual(both.rateLimits.windows.map(\.windowDurationMins), [300, 10080])
        XCTAssertEqual(both.availability, .available)

        let weeklyOnly = try snapshot("null", weekly)
        XCTAssertEqual(weeklyOnly.rateLimits.windows.map(\.windowDurationMins), [10080])
        XCTAssertEqual(weeklyOnly.availability, .available)
        XCTAssertEqual(try snapshot(fiveHour).rateLimits.windows.count, 1)
        XCTAssertEqual(try snapshot().availability, .unknown)
        XCTAssertEqual(try snapshot("null", "null", reached: "\"rate_limit_reached\"").availability, .exhausted)
    }

    func testAdditionalBlockAndExpiredSnapshotCannotShowReady() throws {
        let data = Data(#"{"rateLimits":{"secondary":{"usedPercent":2}},"rateLimitsByLimitId":{"other":{"primary":{"usedPercent":100}}}}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(AccountRateLimits.self, from: data).availability, .exhausted)
        let old = try snapshot(#"{"usedPercent":2,"resetsAt":100}"#)
        XCTAssertTrue(old.hasExpiredWindow(at: Date(timeIntervalSince1970: 100)))
        XCTAssertThrowsError(try snapshot(#"{"usedPercent":2,"resetsAt":1797166269000}"#))
    }

    func testWeeklyLimitBlocksWithoutFiveHourWindow() throws {
        let weekly = "{\"usedPercent\":100,\"windowDurationMins\":10080}"
        let limits = try snapshot("null", weekly)
        XCTAssertEqual(limits.availability, .exhausted)
        XCTAssertEqual(limits.exhaustedWindows.count, 1)
    }

    func testCapabilityTransitionDoesNotConfirmRecovery() throws {
        let full = try snapshot("{\"usedPercent\":100,\"windowDurationMins\":300}", "{\"usedPercent\":20,\"windowDurationMins\":10080}")
        let weeklyOnly = try snapshot("null", "{\"usedPercent\":20,\"windowDurationMins\":10080}")
        XCTAssertFalse(weeklyOnly.confirmsRecovery(after: full))
        let recovered = try snapshot("{\"usedPercent\":0,\"windowDurationMins\":300}", "{\"usedPercent\":20,\"windowDurationMins\":10080}")
        XCTAssertTrue(recovered.confirmsRecovery(after: full))
        XCTAssertFalse(try snapshot().confirmsRecovery(after: full))
        let changedPlan = try snapshot("{\"usedPercent\":0,\"windowDurationMins\":300}", "{\"usedPercent\":20,\"windowDurationMins\":10080}", plan: "pro")
        XCTAssertFalse(changedPlan.confirmsRecovery(after: full))
        let changedBucket = try snapshot("{\"usedPercent\":0,\"windowDurationMins\":300}", "{\"usedPercent\":20,\"windowDurationMins\":10080}", limit: "other")
        XCTAssertFalse(changedBucket.confirmsRecovery(after: full))
    }

    func testAlternativeDurationAndUnknownDurationKeepTheirMeaning() throws {
        let alternative = try snapshot("{\"usedPercent\":30,\"windowDurationMins\":60}")
        XCTAssertEqual(alternative.rateLimits.windows.first?.windowDurationMins, 60)
        let unknown = try snapshot("{\"usedPercent\":0}")
        XCTAssertNil(unknown.rateLimits.windows.first?.windowDurationMins)
        XCTAssertNil(unknown.rateLimits.windows.first?.resetsAt)
    }

    func testMalformedPercentAndDurationAreRejected() {
        XCTAssertThrowsError(try snapshot("{\"usedPercent\":101}"))
        XCTAssertThrowsError(try snapshot("{\"usedPercent\":-1}"))
        XCTAssertThrowsError(try snapshot("{\"usedPercent\":20,\"windowDurationMins\":0}"))
        XCTAssertThrowsError(try snapshot("{\"windowDurationMins\":300}"))
    }

    func testWindowRemovalDoesNotCreateHistoryButRealResetDoes() throws {
        var tracker = FiveHourResetTracker()
        let blocked = try snapshot("{\"usedPercent\":100,\"windowDurationMins\":300,\"resetsAt\":100000}")
        let weekly = try snapshot("null", "{\"usedPercent\":20,\"windowDurationMins\":10080}")
        let refreshed = try snapshot("{\"usedPercent\":0,\"windowDurationMins\":300,\"resetsAt\":118000}")
        XCTAssertNil(tracker.observe(blocked, now: 99990))
        XCTAssertNil(tracker.observe(weekly, now: 100001))
        XCTAssertNil(tracker.observe(refreshed, now: 100001))
        tracker.clear()
        XCTAssertNil(tracker.observe(blocked, now: 99990))
        let event = tracker.observe(refreshed, now: 100001)
        XCTAssertEqual(event?.start, 100000)
        XCTAssertEqual(event?.next, 118000)
        XCTAssertEqual(event?.used, 0)
        tracker.clear()
        let emptyOld = try snapshot("{\"usedPercent\":0,\"windowDurationMins\":300,\"resetsAt\":200000}")
        let emptyNew = try snapshot("{\"usedPercent\":0,\"windowDurationMins\":300,\"resetsAt\":218000}")
        XCTAssertNil(tracker.observe(emptyOld, now: 199999))
        XCTAssertEqual(tracker.observe(emptyNew, now: 200001)?.start, 200000)
    }
}
