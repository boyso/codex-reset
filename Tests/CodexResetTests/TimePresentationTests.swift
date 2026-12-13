import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import CodexReset
#endif

final class TimePresentationTests: XCTestCase {
    private let english24 = Locale(identifier: "en_GB")

    private func instant(_ text: String) -> Date {
        let formatter = ISO8601DateFormatter()
        return formatter.date(from: text)!
    }

    private func presentation(_ zone: String, locale: Locale = Locale(identifier: "en_GB")) -> TimePresentation {
        TimePresentation(locale: locale, timeZone: TimeZone(identifier: zone)!)
    }

    func testUnixSecondsAndMillisecondsStayDistinct() {
        let seconds = CodexTimestamp.seconds(1_797_166_269)
        let milliseconds = CodexTimestamp.milliseconds(1_797_166_269_862)
        XCTAssertEqual(seconds.timeIntervalSince1970, 1_797_166_269)
        XCTAssertEqual(milliseconds.timeIntervalSince(seconds), 0.862, accuracy: 0.001)
    }

    func testNamedZonesAndFractionalOffsetsAtYearRollover() {
        let date = instant("2026-01-01T00:30:00Z")
        let expected = [
            "UTC": ("2026", "00:30"),
            "America/Sao_Paulo": ("2025", "21:30"),
            "America/New_York": ("2025", "19:30"),
            "Europe/Lisbon": ("2026", "00:30"),
            "Asia/Kolkata": ("2026", "06:00"),
            "Asia/Kathmandu": ("2026", "06:15"),
            "Pacific/Auckland": ("2026", "13:30")
        ]
        for (zone, (year, time)) in expected {
            let output = presentation(zone).dateAndTime(date)
            XCTAssertTrue(output.contains(year), "\(zone): \(output)")
            XCTAssertTrue(output.contains(time), "\(zone): \(output)")
        }
    }

    func testDaylightSavingTransitions() {
        let cases = [
            ("America/New_York", "2026-03-08T06:30:00Z", "2026-03-08T07:30:00Z", "01:30", "03:30"),
            ("Europe/Lisbon", "2026-03-29T00:30:00Z", "2026-03-29T01:30:00Z", "00:30", "02:30"),
            ("Pacific/Auckland", "2026-09-26T13:30:00Z", "2026-09-26T14:30:00Z", "01:30", "03:30")
        ]
        for (zone, before, after, oldTime, newTime) in cases {
            let view = presentation(zone)
            XCTAssertTrue(view.dateAndTime(instant(before)).contains(oldTime), zone)
            XCTAssertTrue(view.dateAndTime(instant(after)).contains(newTime), zone)
        }
    }

    func testExplicitISOOffsetsAndHistoricalRecoveryHints() throws {
        let view = presentation("America/Sao_Paulo")
        let failed = instant("2026-12-13T12:00:00Z")
        let now = instant("2026-12-13T12:30:00Z")
        let hint = view.absoluteRecoveryHint("2026-12-13T14:45:00+05:45", failedAt: failed, now: now)
        XCTAssertNil(hint) // An explicit offset can still describe an event before failure.
        let future = view.absoluteRecoveryHint("2026-12-14T01:15:00+05:45.", failedAt: failed, now: now)
        XCTAssertEqual(future, instant("2026-12-13T19:30:00Z"))
        let fractional = try XCTUnwrap(view.absoluteRecoveryHint("2026-12-13T19:30:00.250Z", failedAt: failed, now: now))
        XCTAssertEqual(fractional.timeIntervalSince1970,
                       instant("2026-12-13T19:30:00Z").timeIntervalSince1970 + 0.25, accuracy: 0.001)
        XCTAssertNil(view.absoluteRecoveryHint("2026-12-13T11:00:00Z", failedAt: failed, now: now))
        XCTAssertNil(view.absoluteRecoveryHint("2026-12-13T15:00:00", failedAt: failed, now: now))
        XCTAssertNil(view.absoluteRecoveryHint("7:19 PM", failedAt: failed, now: now))
        XCTAssertNil(view.absoluteRecoveryHint("not a date", failedAt: failed, now: now))
    }

