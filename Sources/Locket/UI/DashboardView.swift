import SwiftUI
import Charts

struct DashboardView: View {
    @State private var model: DashboardModel

    init(initialMode: DashboardModel.Mode = .day) {
        _model = State(initialValue: DashboardModel(mode: initialMode))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            navigationBar
            Divider()
            if model.mode == .day {
                DayView(model: model)
            } else {
                WeekView(model: model)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(minWidth: 760, minHeight: 520)
        .task(id: "\(model.mode.rawValue)-\(model.date.timeIntervalSince1970)") {
            // Keep an open dashboard live: refresh every 10s until mode/date
            // changes (the id change cancels and restarts this task).
            // Load-then-sleep, NOT sleep-then-load: when cancellation lands in
            // the sleep, the swallowed error must lead to the loop check — a
            // trailing load() would run already-cancelled, throw inside the DB
            // read, and wipe the state the replacement task just filled.
            while !Task.isCancelled {
                await model.load()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    private var navigationBar: some View {
        HStack(spacing: 12) {
            Picker("", selection: $model.mode) {
                ForEach(DashboardModel.Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(width: 160)
            .labelsHidden()

            HStack(spacing: 4) {
                Button { model.step(-1) } label: { Image(systemName: "chevron.left") }
                Button("Today") { model.goToday() }
                Button { model.step(1) } label: { Image(systemName: "chevron.right") }
            }
            .buttonStyle(.bordered)

            Text(rangeTitle).font(.headline)

            Spacer()

            DatePicker("", selection: $model.date, displayedComponents: .date)
                .labelsHidden()
                .datePickerStyle(.field)

            if model.isLoading { ProgressView().controlSize(.small) }
        }
    }

    @MainActor private static let dayTitleFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "EEEE, MMM d"; return f
    }()
    @MainActor private static let weekTitleFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MMM d"; return f
    }()

    private var rangeTitle: String {
        if model.mode == .day {
            return Self.dayTitleFormatter.string(from: model.date)
        } else {
            let days = DateUtils.weekDays(containing: model.date)
            let f = Self.weekTitleFormatter
            return "\(f.string(from: days.first!)) – \(f.string(from: days.last!))"
        }
    }
}

// MARK: - Day

private struct DayView: View {
    let model: DashboardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Active: \(Format.duration(model.dayActiveSeconds))  ·  \(model.dayBlocks.count) blocks")
                .font(.subheadline).foregroundStyle(.secondary)

            if model.dayBlocks.isEmpty {
                emptyState
            } else {
                timeline
                blockList
            }
        }
    }

    private var timeline: some View {
        Chart(model.dayBlocks) { b in
            BarMark(
                xStart: .value("Start", b.start),
                xEnd: .value("End", b.end),
                y: .value("Track", "")
            )
            .foregroundStyle(AppColor.color(for: b.appName))
            .cornerRadius(3)
        }
        .chartXScale(domain: model.dayBounds)
        .chartYAxis(.hidden)
        .chartXAxis {
            AxisMarks(values: .stride(by: .hour)) { _ in
                AxisGridLine(); AxisTick()
                AxisValueLabel(format: .dateTime.hour())
            }
        }
        .frame(height: 70)
    }

    private var blockList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(model.dayBlocks.reversed()) { b in
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 2).fill(AppColor.color(for: b.appName)).frame(width: 4, height: 28)
                        Text("\(Format.time(b.start))").font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(b.appName).font(.callout)
                            if let t = b.title { Text(t).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                        }
                        Spacer()
                        Text(Format.duration(b.duration)).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 3)
                    Divider()
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "clock.badge.questionmark").font(.largeTitle).foregroundStyle(.tertiary)
            Text("No activity recorded for this day.").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 200)
    }
}

// MARK: - Week

private struct WeekView: View {
    let model: DashboardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.weekTotals.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "calendar.badge.exclamationmark").font(.largeTitle).foregroundStyle(.tertiary)
                    Text("No activity recorded for this week.").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 200)
            } else {
                Text("Active: \(Format.duration(model.weekActiveSeconds)) this week")
                    .font(.subheadline).foregroundStyle(.secondary)
                chart
                Divider()
                totalsList
            }
        }
    }

    private var chart: some View {
        Chart(model.weekChartRows, id: \.day) { row in
            BarMark(
                x: .value("Day", row.day),
                y: .value("Hours", row.hours)
            )
            .foregroundStyle(AppColor.color(for: row.app))
        }
        .chartXScale(domain: model.weekDayLabels)
        .chartYAxis {
            AxisMarks { value in
                AxisGridLine()
                AxisValueLabel { if let h = value.as(Double.self) { Text("\(Int(h))h") } }
            }
        }
        .frame(height: 280)
    }

    private var totalsList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Time by app this week  ·  click to expand").font(.subheadline).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(model.weekAppTotals) { t in
                        WeekAppRow(total: t, model: model)
                        Divider()
                    }
                }
            }
        }
    }
}

/// One expandable app row: summary line + (on expand) window-title and per-day breakdown.
private struct WeekAppRow: View {
    let total: AppTotal
    let model: DashboardModel
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "chevron.right")
                        .font(.caption2).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Circle().fill(AppColor.color(for: total.appName)).frame(width: 10, height: 10)
                    Text(total.appName).font(.callout)
                    Spacer()
                    Text(Format.duration(total.seconds)).font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                detail.padding(.leading, 22).padding(.bottom, 4)
            }
        }
        .padding(.vertical, 3)
        .task(id: expanded) { if expanded { await model.loadDetail(total.appName) } }
    }

    @ViewBuilder private var detail: some View {
        if let d = model.detailCache[total.appName] {
            VStack(alignment: .leading, spacing: 8) {
                // Per-day breakdown
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(d.perDay) { day in
                        HStack(spacing: 6) {
                            Text(day.label).font(.caption2).foregroundStyle(.secondary)
                                .frame(width: 52, alignment: .leading)
                            RoundedRectangle(cornerRadius: 2)
                                .fill(AppColor.color(for: total.appName).opacity(day.seconds > 0 ? 0.9 : 0.15))
                                .frame(width: max(2, CGFloat(day.seconds / d.maxDaySeconds) * 120), height: 8)
                            Text(day.seconds > 0 ? Format.duration(day.seconds) : "—")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                // Window titles
                if !d.titles.isEmpty {
                    Divider()
                    Text("Windows").font(.caption2).foregroundStyle(.tertiary)
                    ForEach(d.titles.prefix(10)) { t in
                        HStack(spacing: 8) {
                            Text(t.label).font(.caption).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text("\(t.count)×").font(.caption2).foregroundStyle(.tertiary)
                            Text(Format.duration(t.seconds)).font(.caption2).foregroundStyle(.secondary)
                                .frame(width: 56, alignment: .trailing)
                        }
                    }
                }
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }
}
