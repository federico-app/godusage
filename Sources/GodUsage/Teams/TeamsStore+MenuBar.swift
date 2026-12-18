import Foundation

/// The menu bar's team segment (see `MenuBarTeamSegment` and `StatusItemImageUpdater`).
extension TeamsStore {
    /// The standing the menu bar shows; nil when the setting is off or nothing is loaded yet.
    var menuBarStanding: MenuBarTeamSegment.Standing? {
        showRankInMenuBar ? todayStanding : nil
    }

    /// Your rank, its movement since yesterday, your spend, and your share of the team's spend today
    /// in the selected team, from the latest loaded stats, whatever the menu bar setting (the local API
    /// serves it too); nil when not loaded yet.
    var todayStanding: MenuBarTeamSegment.Standing? {
        guard let teamID = selectedTeamID, let me = user?.id,
              let stats = cachedStats[StatsKey(teamID: teamID, range: .today, sort: .cost)],
              let mine = stats.members.first(where: { $0.userID == me })
        else { return nil }
        return MenuBarTeamSegment.Standing(
            rank: mine.rank,
            rankChange: mine.rankChange,
            spendUSD: mine.costUSD,
            share: Self.shareText(mine.costUSD, of: stats.totals.costUSD),
            syncedAt: mine.lastSyncAt.flatMap(GodUsageISO8601.date(from:)) ?? lastUploadAt
        )
    }

    /// Today's board keeps loading after uploads: the menu bar shows it, or the local API asked for
    /// it within `localAPIStandingInterest` (`GET /v1/team` works with the setting off).
    var wantsTodayStanding: Bool {
        if showRankInMenuBar { return true }
        guard let asked = localAPIStandingAskedAt else { return false }
        return now().timeIntervalSince(asked) < Self.localAPIStandingInterest
    }

    /// Records a `GET /v1/team`. True when today's board wasn't being kept fresh until now, so the
    /// caller loads it (and the plans) right away instead of waiting for the next upload.
    func noteLocalAPIStandingRequest() -> Bool {
        let wasWanted = wantsTodayStanding
        localAPIStandingAskedAt = now()
        return !wasWanted
    }

    /// Reloads the selected team's spend board for today, the one the standing reads.
    func loadTodayStanding() async {
        guard let teamID = selectedTeamID else { return }
        await loadStats(teamID: teamID, range: .today, sort: .cost)
    }

    /// "38%", or "<1%" for a sliver; nil when the team total is zero.
    static func shareText(_ part: Double, of total: Double) -> String? {
        guard total > 0 else { return nil }
        let percent = part / total * 100
        if percent > 0, percent < 1 { return "<1%" }
        return "\(Int(percent.rounded()))%"
    }
}

extension TeamPlansStore {
    /// Live Pace for the menu bar's team segment: the same plans and values This Week's Limit shows
    /// (the selected team's plans plus the plans that cover you in your other teams, `yourPlans`),
    /// restricted to the plans that cover you.
    func menuBarPaces(selectedTeamID: String?, teamIDs: [String], now: Date) -> [LivePace] {
        menuBarPlanPaces(selectedTeamID: selectedTeamID, teamIDs: teamIDs, now: now).map(\.pace)
    }

    /// The same paces with the plan each belongs to (the local API names the plan).
    func menuBarPlanPaces(selectedTeamID: String?, teamIDs: [String], now: Date) -> [(entry: TeamPlanEntry, pace: LivePace)] {
        Self.menuBarPlanPaces(yourPlans(selectedTeamID: selectedTeamID, teamIDs: teamIDs)) { livePace($0, now: now) }
    }

    nonisolated static func menuBarPaces(_ entries: [TeamPlanEntry], livePace: (TeamPlanEntry) -> LivePace?) -> [LivePace] {
        menuBarPlanPaces(entries, livePace: livePace).map(\.pace)
    }

    nonisolated static func menuBarPlanPaces(
        _ entries: [TeamPlanEntry], livePace: (TeamPlanEntry) -> LivePace?
    ) -> [(entry: TeamPlanEntry, pace: LivePace)] {
        entries.filter(\.plan.includesYou).compactMap { entry in livePace(entry).map { (entry, $0) } }
    }
}
