import Foundation

enum ResetTimestamp {
    static func text(_ date: Date, locale: Locale = .autoupdatingCurrent,
                     timeZone: TimeZone = .autoupdatingCurrent) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEE MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
