import Foundation

/// The Usage Report's text: whole dollars, shares with one decimal like Weekly History, and the
/// short phrases in its cells.
enum TeamPlanUsageReportFormat {
    static func money(_ value: Double) -> String {
        Formatters.currency(value, fractionDigits: 0)
    }

    /// A full limit's worth, or "—" when there's none.
    static func worth(_ value: Double?) -> String {
        value.map(money) ?? "—"
    }

    /// "18", "19.5": one decimal, whole numbers without it.
    static func number(_ value: Double) -> String {
        TeamPlanWeeklyHistory.number((value * 10).rounded() / 10)
    }

    /// "2.9": weekly limits always with one decimal.
    static func limits(_ value: Double) -> String {
        AppLocale.decimal(value, digits: 1)
    }

    /// "2.9 of 4.4".
    static func limitsUsed(_ used: Double, of available: Double) -> String {
        String(localized: "\(limits(used)) of \(limits(available))", comment: "Weekly limits a billing cycle used of those it had, e.g. 2.9 of 4.4")
    }

    /// A day's share: "18%", "~17%", "off" on a day off with no use, "—" without data.
    static func dayShare(_ day: TeamPlanUsageReport.Day) -> String {
        guard let percent = day.percent else {
            return day.working ? "—" : String(localized: "off")
        }
        if !day.working, percent == 0 { return String(localized: "off") }
        return (day.estimated ? "~" : "") + number(percent) + "%"
    }

    /// "+2 pts", "−3 pts", "off", "today", "—".
    static func paceDelta(_ delta: TeamPlanUsageReport.PaceDelta) -> String {
        switch delta {
        case .off: String(localized: "off")
        case .today: String(localized: "today", comment: "Usage Report: today is not over, so it has no pace difference yet")
        case .noData: "—"
        case let .points(points):
            String(localized: "\(points < 0 ? "−" : "+")\(number(abs(points))) pts", comment: "Percentage points above or below the daily pace, e.g. +2 pts")
        }
    }

    /// "↓ 9% in 8 weeks: the limit buys less usage".
    static func trend(_ trend: TeamPlanUsageReport.Trend) -> String {
        let change = "\(trend.percent < 0 ? "↓" : "↑") \(Int(abs(trend.percent).rounded()))%"
        return trend.percent < 0
            ? String(localized: "\(change) in \(trend.weeks) weeks: the limit buys less usage")
            : String(localized: "\(change) in \(trend.weeks) weeks: the limit buys more usage")
    }

    /// "↑ Max 20× from Sep 1".
    static func change(_ line: TeamPlanUsageReport.ChangeLine) -> String {
        let arrow = switch line.direction {
        case .up: "↑ "
        case .down: "↓ "
        case .same, nil: ""
        }
        return arrow + String(localized: "\(line.name) from \(dayLabel(line.from))", comment: "A plan change inside a billing cycle, e.g. Max 20× from Sep 1")
    }

    /// "Sep 1" / "1 set".
    static func dayLabel(_ day: String) -> String {
        TeamsFormat.dayLabel(day)
    }

    /// "Nov 19 – Nov 26".
    static func range(_ from: String, _ to: String) -> String {
        "\(dayLabel(from)) – \(dayLabel(to))"
    }

    /// A day's first line: "Today" or its weekday.
    static func dayTitle(_ day: String, today: String) -> String {
        day == today ? String(localized: "Today") : LivePaceFormat.weekday(day)
    }

    /// An open week's line: "open · resets Thu 10:00".
    static func openWeek(_ week: TeamPlanUsageReport.Week) -> String {
        let reset = GodUsageISO8601.date(from: week.endsAt).map { LivePaceFormat.weekdayTime($0) } ?? week.to
        return String(localized: "open · resets \(reset)", comment: "Usage Report: the week still running and when its limit resets")
    }

    /// "135% of 200%" after a claimed reset, else "96%"; ~ when estimated.
    static func weekUsed(_ week: TeamPlanUsageReport.Week) -> String {
        let used = (week.estimated ? "~" : "") + number(week.used) + "%"
        guard let capacity = week.capacityPercent, capacity > 100 else { return used }
        return String(localized: "\(used) of \(number(capacity))%", comment: "A week's use against its capacity after a claimed limit reset, e.g. 135% of 200%")
    }

    /// "3 of 14", or "—" without sessions.
    static func sessions(_ week: TeamPlanUsageReport.Week) -> String {
        guard let sessions = week.sessions else { return "—" }
        return String(localized: "\(sessions.limitHits) of \(sessions.sessions)", comment: "5-hour sessions that hit the limit of those in the week, e.g. 3 of 14")
    }

    /// "23.8× of $142".
    static func valuePerDollar(_ cycle: TeamPlanUsageReport.Cycle) -> String {
        guard let multiple = TeamPlanUsageReport.valuePerDollar(cycle) else { return "—" }
        return String(localized: "\(TeamPlansReportView.multiple(multiple)) of \(money(cycle.costUSD))", comment: "Value per dollar of a billing cycle and what it cost, e.g. 23.8× of $142")
    }
}
