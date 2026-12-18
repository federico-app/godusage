import XCTest
@testable import GodUsage

/// `GET /v1/team` (docs/local-http-api.md): the menu bar's team segment as data, with the strip's own
/// texts. Same working day as `MenuBarTeamSegmentTests`: Thursday 2026-11-05, 07:00–11:00 and
/// 12:00–16:00 UTC, a 20% budget.
final class LocalTeamAPITests: XCTestCase {
    private func at(_ time: String) -> Date { GodUsageISO8601.date(from: "2026-11-05T\(time):00Z")! }

    private func live(used: Double, rate: Double?, at time: String) -> LivePace {
        let pace = TeamPlanPace(
            budgetPercent: 20, usedPercent: used, leftPercent: 60, ratePerHour: rate,
            hours: [.init(from: "2026-11-05T07:00:00Z", to: "2026-11-05T11:00:00Z"), .init(from: "2026-11-05T12:00:00Z", to: "2026-11-05T16:00:00Z")],
            futureDays: [.init(day: "2026-11-06", hours: 8), .init(day: "2026-11-09", hours: 8)],
            today: [], sharedWith: [], resetsAt: "2026-11-10T03:00:00Z"
        )
        return LivePace(pace: pace, now: at(time))
    }

    private func state(standing: MenuBarTeamSegment.Standing?, paces: [LocalTeamAPI.PlanPace], now: Date) -> LocalUsageAPI.State {
        LocalUsageAPI.State(
            enabledOrderedIDs: [], knownIDs: [], snapshots: [:], generatedAt: now,
            team: LocalTeamAPI.Status(teamID: "t1", teamName: "Crew", standing: standing, paces: paces)
        )
    }