    func testResetAndHistoryShareTheSameInstantAcrossZones() {
        let reset = 1_797_166_269
        let now = CodexTimestamp.seconds(reset - 90)
        for zone in ["UTC", "America/Sao_Paulo", "Asia/Kathmandu", "Pacific/Auckland"] {
            let view = presentation(zone)
            XCTAssertEqual(view.futureReset(reset, now: now), view.dateAndTime(CodexTimestamp.seconds(reset)))
            XCTAssertNil(view.futureReset(reset, now: CodexTimestamp.seconds(reset)))
            XCTAssertEqual(TimePresentation.remainingSeconds(until: reset, now: now), 90)
        }
    }

    func testLocaleClockPreferenceAndLogInstantFormatting() {
        let date = instant("2026-06-15T16:05:06Z")
        let twelve = presentation("UTC", locale: Locale(identifier: "en_US@hours=h12"))
        let twentyFour = presentation("UTC", locale: Locale(identifier: "en_US@hours=h23"))
        XCTAssertTrue(twelve.dateAndTime(date).contains("PM"))
        XCTAssertTrue(twentyFour.dateAndTime(date).contains("16:05"))
        XCTAssertFalse(twentyFour.dateAndTime(date).contains("PM"))
        XCTAssertTrue(presentation("UTC", locale: english24).dateAndTime(date).contains("16:05"))
        XCTAssertNotEqual(twelve.logTime(date), presentation("Asia/Kolkata", locale: Locale(identifier: "en_US_POSIX")).logTime(date))
    }

    func testExistingHistoryLogReformatsStoredInstants() {
        let start = instant("2026-12-31T23:30:00Z")
        let reset = instant("2027-01-01T04:30:00Z")
        let event = UsageResetEvent(windowStart: start, nextResetAt: reset, usedPercent: 43, detectedAt: start)
        let entry = LogEntry(time: start, zh: "", en: "", resetWindow: event)
        let brazil = presentation("America/Sao_Paulo")
        let nepal = presentation("Asia/Kathmandu")
        XCTAssertTrue(entry.display(using: brazil).contains(brazil.dateAndTime(reset)))
        XCTAssertTrue(entry.display(using: nepal).contains(nepal.dateAndTime(reset)))
        XCTAssertNotEqual(entry.display(using: brazil), entry.display(using: nepal))
        XCTAssertNotEqual(brazil.logTime(entry.time), nepal.logTime(entry.time))
    }

    @MainActor
    func testCountdownUsesAbsoluteTimeWithSyntheticQuota() throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(false, forKey: "autoContinue")
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel(codexHome: home.path, preferences: defaults,
                             recoveryJournalURL: home.appendingPathComponent("journal.json"))
        model.rateLimits = try JSONDecoder().decode(AccountRateLimits.self, from: Data("""
        {"rateLimits":{"primary":{"usedPercent":100,"windowDurationMins":300,"resetsAt":1797166269}}}
        """.utf8))
        let now = CodexTimestamp.seconds(1_797_166_269 - 5_400)
        let before = model.countdownText(now: now)
        _ = presentation("Pacific/Auckland").dateAndTime(CodexTimestamp.seconds(1_797_166_269))
        _ = presentation("America/Sao_Paulo").dateAndTime(CodexTimestamp.seconds(1_797_166_269))
        XCTAssertEqual(model.countdownText(now: now), before)
        XCTAssertNotNil(before)
    }

    @MainActor
    func testSystemTimeZoneAndLocaleNotificationsRequestPresentationRefresh() async {
        let center = NotificationCenter()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(false, forKey: "autoContinue")
        let model = AppModel(codexHome: directory.path, preferences: defaults,
                             recoveryJournalURL: directory.appendingPathComponent("journal.json"), presentationCenter: center)
        model.observePresentationChanges()
        let initial = model.presentationRevision
        center.post(name: .NSSystemTimeZoneDidChange, object: nil)
        center.post(name: NSLocale.currentLocaleDidChangeNotification, object: nil)
        for _ in 0..<10 where model.presentationRevision != initial + 2 { await Task.yield() }
        XCTAssertEqual(model.presentationRevision, initial + 2)
    }
}
