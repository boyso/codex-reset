import XCTest
@testable import CodexReset

final class ResetTimestampTests: XCTestCase {
    func testWeekdayFollowsLocalDateAcrossMidnight() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-27T00:30:00Z"))
        let locale = Locale(identifier: "en_US_POSIX")
        let brazil = try XCTUnwrap(TimeZone(identifier: "America/Sao_Paulo"))
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        XCTAssertEqual(ResetTimestamp.text(date, locale: locale, timeZone: brazil), "Sat 12-26 21:30")
        XCTAssertEqual(ResetTimestamp.text(date, locale: locale, timeZone: utc), "Sun 12-27 00:30")
    }

    func testLocalizedWeekdayPreservesCompactDateAndTime() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-26T18:58:00Z"))
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let text = ResetTimestamp.text(date, locale: Locale(identifier: "zh_CN"), timeZone: utc)
        XCTAssertTrue(text.contains("周六") || text.contains("星期六"), text)
        XCTAssertTrue(text.hasSuffix("12-26 18:58"), text)
    }
}
