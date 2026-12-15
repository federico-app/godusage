import Foundation

/// Pure rules behind the team notifications, kept apart from `TeamsStore` so they are unit-tested.
enum TeamEvents {
    /// The window overtakes are judged on: the last 7 days by spend, steady enough not to flap.
    static let overtakeRange = StatsRange.week
    static let overtakeSort = StatsSort.cost

    /// Members ranked above `me` (strictly), by id.
    static func membersAbove(_ me: String, in stats: TeamStats) -> Set<String> {
        guard let mine = stats.members.first(where: { $0.userID == me }) else { return [] }
        return Set(stats.members.filter { $0.rank < mine.rank && $0.totals.value(for: overtakeSort) > 0 }.map(\.userID))
    }

    /// Who passed `me` since the last check. The first check (no previous snapshot) only records the
    /// baseline, so turning the alert on never fires for standings that were already there.
    static func newOvertakers(previousAbove: Set<String>?, stats: TeamStats, me: String) -> [TeamStats.Member] {
        guard let previousAbove else { return [] }
        let above = membersAbove(me, in: stats)
        return stats.members.filter { above.contains($0.userID) && !previousAbove.contains($0.userID) }
    }

    static func overtakeMessage(_ overtakers: [TeamStats.Member], team: String) -> (title: String, body: String) {
        let names = overtakers.map(\.displayName)
        let who = names.count == 1 ? names[0] : String(localized: "\(names.dropLast().joined(separator: ", ")) and \(names.last!)")
        return (
            String(localized: "\(who) Passed You", comment: "Overtake alert title; the value is one or more names"),
            String(localized: "\(who) moved ahead of you in \(team) by spend over the last 7 days.", comment: "Overtake alert: one or more names, then the team")
        )
    }

    // MARK: - Weekly recap

    /// The ISO calendar the weekly recap uses (weeks start on Monday).
    static var isoCalendar: Calendar {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = AppTimeZone.zone
        return calendar
    }

    /// When a recap is due: from Monday 9:00 of a week that hasn't had one yet. Returns that week's
    /// key ("2026-W41") and the last day of the week being summarized (the Sunday before).
    static func weeklyRecapDue(now: Date, lastSentWeek: String?, calendar: Calendar = isoCalendar) -> (week: String, endDay: String)? {
        guard let monday = calendar.dateInterval(of: .weekOfYear, for: now)?.start,
              let releaseTime = calendar.date(byAdding: .hour, value: 9, to: monday),
              now >= releaseTime,
              let sunday = calendar.date(byAdding: .day, value: -1, to: monday)
        else { return nil }
        let components = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: now)
        let week = String(format: "%04d-W%02d", components.yearForWeekOfYear ?? 0, components.weekOfYear ?? 0)
        guard week != lastSentWeek else { return nil }
        return (week, DailyUsageAccumulator.dayKey(from: sunday, calendar: calendar))
    }

    static func weeklyRecapMessage(stats: TeamStats, team: String, me: String) -> (title: String, body: String)? {
        guard let mine = stats.members.first(where: { $0.userID == me }) else { return nil }
        var parts: [String] = []
        if mine.totals.value(for: .cost) > 0 || mine.tokens > 0 {
            let value = TeamsFormat.value(mine.totals, sort: .cost)
            let rank = mine.rank
            let count = stats.members.count
            let standing: String
            if let change = mine.rankChange, change > 0 {
                standing = String(localized: "You were #\(rank) of \(count) with \(value), up \(change).")
            } else if let change = mine.rankChange, change < 0 {
                standing = String(localized: "You were #\(rank) of \(count) with \(value), down \(-change).")
            } else {
                standing = String(localized: "You were #\(rank) of \(count) with \(value).")
            }
            parts.append(standing)
        } else {
            parts.append(String(localized: "You had no usage."))
        }
        if let leader = stats.members.first, leader.userID != me, leader.totals.costUSD > 0 {
            parts.append(String(localized: "\(leader.displayName) led with \(TeamsFormat.value(leader.totals, sort: .cost))."))
        }
        let myTopModel = stats.models
            .compactMap { model in model.members.first { $0.userID == me }.map { (model.model, $0.costUSD) } }
            .max { $0.1 < $1.1 }
        if let myTopModel, myTopModel.1 > 0 {
            parts.append(String(localized: "Your top model: \(myTopModel.0)."))
        }
        return (String(localized: "Last Week in \(team)"), parts.joined(separator: " "))
    }

    // MARK: - Reactions

    /// One reaction a teammate gave you today.
    struct ReceivedReaction: Hashable {
        var reaction: TeamReaction
        var fromUserID: String

        /// Identifies it for the "already notified" list: team, UTC day, reaction, and giver.
        func key(team: String, day: String) -> String {
            "\(team)|\(day)|\(reaction.rawValue)|\(fromUserID)"
        }
    }

    /// Who reacted to `me` today, by reaction then giver. Empty when the server doesn't say who.
    static func receivedReactions(_ reactions: TeamReactions, me: String) -> [ReceivedReaction] {
        guard let from = reactions.byMember[me]?.from else { return [] }
        return TeamReaction.allCases.flatMap { reaction in
            (from[reaction.rawValue] ?? []).filter { $0 != me }.sorted()
                .map { ReceivedReaction(reaction: reaction, fromUserID: $0) }
        }
    }

    /// One alert for every new reaction in a team, grouped by giver: "Ada gave you 🔥 👏."
    static func reactionMessage(_ received: [ReceivedReaction], names: [String: String]) -> (title: String, body: String)? {
        guard !received.isEmpty else { return nil }
        var givers: [String] = []
        var emojis: [String: [String]] = [:]
        for item in received {
            if emojis[item.fromUserID] == nil { givers.append(item.fromUserID) }
            emojis[item.fromUserID, default: []].append(item.reaction.emoji)
        }
        let name = { (id: String) in names[id] ?? String(localized: "Someone") }
        let body = givers.map { String(localized: "\(name($0)) gave you \(emojis[$0, default: []].joined(separator: " ")).") }
        let title = givers.count == 1 ? String(localized: "\(name(givers[0])) Reacted to You") : String(localized: "\(givers.count) Teammates Reacted to You")
        return (title, body.joined(separator: " "))
    }
}
