import Foundation

/// The Usage Report's figures, worked out from the server's days, weeks and cycles.
extension TeamPlanUsageReport {
    /// The smallest share of the weekly limit (in percent) a full limit's worth is worked out from.
    /// Providers report whole percents, so under 5% the rounding alone moves value ÷ share by more
    /// than ±10% (4.5% and 5.5% both read as 5): a light day would swing the figure wildly.
    static let minimumWorthPercent = 5.0

    /// What a full weekly limit is worth at API prices, from `valueUSD` spent on `percent` of it.
    /// Nil under `minimumWorthPercent` or without a share.
    static func fullLimitWorth(valueUSD: Double, percent: Double?) -> Double? {
        guard let percent, percent >= minimumWorthPercent else { return nil }
        return valueUSD / percent * 100
    }

    /// A cycle's: its value ÷ the weekly limits it used. Nil under `minimumWorthPercent` of one limit.
    static func fullLimitWorth(_ cycle: Cycle) -> Double? {
        guard cycle.limitsUsed >= minimumWorthPercent / 100 else { return nil }
        return cycle.valueUSD / cycle.limitsUsed
    }

    static func fullLimitWorth(_ week: Week) -> Double? {
        fullLimitWorth(valueUSD: week.valueUSD, percent: week.used)
    }

    /// The share per working day that uses exactly the week: 100 ÷ working days per week.
    static func pacePercent(workingDays: [Int]?) -> Double {
        let count = (workingDays ?? TeamPlansReport.defaultWorkingDays).count
        return count > 0 ? 100 / Double(count) : 100
    }

    // MARK: - Day

    enum PaceDelta: Equatable {
        case off
        case today
        case noData
        /// Percentage points above (positive) or below the pace.
        case points(Double)
    }

    static func paceDelta(_ day: Day, today: String, pace: Double) -> PaceDelta {
        if !day.working { return .off }
        if day.day >= today { return .today }
        guard let percent = day.percent else { return .noData }
        return .points(((percent - pace) * 10).rounded() / 10)
    }

    struct DaySummary: Equatable {
        /// The mean share per finished working day with data.
        var averagePercent: Double?
        /// Every day shown, today included.
        var valueUSD: Double
        /// Σ value ÷ Σ share × 100 over the finished days at or above `minimumWorthPercent`.
        var fullLimitWorth: Double?
    }

    static func daySummary(_ days: [Day], today: String) -> DaySummary {
        let finished = days.filter { $0.day < today }
        let worked = finished.filter(\.working).compactMap(\.percent)
        let counted = finished.filter { ($0.percent ?? 0) >= minimumWorthPercent }
        let percent = counted.reduce(0) { $0 + ($1.percent ?? 0) }
        return DaySummary(
            averagePercent: worked.isEmpty ? nil : worked.reduce(0, +) / Double(worked.count),
            valueUSD: days.reduce(0) { $0 + $1.valueUSD },
            fullLimitWorth: percent > 0 ? counted.reduce(0) { $0 + $1.valueUSD } / percent * 100 : nil
        )
    }

    // MARK: - Week

    struct WeekSummary: Equatable {
        /// Over the closed weeks.
        var averageUsed: Double?
        var averageValueUSD: Double?
        /// The last closed week's full limit worth.
        var lastWorth: Double?
        /// The oldest closed week with a worth, for comparison.
        var oldestWorth: Double?
        var oldestFrom: String?
        /// From the oldest to the last closed week with a worth.
        var trend: Trend?
    }

    struct Trend: Equatable {
        /// The change in percent, negative when a full limit is worth less.
        var percent: Double
        var weeks: Int
    }

    static func weekSummary(_ weeks: [Week]) -> WeekSummary {
        let closed = weeks.filter { !$0.open }
        let worths = closed.compactMap { week in fullLimitWorth(week).map { (week, $0) } }
        var summary = WeekSummary(
            averageUsed: closed.isEmpty ? nil : closed.reduce(0) { $0 + $1.used } / Double(closed.count),
            averageValueUSD: closed.isEmpty ? nil : closed.reduce(0) { $0 + $1.valueUSD } / Double(closed.count),
            lastWorth: closed.last.flatMap(fullLimitWorth)
        )
        if let oldest = worths.first, let last = worths.last, oldest.0 != last.0, oldest.1 > 0 {
            summary.oldestWorth = oldest.1
            summary.oldestFrom = oldest.0.from
            let span = (closed.firstIndex(of: last.0) ?? 0) - (closed.firstIndex(of: oldest.0) ?? 0)
            summary.trend = Trend(percent: (last.1 - oldest.1) / oldest.1 * 100, weeks: span)
        }
        return summary
    }

    // MARK: - Billing cycle

    enum Direction: Equatable {
        case up, down, same
    }

    struct ChangeLine: Equatable {
        var name: String
        var from: String
        /// By price against the stretch before; nil when the previous price is unknown.
        var direction: Direction?
    }

    /// The plan changes inside each cycle, in cycle order. Each is compared by price with the stretch
    /// before it: the plan's own price history (`planChanges`) when it has that day, else the stretch
    /// before it in these cycles. An entry with the terms already in effect (like a cycle's starting
    /// terms) is no change and gets no line.
    static func changeLines(_ cycles: [Cycle], planChanges: [TeamPlan.Change] = []) -> [[ChangeLine]] {
        var previous: Change?
        return cycles.map { cycle in
            var lines: [ChangeLine] = []
            for change in cycle.changes.sorted(by: { $0.from < $1.from }) {
                defer { previous = change }
                if let previous, previous.name == change.name, previous.monthlyCostUSD == change.monthlyCostUSD { continue }
                if previous == nil, change.from <= cycle.from { continue }
                let before = planChanges.first { $0.effectiveFrom == change.from }?.previousMonthlyCostUSD ?? previous?.monthlyCostUSD
                let direction: Direction? = before.map {
                    change.monthlyCostUSD > $0 ? .up : change.monthlyCostUSD < $0 ? .down : .same
                }
                lines.append(ChangeLine(name: change.name, from: change.from, direction: direction))
            }
            return lines
        }
    }

    /// What one weekly limit costs in the cycle. Nil without one available.
    static func costPerLimit(_ cycle: Cycle) -> Double? {
        cycle.limitsAvailable > 0 ? cycle.costUSD / cycle.limitsAvailable : nil
    }

    /// Value per dollar; the current cycle uses its projected value.
    static func valuePerDollar(_ cycle: Cycle) -> Double? {
        guard cycle.costUSD > 0 else { return nil }
        return (cycle.current ? cycle.projectedValueUSD ?? cycle.valueUSD : cycle.valueUSD) / cycle.costUSD
    }
}
