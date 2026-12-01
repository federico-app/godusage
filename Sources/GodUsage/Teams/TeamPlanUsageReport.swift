import Foundation

/// Each Claude or Codex plan's share of the weekly limit used against its covered members' usage at
/// API prices, per day, per weekly window and per billing cycle: what a full weekly limit is worth.
/// Computed by the server; the Plans tab's Usage Report shows it.
struct TeamPlanUsageReport: Decodable, Hashable, Sendable {
    struct Plan: Decodable, Hashable, Sendable {
        /// Plan ids change on every save, so a plan is also matched by provider and name.
        var id: String
        var provider: String
        var name: String
        /// Oldest first, today last.
        var days: [Day]
        /// Oldest first, the open week last.
        var weeks: [Week]
        /// Oldest first, the current cycle last.
        var cycles: [Cycle]
    }

    struct Day: Decodable, Hashable, Sendable {
        var day: String
        /// The mean share of the weekly limit the accounts used that day. Nil without data.
        var percent: Double?
        /// Part of the share was spread over days no Mac read the window.
        var estimated: Bool
        var working: Bool
        var accounts: Int
        /// The covered members' usage that day at API prices.
        var valueUSD: Double
    }

    /// A weekly window, reset to reset, like Weekly History's, with its value at API prices.
    struct Week: Decodable, Hashable, Sendable {
        var from: String
        var to: String
        var startsAt: String
        var endsAt: String
        var open: Bool
        /// The share of the window's capacity used (see `TeamPlanHistory.Week`).
        var percent: Double
        /// With a claimed reset: the share of the weekly limit used in all, and the capacity.
        var usedPercent: Double?
        var capacityPercent: Double?
        var resets: Int?
        var estimated: Bool
        var accounts: Int
        var sessions: TeamPlanHistory.Sessions?
        /// The covered members' usage over the window's calendar days at API prices.
        var valueUSD: Double

        /// The share of the weekly limit used in all: past 100 after a claimed reset.
        var used: Double { usedPercent ?? percent }
    }

    /// A billing cycle, renewal to the day before the next.
    struct Cycle: Decodable, Hashable, Sendable {
        var from: String
        var to: String
        var current: Bool
        var daysElapsed: Int
        var daysTotal: Int
        /// The weekly limits the cycle used so far: the sum of its daily shares of the weekly limit ÷ 100.
        var limitsUsed: Double
        /// The cycle's days ÷ 7.
        var limitsAvailable: Double
        /// The current cycle at its pace. Nil for closed cycles.
        var projectedLimitsUsed: Double?
        var valueUSD: Double
        var projectedValueUSD: Double?
        /// What the cycle costs, each price for the days it applies.
        var costUSD: Double
        var changes: [Change]
    }

    /// The plan's terms from `from` on.
    struct Change: Decodable, Hashable, Sendable {
        var name: String
        var monthlyCostUSD: Double
        var from: String
    }

    var plans: [Plan]
    /// The team's working days (ISO weekdays, 1 = Monday). Nil from older servers.
    var workingDays: [Int]?

    /// The report of a plan in the Plans tab.
    func plan(for plan: TeamPlanReport) -> Plan? {
        plans.first { $0.id == plan.id } ?? plans.first { $0.provider == plan.provider && $0.name == plan.name }
    }

    /// The report's three views.
    enum Period: String, CaseIterable, Hashable, Sendable {
        case day, week, cycle
    }

    static let defaultDays = 14
    static let defaultWeeks = 8
    static let defaultCycles = 4
    /// The providers with a weekly limit, the only ones the report covers.
    static let providers: Set<String> = ["claude", "codex"]
}
