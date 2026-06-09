import Foundation

/// Local-calendar helpers. `day` strings are 'YYYY-MM-DD' in the user's timezone.
enum DateUtils {
    static let calendar = Calendar.current

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = calendar
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func dayString(_ date: Date) -> String { dayFormatter.string(from: date) }

    static func startOfDay(_ date: Date) -> Date { calendar.startOfDay(for: date) }

    static func endOfDay(_ date: Date) -> Date {
        calendar.date(byAdding: DateComponents(day: 1, second: -1), to: startOfDay(date)) ?? date
    }

    /// Monday-anchored week containing `date`, as 7 day-start Dates.
    static func weekDays(containing date: Date) -> [Date] {
        let weekday = calendar.component(.weekday, from: date) // 1=Sun…7=Sat
        let deltaToMonday = (weekday + 5) % 7
        let monday = calendar.date(byAdding: .day, value: -deltaToMonday, to: startOfDay(date))!
        return (0..<7).map { calendar.date(byAdding: .day, value: $0, to: monday)! }
    }

    static func shift(_ date: Date, days: Int) -> Date {
        calendar.date(byAdding: .day, value: days, to: date) ?? date
    }
}
