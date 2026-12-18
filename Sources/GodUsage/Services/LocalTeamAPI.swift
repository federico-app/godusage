import Foundation

/// `GET /v1/team`: the menu bar's team segment as data ("#1 · $213" over "+23m"), for the selected
/// team, whatever the menu bar setting. The texts come from `MenuBarTeamSegment`, the same functions
/// the strip draws, so they never drift. Documented in docs/local-http-api.md.
enum LocalTeamAPI {
    static let schema = "godusage.team.v1"

    /// One of your plans with its Live Pace now.
    struct PlanPace: Sendable {
        var teamID: String
        var plan: String
        var live: LivePace
    }

    /// Everything the route needs, captured on the MainActor from `TeamsStore` and `TeamPlansStore`.
    struct Status: Sendable {
        var teamID: String
        var teamName: String
        /// Nil until today's board for the selected team is loaded (or you're not on it).
        var standing: MenuBarTeamSegment.Standing?
        /// Your plans' paces in the menu bar's order (`TeamPlansStore.menuBarPlanPaces`).
        var paces: [PlanPace]
    }

    /// Nil when signed out or in no team: the route answers 404.
    @MainActor
    static func status(teams: TeamsStore, plans: TeamPlansStore, now: Date) -> Status? {
        guard teams.isSignedIn, let teamID = teams.selectedTeamID,
              let team = teams.teams.first(where: { $0.id == teamID })
        else { return nil }
        let paces = plans.menuBarPlanPaces(selectedTeamID: teamID, teamIDs: teams.teams.map(\.id), now: now)
        return Status(
            teamID: teamID,
            teamName: team.name,
            standing: teams.todayStanding,
            paces: paces.map { PlanPace(teamID: $0.entry.teamID, plan: $0.entry.plan.name, live: $0.pace) }
        )
    }

    static func encode(_ status: Status, now: Date) -> Data {
        let lives = status.paces.map(\.live)
        let urgent = MenuBarTeamSegment.mostUrgentIndex(lives).map { status.paces[$0] }
        let standing = status.standing.map { standing in
            WireStanding(
                rank: standing.rank,
                rankChange: standing.rankChange,
                spendUSD: standing.spendUSD,
                syncedAt: standing.syncedAt.map(GodUsageISO8601.string(from:)),
                stale: standing.syncedAt.map { now.timeIntervalSince($0) > MenuBarTeamSegment.staleAfter } ?? false
            )
        }
        let menuBar = status.standing.map { standing in
            WireMenuBar(
                top: MenuBarTeamSegment.topLine(standing).map(\.text).joined(),
                bottom: MenuBarTeamSegment.bottomLine(standing: standing, paces: lives, now: now)?.map(\.text).joined()
            )
        }
        let envelope = WireEnvelope(
            schema: schema,
            generatedAt: GodUsageISO8601.string(from: now),
            team: WireTeam(id: status.teamID, name: status.teamName),
            standing: standing,
            pace: urgent.map(WirePace.init),
            menuBar: menuBar
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(envelope)) ?? Data(#"{"error":"encoding_failed"}"#.utf8)
    }

    // MARK: - Wire types. Optional fields are explicit nulls, so every key is always there.

    private struct WireEnvelope: Encodable {
        let schema: String
        let generatedAt: String
        let team: WireTeam
        let standing: WireStanding?
        let pace: WirePace?
        let menuBar: WireMenuBar?

        enum CodingKeys: String, CodingKey { case schema, generatedAt, team, standing, pace, menuBar }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(schema, forKey: .schema)
            try container.encode(generatedAt, forKey: .generatedAt)
            try container.encode(team, forKey: .team)
            try container.encode(standing, forKey: .standing)
            try container.encode(pace, forKey: .pace)
            try container.encode(menuBar, forKey: .menuBar)
        }
    }

    private struct WireTeam: Encodable {
        let id: String
        let name: String
    }

    private struct WireStanding: Encodable {
        let rank: Int
        let rankChange: Int?
        let spendUSD: Double
        let syncedAt: String?
        let stale: Bool

        enum CodingKeys: String, CodingKey { case rank, rankChange, spendUSD, syncedAt, stale }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(rank, forKey: .rank)
            try container.encode(rankChange, forKey: .rankChange)
            try container.encode(spendUSD, forKey: .spendUSD)
            try container.encode(syncedAt, forKey: .syncedAt)
            try container.encode(stale, forKey: .stale)
        }
    }

    private struct WirePace: Encodable {
        let teamId: String
        let plan: String
        let state: String
        let aheadSeconds: Int?
        let usedPercent: Double
        let budgetPercent: Double
        let tone: String
        let text: String

        init(_ pace: PlanPace) {
            teamId = pace.teamID
            plan = pace.plan
            state = pace.live.state.rawValue
            aheadSeconds = pace.live.ahead.map { Int($0.rounded()) }
            usedPercent = pace.live.used
            budgetPercent = pace.live.budget
            tone = switch pace.live.tone {
            case .hot: "hot"
            case .cool: "cool"
            case .neutral: "neutral"
            }
            text = MenuBarTeamSegment.pace(pace.live).text
        }

        enum CodingKeys: String, CodingKey { case teamId, plan, state, aheadSeconds, usedPercent, budgetPercent, tone, text }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(teamId, forKey: .teamId)
            try container.encode(plan, forKey: .plan)
            try container.encode(state, forKey: .state)
            try container.encode(aheadSeconds, forKey: .aheadSeconds)
            try container.encode(usedPercent, forKey: .usedPercent)
            try container.encode(budgetPercent, forKey: .budgetPercent)
            try container.encode(tone, forKey: .tone)
            try container.encode(text, forKey: .text)
        }
    }

    private struct WireMenuBar: Encodable {
        let top: String
        let bottom: String?

        enum CodingKeys: String, CodingKey { case top, bottom }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(top, forKey: .top)
            try container.encode(bottom, forKey: .bottom)
        }
    }
}