    private func json(_ response: LocalUsageAPI.Response) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(response.body)) as? [String: Any])
    }

    @MainActor
    func testStandingAndPaceMatchTheMenuBar() throws {
        let standing = MenuBarTeamSegment.Standing(rank: 1, rankChange: 1, spendUSD: 213.4, share: "38%", syncedAt: at("11:20"))
        let behind = LocalTeamAPI.PlanPace(teamID: "t1", plan: "Codex Pro", live: live(used: 7, rate: 1, at: "12:30"))
        let ahead = LocalTeamAPI.PlanPace(teamID: "dev", plan: "Claude Max 100", live: live(used: 12, rate: 4, at: "11:30"))
        let response = LocalUsageAPI.respond(method: "GET", path: "/v1/team", state: state(standing: standing, paces: [behind, ahead], now: at("11:30")))

        XCTAssertEqual(response.status, 200)
        let body = try json(response)
        XCTAssertEqual(body["schema"] as? String, "godusage.team.v1")
        XCTAssertEqual(body["generatedAt"] as? String, "2026-11-05T11:30:00.000Z")
        XCTAssertEqual(body["team"] as? [String: String], ["id": "t1", "name": "Crew"])

        let wireStanding = try XCTUnwrap(body["standing"] as? [String: Any])
        XCTAssertEqual(wireStanding["rank"] as? Int, 1)
        XCTAssertEqual(wireStanding["rankChange"] as? Int, 1)
        XCTAssertEqual(wireStanding["spendUSD"] as? Double, 213.4)
        XCTAssertEqual(wireStanding["syncedAt"] as? String, "2026-11-05T11:20:00.000Z")
        XCTAssertEqual(wireStanding["stale"] as? Bool, false)

        // The plan ahead of pace beats the one behind, exactly like the strip.
        let pace = try XCTUnwrap(body["pace"] as? [String: Any])
        XCTAssertEqual(pace["plan"] as? String, "Claude Max 100")
        XCTAssertEqual(pace["teamId"] as? String, "dev")
        XCTAssertEqual(pace["state"] as? String, "ahead")
        XCTAssertEqual(pace["aheadSeconds"] as? Int, 48 * 60)
        XCTAssertEqual(pace["usedPercent"] as? Double, 12)
        XCTAssertEqual(pace["budgetPercent"] as? Double, 20)
        XCTAssertEqual(pace["tone"] as? String, "hot")
        XCTAssertEqual(pace["text"] as? String, "+48m")

        let menuBar = try XCTUnwrap(body["menuBar"] as? [String: Any])
        XCTAssertEqual(menuBar["top"] as? String, "#1▲1 · $213")
        XCTAssertEqual(menuBar["bottom"] as? String, "+48m")
        // Same text as the strip's own group.
        let group = MenuBarContentBuilder.teamGroupForTests(standing: standing, paces: [behind.live, ahead.live], now: at("11:30"))
        XCTAssertEqual([menuBar["top"] as? String, menuBar["bottom"] as? String], group)
    }

    func testStaleStandingSaysHowOldItIsButKeepsThePace() throws {
        let standing = MenuBarTeamSegment.Standing(rank: 3, rankChange: nil, spendUSD: 37.21, share: nil, syncedAt: at("12:00"))
        let ahead = LocalTeamAPI.PlanPace(teamID: "t1", plan: "Claude Max 100", live: live(used: 12, rate: 4, at: "11:30"))
        let body = try json(LocalUsageAPI.respond(method: "GET", path: "/v1/team", state: state(standing: standing, paces: [ahead], now: at("14:00"))))

        let wireStanding = try XCTUnwrap(body["standing"] as? [String: Any])
        XCTAssertEqual(wireStanding["stale"] as? Bool, true)
        XCTAssertTrue(wireStanding["rankChange"] is NSNull, "no board from yesterday: explicit null")
        XCTAssertEqual(body["menuBar"] as? [String: String], ["top": "#3 · $37", "bottom": "Upd 2h"])
        XCTAssertEqual((body["pace"] as? [String: Any])?["text"] as? String, "+48m")
    }

    func testNoBoardYetAndNoPaceAreNulls() throws {
        let dayOff = LocalTeamAPI.PlanPace(teamID: "t1", plan: "Claude Max 100", live: live(used: 0, rate: nil, at: "06:00"))
        let body = try json(LocalUsageAPI.respond(method: "GET", path: "/v1/team?x=1", state: state(standing: nil, paces: [dayOff], now: at("06:00"))))
        XCTAssertEqual(body["team"] as? [String: String], ["id": "t1", "name": "Crew"])
        XCTAssertTrue(body["standing"] is NSNull)
        XCTAssertTrue(body["pace"] is NSNull, "outside the working day there's no pace")
        XCTAssertTrue(body["menuBar"] is NSNull)
    }

    func testNoTeamIs404AndOtherMethodsAre405() {
        let none = LocalUsageAPI.State(enabledOrderedIDs: [], knownIDs: [], snapshots: [:])
        let response = LocalUsageAPI.respond(method: "GET", path: "/v1/team", state: none)
        XCTAssertEqual(response.status, 404)
        XCTAssertEqual(response.body.flatMap { String(data: $0, encoding: .utf8) }, #"{"error":"team_not_found"}"#)
        XCTAssertEqual(LocalUsageAPI.respond(method: "POST", path: "/v1/team", state: none).status, 405)
        XCTAssertEqual(LocalUsageAPI.respond(method: "GET", path: "/v1/team/t1", state: none).status, 404)
    }

    func testTeamRouteDetection() {
        XCTAssertTrue(LocalUsageAPI.isTeamRoute("/v1/team"))
        XCTAssertTrue(LocalUsageAPI.isTeamRoute("/v1/team/?a=b"))
        XCTAssertFalse(LocalUsageAPI.isTeamRoute("/v1/limits"))
        XCTAssertFalse(LocalUsageAPI.isTeamRoute("/v1/team/t1"))
    }
}

private extension MenuBarContentBuilder {
    @MainActor
    static func teamGroupForTests(standing: MenuBarTeamSegment.Standing, paces: [LivePace], now: Date) -> [String?] {
        teamGroup(standing: standing, paces: paces, now: now).metrics.map(\.displayText)
    }
}
