import Foundation

enum CodexTimestamp {
    static func seconds(_ value: Int) -> Date {
        Date(timeIntervalSince1970: TimeInterval(value))
    }

    static func milliseconds(_ value: Int) -> Date {
        Date(timeIntervalSince1970: TimeInterval(value) / 1_000)
    }
}

/// Formats absolute instants using the current macOS time zone and clock preferences.
struct TimePresentation {
    var locale: Locale = .autoupdatingCurrent
    var timeZone: TimeZone = .autoupdatingCurrent

    func dateAndTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    func logTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.timeStyle = .medium
        return formatter.string(from: date)
    }

    func futureReset(_ seconds: Int?, now: Date = Date()) -> String? {
        guard let seconds, Double(seconds) > now.timeIntervalSince1970 else { return nil }
        return dateAndTime(CodexTimestamp.seconds(seconds))
    }

    /// Error text is only an instant when it carries an explicit ISO 8601 offset.
    /// The usual English time-only hint cannot establish a date or source zone.
    func absoluteRecoveryHint(_ hint: String?, failedAt: Date, now: Date = Date()) -> Date? {
        guard let hint else { return nil }
        let value = hint.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard value.range(of: #"(?:Z|[+-]\d{2}:\d{2})$"#, options: .regularExpression) != nil else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let instant = formatter.date(from: value) ?? {
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.date(from: value)
        }()
        guard let instant, instant >= failedAt, instant > now else { return nil }
        return instant
    }

    static func remainingSeconds(until reset: Int, now: Date) -> TimeInterval {
        Double(reset) - now.timeIntervalSince1970
    }

    var timeZoneLabel: String { timeZone.identifier }
}
