import Foundation
import Observation

/// One renderable block on the day timeline.
struct DayBlock: Identifiable {
    var id: Int64
    var appName: String
    var title: String?
    var start: Date
    var end: Date
    var duration: Double { end.timeIntervalSince(start) }
}

/// App total over a range (week view).
struct AppTotal: Identifiable {
    var appName: String
    var seconds: Double
    var id: String { appName }
}

/// Time spent on one window title (or "(no window title)") within an app.
struct TitleTotal: Identifiable {
    let id = UUID()
    var label: String
    var seconds: Double
    var count: Int
}

/// Time on a single weekday within an app.
struct DayTotal: Identifiable {
    let id = UUID()
    var label: String
    var seconds: Double
}

/// Expanded breakdown for one app: which windows, and which days.
struct AppDetail {
    var titles: [TitleTotal]
    var perDay: [DayTotal]
    var maxDaySeconds: Double
}

@Observable
@MainActor
final class DashboardModel {
    enum Mode: String, CaseIterable, Identifiable { case day = "Day", week = "Week"; var id: String { rawValue } }

    var date = Date()
    var mode: Mode = .day
    var isLoading = false

    init(mode: Mode = .day) { self.mode = mode }

    // Day
    private(set) var dayBlocks: [DayBlock] = []
    // Week
    private(set) var weekTotals: [DayAppTotal] = []
    // Per-app drill-down cache (keyed by app name), invalidated when week reloads
    private(set) var detailCache: [String: AppDetail] = [:]

    private let store = ActivityStore()

    // MARK: - Navigation

    func step(_ direction: Int) {
        date = DateUtils.shift(date, days: direction * (mode == .day ? 1 : 7))
    }
    func goToday() { date = Date() }

    // MARK: - Derived

    var dayBounds: ClosedRange<Date> {
        Self.dayDomain(firstStart: dayBlocks.map(\.start).min(),
                       lastEnd: dayBlocks.map(\.end).max(),
                       day: date, now: Date())
    }

    /// Chart x-domain: zoom to the active part of the day, clamped to whole
    /// hours so sparse data (e.g. one minute just after midnight) can't blow
    /// tiny blocks across the full width. Today's domain always reaches `now`
    /// so the not-yet-lived part of the zoomed window reads as empty space.
    nonisolated static func dayDomain(firstStart: Date?, lastEnd: Date?,
                                      day: Date, now: Date) -> ClosedRange<Date> {
        let sod = DateUtils.startOfDay(day)
        let eod = DateUtils.endOfDay(day)
        guard let firstStart, let lastEnd else { return sod...eod }
        let cal = Calendar.current
        let lower = max(sod, cal.dateInterval(of: .hour, for: firstStart)?.start ?? sod)
        let isToday = DateUtils.dayString(day) == DateUtils.dayString(now)
        let target = isToday ? max(lastEnd, now) : lastEnd
        let rawUpper = cal.dateInterval(of: .hour, for: target)?.end ?? eod
        let upper = min(eod, max(rawUpper, lower.addingTimeInterval(3600)))
        return lower...(upper > lower ? upper : eod)
    }

    var dayActiveSeconds: Double { dayBlocks.reduce(0) { $0 + $1.duration } }

    var weekActiveSeconds: Double { weekTotals.reduce(0) { $0 + $1.seconds } }

    var weekDayLabels: [String] {
        DateUtils.weekDays(containing: date).map { weekdayShort($0) }
    }

    /// Week rows keyed for the chart: (weekday label, app, hours).
    var weekChartRows: [(day: String, app: String, hours: Double)] {
        let dayToLabel = Dictionary(uniqueKeysWithValues:
            DateUtils.weekDays(containing: date).map { (DateUtils.dayString($0), weekdayShort($0)) })
        return weekTotals.compactMap { t in
            guard let label = dayToLabel[t.day] else { return nil }
            return (label, t.appName, Format.hours(t.seconds))
        }
    }

    var weekAppTotals: [AppTotal] {
        Dictionary(grouping: weekTotals, by: \.appName)
            .map { AppTotal(appName: $0.key, seconds: $0.value.reduce(0) { $0 + $1.seconds }) }
            .sorted { $0.seconds > $1.seconds }
    }

    // Cached: DateFormatter init is expensive and this runs per chart render.
    private static let weekdayShortFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "EEE d"; return f
    }()

    private func weekdayShort(_ date: Date) -> String {
        Self.weekdayShortFormatter.string(from: date)
    }

    // MARK: - Load

    func load() async {
        isLoading = true
        defer {
            isLoading = false
            Log.ui.info("load done: mode=\(self.mode.rawValue) day=\(self.dayBlocks.count) week=\(self.weekTotals.count)")
        }
        let now = Date().timeIntervalSince1970
        switch mode {
        case .day:
            let intervals: [AppFocus]
            do { intervals = try await store.dayIntervals(DateUtils.dayString(date)) }
            // Cancelled = a newer task owns the state now — leave it untouched.
            catch is CancellationError { return }
            catch { Log.ui.error("day load failed: \(error)"); intervals = [] }
            dayBlocks = intervals.compactMap { iv in
                guard let id = iv.id, !iv.isIdle else { return nil }   // idle shows as a gap
                let start = Date(timeIntervalSince1970: iv.startedAt)
                let end = Date(timeIntervalSince1970: iv.endedAt ?? now)
                guard end > start else { return nil }
                return DayBlock(id: id, appName: iv.appName, title: iv.title, start: start, end: end)
            }
        case .week:
            let days = DateUtils.weekDays(containing: date).map { DateUtils.dayString($0) }
            do { weekTotals = try await store.totals(days: days, now: now) }
            catch is CancellationError { return }
            catch { Log.ui.error("week load failed: \(error)"); weekTotals = [] }
            detailCache = [:] // week/date changed → stale drill-downs
        }
    }

    /// Load (and cache) the per-app breakdown for the current week: time per
    /// window title and time per weekday.
    func loadDetail(_ appName: String) async {
        guard detailCache[appName] == nil else { return }
        let now = Date().timeIntervalSince1970
        let weekDates = DateUtils.weekDays(containing: date)
        let days = weekDates.map { DateUtils.dayString($0) }
        let dayToLabel = Dictionary(uniqueKeysWithValues:
            zip(days, weekDates.map { weekdayShort($0) }))

        let intervals: [AppFocus]
        do { intervals = try await store.intervalsForApp(appName, days: days) }
        // Don't cache an empty detail just because the row collapsed mid-load.
        catch is CancellationError { return }
        catch { Log.ui.error("detail load failed: \(error)"); intervals = [] }

        var titleAgg: [String: (seconds: Double, count: Int)] = [:]
        var dayAgg: [String: Double] = [:]
        for iv in intervals where !iv.isIdle {
            let dur = (iv.endedAt ?? now) - iv.startedAt
            guard dur > 0 else { continue }
            let key = iv.title ?? ""
            titleAgg[key, default: (0, 0)].seconds += dur
            titleAgg[key]!.count += 1
            dayAgg[iv.day, default: 0] += dur
        }

        let titles = titleAgg
            .map { TitleTotal(label: $0.key.isEmpty ? "(no window title)" : $0.key,
                              seconds: $0.value.seconds, count: $0.value.count) }
            .sorted { $0.seconds > $1.seconds }
        let perDay = days.map { DayTotal(label: dayToLabel[$0] ?? $0, seconds: dayAgg[$0] ?? 0) }
        let maxDay = perDay.map(\.seconds).max() ?? 1

        detailCache[appName] = AppDetail(titles: titles, perDay: perDay, maxDaySeconds: max(maxDay, 1))
    }
}
