import Charts
import SwiftUI

/// The Usage Report's three views of one plan: summary tiles, a table (newest first), and a footnote.
struct TeamPlanUsageReportTables {
    typealias Report = TeamPlanUsageReport
    typealias Format = TeamPlanUsageReportFormat

    let plan: Report.Plan
    /// The plan's price history, which tells each change's previous price.
    let planChanges: [TeamPlan.Change]
    let today: String
    let color: Color
    /// The share per working day that uses exactly the week.
    let pace: Double

    // MARK: - Day

    @ViewBuilder
    var dayView: some View {
        let summary = Report.daySummary(plan.days, today: today)
        tiles {
            UsageReportTile(
                value: summary.averagePercent.map { Format.number($0) + "%" } ?? "—",
                label: String(localized: "avg share per working day (pace \(Format.number(pace))%)")
            )
            UsageReportTile(value: Format.money(summary.valueUSD), label: String(localized: "API value, last \(plan.days.count) days"))
            UsageReportTile(value: summary.fullLimitWorth.map { "≈ " + Format.money($0) } ?? "—", label: String(localized: "a full weekly limit is worth"))
            UsageReportTile(
                value: summary.fullLimitWorth.map { Formatters.currency($0 / 100) } ?? "—",
                label: String(localized: "per 1% of the weekly limit")
            )
        }
        UsageReportTable(
            headers: ["Day", "Share of Weekly Limit", "API Value", "vs Pace (\(Format.number(pace))%)", "Full Limit Worth"],
            rows: dayRows,
            color: color
        )
        footnote("Share of weekly limit: the growth of the weekly share since the day before, averaged over the plan's accounts (~ estimated: no Mac read the window that day). API value: the covered members' usage that day at API prices. Full limit worth = API value ÷ share × 100; it's left out under 5% and greyed for today, where the ratio is noisy.")
    }

    var dayRows: [UsageReportRow] {
        let scale = max(pace * 1.25, plan.days.compactMap(\.percent).max() ?? 0)
        return plan.days.reversed().map { day in
            let isToday = day.day >= today
            let date = Format.dayLabel(day.day)
            let worth = Report.fullLimitWorth(valueUSD: day.valueUSD, percent: day.percent)
            return UsageReportRow(
                id: day.day,
                title: Format.dayTitle(day.day, today: today),
                subtitles: [isToday ? String(localized: "\(date) · so far", comment: "Usage Report: today's date, not over yet") : date],
                fill: scale > 0 ? (day.percent ?? 0) / scale : 0,
                share: Format.dayShare(day),
                light: day.estimated || isToday,
                value: day.valueUSD > 0 ? Format.money(day.valueUSD) : "—",
                extra: Format.paceDelta(Report.paceDelta(day, today: today, pace: pace)),
                worth: Format.worth(worth),
                worthMuted: isToday || worth == nil,
                muted: !day.working
            )
        }
    }

    // MARK: - Week

    @ViewBuilder
    var weekView: some View {
        let summary = Report.weekSummary(plan.weeks)
        tiles {
            UsageReportTile(
                value: summary.averageUsed.map { Format.number($0) + "%" } ?? "—",
                label: String(localized: "avg weekly limit used (closed weeks)")
            )
            UsageReportTile(value: summary.averageValueUSD.map(Format.money) ?? "—", label: String(localized: "avg API value per week"))
            UsageReportTile(value: Format.worth(summary.lastWorth), label: String(localized: "a full limit is worth, last week"))
            UsageReportTile(
                value: Format.worth(summary.oldestWorth),
                label: summary.oldestFrom.map { String(localized: "week of \(Format.dayLabel($0))") } ?? String(localized: "no older week yet"),
                emphasis: AnyShapeStyle(.secondary)
            )
        }
        if plan.weeks.contains(where: { Report.fullLimitWorth($0) != nil }) {
            worthChart(trend: summary.trend)
        }
        UsageReportTable(
            headers: ["Weekly Window", "Weekly Limit Used", "API Value", "Sessions at Limit", "Full Limit Worth"],
            rows: weekRows,
            color: color
        )
        footnote("Windows run reset to reset, like Weekly History; API value counts their calendar days. After a claimed reset a week counts its use against its capacity (135% of 200%), and its full limit worth divides by the 135% used. A falling full limit worth means the same share of the limit buys less usage: a tighter limit or pricier models.")
    }

    var weekRows: [UsageReportRow] {
        plan.weeks.reversed().map { week in
            var subtitles: [String] = []
            if week.open { subtitles.append(Format.openWeek(week)) }
            if let resets = week.resets, resets > 0 {
                subtitles.append(resets == 1
                    ? String(localized: "\(ResetCapacityFormat.mark) 1 reset claimed")
                    : String(localized: "\(ResetCapacityFormat.mark) \(resets) resets claimed"))
            }
            let reached = week.percent >= 100
            if reached { subtitles.append(String(localized: "limit reached")) }
            if week.accounts > 1 { subtitles.append(String(localized: "\(week.accounts) accounts")) }
            let worth = Report.fullLimitWorth(week)
            return UsageReportRow(
                id: week.endsAt,
                title: Format.range(week.from, week.to),
                subtitles: subtitles,
                fill: week.used / max(week.capacityPercent ?? 100, 100),
                share: Format.weekUsed(week),
                light: week.open || week.estimated,
                reached: reached,
                value: Format.money(week.valueUSD),
                extra: Format.sessions(week),
                worth: Format.worth(worth),
                worthMuted: week.open || worth == nil
            )
        }
    }

    /// What a full weekly limit is worth in each week, oldest first; the open week lighter.
    private func worthChart(trend: Report.Trend?) -> some View {
        let bars = plan.weeks.compactMap { week in Report.fullLimitWorth(week).map { (week: week, worth: $0) } }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("What A Full Weekly Limit Is Worth").font(.caption.weight(.semibold))
                Spacer()
                if let trend {
                    Text(Format.trend(trend))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(trend.percent < 0 ? Theme.notice : Theme.positive)
                }
            }
            Chart(bars, id: \.week.endsAt) { bar in
                BarMark(
                    x: .value("Week", Format.dayLabel(bar.week.from)),
                    y: .value("Full Limit Worth", bar.worth),
                    width: .ratio(0.6)
                )
                .foregroundStyle(color.opacity(bar.week.open ? 0.4 : 1))
                .cornerRadius(3)
                .annotation(position: .top, spacing: 2) {
                    Text(Format.money(bar.worth)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .chartYAxis(.hidden)
            .chartXAxis {
                AxisMarks { _ in AxisValueLabel().font(.caption2) }
            }
            .frame(height: 96)
        }
        .padding(10)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Billing cycle

    @ViewBuilder
    var cycleView: some View {
        if let current = plan.cycles.last(where: \.current) {
            tiles {
                UsageReportTile(
                    value: Format.limitsUsed(current.limitsUsed, of: current.limitsAvailable),
                    label: current.projectedLimitsUsed.map {
                        String(localized: "weekly limits used this cycle (pace \(Format.limits($0)))")
                    } ?? String(localized: "weekly limits used this cycle")
                )
                UsageReportTile(
                    value: Format.money(current.projectedValueUSD ?? current.valueUSD),
                    label: String(localized: "API value on pace this cycle")
                )
                let perLimit = Report.costPerLimit(current)
                UsageReportTile(
                    value: perLimit.map(Format.money) ?? "—",
                    label: String(localized: "you pay per weekly limit (\(Format.money(current.costUSD)) ÷ \(Format.limits(current.limitsAvailable)))")
                )
                let worth = Report.fullLimitWorth(current)
                UsageReportTile(
                    value: Format.worth(worth),
                    label: String(localized: "a full weekly limit is worth at API prices"),
                    emphasis: worth.map { $0 >= (perLimit ?? 0) ? Theme.positive : Theme.notice } ?? AnyShapeStyle(.primary)
                )
            }
        }
        UsageReportTable(
            headers: ["Billing Cycle", "Weekly Limits Used", "API Value", "Value per Dollar", "Full Limit Worth"],
            rows: cycleRows,
            color: color
        )
        footnote("A billing cycle runs from one renewal to the day before the next. Weekly limits used adds up each day's share of the weekly limit in the cycle so far; available is the cycle's days ÷ 7. Value per dollar uses what the cycle costs, each price for the days it applies, and the current cycle's projection.")
    }

    var cycleRows: [UsageReportRow] {
        let changes = Report.changeLines(plan.cycles, planChanges: planChanges)
        return zip(plan.cycles, changes).reversed().map { cycle, lines in
            var subtitles: [String] = []
            if cycle.current {
                subtitles.append(String(localized: "current · day \(cycle.daysElapsed) of \(cycle.daysTotal)"))
            }
            subtitles += lines.map(Format.change)
            var used = Format.limitsUsed(cycle.limitsUsed, of: cycle.limitsAvailable)
            if cycle.current, let projected = cycle.projectedLimitsUsed {
                used += " " + String(localized: "(pace \(Format.limits(projected)))")
            }
            let worth = Report.fullLimitWorth(cycle)
            return UsageReportRow(
                id: cycle.from,
                title: Format.range(cycle.from, cycle.to),
                subtitles: subtitles,
                fill: cycle.limitsAvailable > 0 ? cycle.limitsUsed / cycle.limitsAvailable : 0,
                share: used,
                light: cycle.current,
                value: cycle.current
                    ? "\(Format.money(cycle.valueUSD)) → \(Format.money(cycle.projectedValueUSD ?? cycle.valueUSD))"
                    : Format.money(cycle.valueUSD),
                extra: Format.valuePerDollar(cycle),
                worth: Format.worth(worth),
                worthMuted: cycle.current || worth == nil
            )
        }
    }

    // MARK: - Pieces

    private func tiles(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 8) { content() }
    }

    private func footnote(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
