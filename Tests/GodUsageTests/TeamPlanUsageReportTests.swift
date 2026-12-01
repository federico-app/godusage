import XCTest
@testable import GodUsage

@MainActor
final class TeamPlanUsageReportTests: XCTestCase {
    typealias Report = TeamPlanUsageReport

    private let json = """
    {"plans":[{"id":"p-new","provider":"claude","name":"Claude Max",
      "days":[{"day":"2026-11-30","percent":12,"estimated":false,"working":true,"accounts":1,"valueUSD":176},
              {"day":"2026-12-01","percent":null,"estimated":false,"working":true,"accounts":0,"valueUSD":0}],
      "weeks":[{"from":"2026-11-19","to":"2026-11-26","startsAt":"2026-11-19T10:00:00.000Z","endsAt":"2026-11-26T10:00:00.000Z",
        "open":false,"percent":67.5,"usedPercent":135,"capacityPercent":200,"resets":1,"estimated":false,"accounts":1,
        "sessions":{"sessions":14,"limitHits":3,"averagePeakPercent":60},"valueUSD":1960}],
      "cycles":[{"from":"2026-11-14","to":"2026-12-13","current":true,"daysElapsed":18,"daysTotal":30,"limitsUsed":2.4,
        "limitsAvailable":4.3,"projectedLimitsUsed":3.9,"valueUSD":3520,"projectedValueUSD":5800,"costUSD":200,"changes":[]}]}],
     "workingDays":[1,2,3,4,5]}
    """

    private func reportPlan(id: String, name: String = "Claude Max") -> TeamPlanReport {
        TeamPlanReport(
            id: id, provider: "claude", name: name, monthlyCostUSD: 200, renewalDay: 14, memberIDs: nil, includesYou: true,
            cycle: .init(from: "2026-11-14", to: "2026-12-13", daysElapsed: 18, daysTotal: 30, daysLeft: 12),
            valueUSD: 0, projectedValueUSD: 0, projectedMultiple: 0, underused: false
        )
    }

    private func day(_ day: String, _ percent: Double?, value: Double, working: Bool = true) -> Report.Day {
        Report.Day(day: day, percent: percent, estimated: false, working: working, accounts: 1, valueUSD: value)
    }

    private func week(_ from: String, used: Double, value: Double, open: Bool = false, capacity: Double? = nil) -> Report.Week {
        Report.Week(
            from: from, to: from, startsAt: from, endsAt: from + "T10", open: open, percent: capacity.map { used / $0 * 100 } ?? used,
            usedPercent: capacity == nil ? nil : used, capacityPercent: capacity, resets: capacity == nil ? nil : 1,
            estimated: false, accounts: 1, sessions: nil, valueUSD: value
        )
    }

    private func cycle(_ from: String, changes: [Report.Change], current: Bool = false) -> Report.Cycle {
        Report.Cycle(
            from: from, to: from, current: current, daysElapsed: 30, daysTotal: 30, limitsUsed: 2.9, limitsAvailable: 4.4,
            projectedLimitsUsed: nil, valueUSD: 4760, projectedValueUSD: nil, costUSD: 142, changes: changes
        )
    }

    func testDecodesAndMatchesAPlanByIdOrByProviderAndName() throws {
        let report = try JSONDecoder().decode(Report.self, from: Data(json.utf8))
        let plan = try XCTUnwrap(report.plan(for: reportPlan(id: "p-new")))
        XCTAssertEqual(plan.weeks.first?.used, 135, "a week with a claimed reset counts the share used in all")
        XCTAssertEqual(plan.cycles.first?.projectedValueUSD, 5800)
        XCTAssertNotNil(report.plan(for: reportPlan(id: "p-old")), "ids change on every save")
        XCTAssertNil(report.plan(for: reportPlan(id: "p-old", name: "Claude Pro")))
    }

    func testFullLimitWorthNeedsFivePercentOfTheLimit() {
        XCTAssertEqual(Report.fullLimitWorth(valueUSD: 228, percent: 15), 1520)
        XCTAssertEqual(Report.fullLimitWorth(valueUSD: 50, percent: 5), 1000)
        XCTAssertNil(Report.fullLimitWorth(valueUSD: 14, percent: 4.9), "rounding makes the ratio noisy under 5%")
        XCTAssertNil(Report.fullLimitWorth(valueUSD: 14, percent: nil))
        XCTAssertEqual(Report.fullLimitWorth(week("2026-11-12", used: 135, value: 1960, capacity: 200)) ?? 0, 1451.85, accuracy: 0.01)
        var cycle = cycle("2026-11-14", changes: [])
        XCTAssertEqual(Report.fullLimitWorth(cycle) ?? 0, 4760 / 2.9, accuracy: 0.001)
        cycle.limitsUsed = 0.04
        XCTAssertNil(Report.fullLimitWorth(cycle))
        XCTAssertEqual(TeamPlanUsageReportFormat.worth(nil), "—")
        XCTAssertEqual(TeamPlanUsageReportFormat.worth(1466.4), "$1,466")
    }

    func testDaySummaryCountsFinishedDaysOnly() {
        let days = [
            day("2026-11-27", 15, value: 228),
            day("2026-11-28", 1, value: 14, working: false),
            day("2026-11-29", 0, value: 0, working: false),
            day("2026-11-30", 25, value: 300),
            day("2026-12-01", 9, value: 131),
        ]
        let summary = Report.daySummary(days, today: "2026-12-01")
        XCTAssertEqual(summary.averagePercent, 20, "working days before today")
        XCTAssertEqual(summary.valueUSD, 673, "every day shown, today included")
        XCTAssertEqual(summary.fullLimitWorth ?? 0, 528.0 / 40 * 100, accuracy: 0.001, "finished days at 5% or more")
        XCTAssertEqual(Report.pacePercent(workingDays: nil), 20)
        XCTAssertEqual(Report.pacePercent(workingDays: [1, 2, 3, 4]), 25)
    }

    func testPaceDeltaPerDay() {
        XCTAssertEqual(Report.paceDelta(day("2026-11-30", 22, value: 1), today: "2026-12-01", pace: 20), .points(2))
        XCTAssertEqual(Report.paceDelta(day("2026-11-30", 17, value: 1), today: "2026-12-01", pace: 20), .points(-3))
        XCTAssertEqual(Report.paceDelta(day("2026-11-29", 0, value: 0, working: false), today: "2026-12-01", pace: 20), .off)
        XCTAssertEqual(Report.paceDelta(day("2026-12-01", 9, value: 1), today: "2026-12-01", pace: 20), .today)
        XCTAssertEqual(Report.paceDelta(day("2026-11-30", nil, value: 0), today: "2026-12-01", pace: 20), .noData)
        XCTAssertEqual(TeamPlanUsageReportFormat.paceDelta(.points(2)), "+2 pts")
        XCTAssertEqual(TeamPlanUsageReportFormat.paceDelta(.points(-3)), "−3 pts")
        XCTAssertEqual(TeamPlanUsageReportFormat.paceDelta(.points(-2.5)), "−2.5 pts")
    }

    func testDayShareText() {
        XCTAssertEqual(TeamPlanUsageReportFormat.dayShare(day("2026-11-29", 0, value: 0, working: false)), "off")
        XCTAssertEqual(TeamPlanUsageReportFormat.dayShare(day("2026-11-28", 1, value: 14, working: false)), "1%")
        var estimated = day("2026-11-25", 17, value: 259)
        estimated.estimated = true
        XCTAssertEqual(TeamPlanUsageReportFormat.dayShare(estimated), "~17%")
    }

    func testWeekSummaryUsesClosedWeeksAndTheTrendFromTheOldest() throws {
        let weeks = [
            week("2026-10-08", used: 92, value: 1480),
            week("2026-10-15", used: 4, value: 80),
            week("2026-11-12", used: 135, value: 1960, capacity: 200),
            week("2026-11-19", used: 96, value: 1344),
            week("2026-11-26", used: 45, value: 660, open: true),
        ]
        let summary = Report.weekSummary(weeks)
        XCTAssertEqual(summary.averageUsed ?? 0, (92 + 4 + 135 + 96) / 4.0, accuracy: 0.001)
        XCTAssertEqual(summary.averageValueUSD ?? 0, (1480 + 80 + 1960 + 1344) / 4.0, accuracy: 0.001)
        XCTAssertEqual(summary.lastWorth ?? 0, 1400, accuracy: 0.001)
        XCTAssertEqual(summary.oldestWorth ?? 0, 1480 / 0.92, accuracy: 0.001)
        XCTAssertEqual(summary.oldestFrom, "2026-10-08")
        let trend = try XCTUnwrap(summary.trend)
        XCTAssertEqual(trend.weeks, 3)
        XCTAssertEqual(trend.percent, (1400 - 1480 / 0.92) / (1480 / 0.92) * 100, accuracy: 0.001)
        XCTAssertEqual(TeamPlanUsageReportFormat.trend(trend), "↓ 13% in 3 weeks: the limit buys less usage")
        XCTAssertNil(Report.weekSummary([weeks[0], weeks[4]]).trend, "one closed week has nothing to compare")
        XCTAssertEqual(TeamPlanUsageReportFormat.weekUsed(weeks[2]), "135% of 200%")
        XCTAssertEqual(TeamPlanUsageReportFormat.weekUsed(weeks[3]), "96%")
    }

    func testCycleChangeArrowsFollowThePrice() {
        let cycles = [
            cycle("2026-08-14", changes: [.init(name: "Max 5×", monthlyCostUSD: 100, from: "2026-08-14"), .init(name: "Max 20×", monthlyCostUSD: 200, from: "2026-09-01")]),
            cycle("2026-09-14", changes: [.init(name: "Max 20×", monthlyCostUSD: 200, from: "2026-09-14")]),
            cycle("2026-10-14", changes: [.init(name: "Max 5×", monthlyCostUSD: 100, from: "2026-10-20")]),
            cycle("2026-11-14", changes: [.init(name: "Pro", monthlyCostUSD: 20, from: "2026-11-20")]),
        ]
        let lines = Report.changeLines(cycles)
        XCTAssertEqual(lines[0], [.init(name: "Max 20×", from: "2026-09-01", direction: .up)], "a cycle's starting terms are no change")
        XCTAssertEqual(lines[1], [], "the same terms carried over")
        XCTAssertEqual(lines[2], [.init(name: "Max 5×", from: "2026-10-20", direction: .down)])
        XCTAssertEqual(lines[3].first?.direction, .down)
        let first = Report.changeLines([cycle("2026-11-14", changes: [.init(name: "Pro", monthlyCostUSD: 20, from: "2026-11-20")])])
        XCTAssertEqual(first, [[.init(name: "Pro", from: "2026-11-20", direction: nil)]], "no arrow without the price before")
        let history = [TeamPlan.Change(effectiveFrom: "2026-11-20", name: "Pro", monthlyCostUSD: 20, previousName: "Max 5×", previousMonthlyCostUSD: 100)]
        XCTAssertEqual(
            Report.changeLines([cycle("2026-11-14", changes: [.init(name: "Pro", monthlyCostUSD: 20, from: "2026-11-20")])], planChanges: history),
            [[.init(name: "Pro", from: "2026-11-20", direction: .down)]], "the plan's price history tells the price before"
        )
        XCTAssertTrue(TeamPlanUsageReportFormat.change(lines[0][0]).hasPrefix("↑ Max 20× from "))
    }

    func testCycleCostAndValuePerDollar() throws {
        let report = try JSONDecoder().decode(Report.self, from: Data(json.utf8))
        let current = try XCTUnwrap(report.plans.first?.cycles.first)
        XCTAssertEqual(Report.costPerLimit(current) ?? 0, 200 / 4.3, accuracy: 0.001)
        XCTAssertEqual(Report.valuePerDollar(current), 29, "the current cycle uses its projection")
        XCTAssertEqual(Report.valuePerDollar(cycle("2026-10-14", changes: [])) ?? 0, 4760 / 142.0, accuracy: 0.001)
        XCTAssertEqual(TeamPlanUsageReportFormat.limitsUsed(2.4, of: 4.3), "2.4 of 4.3")
    }

    func testLoadsTheReportOnRequestAndRefreshesItWithThePlans() async throws {
        let api = FakeTeamsAPI()
        api.teamsResult = [TeamSummary(id: "t1", name: "Crew", role: .member, memberCount: 2)]
        let sessions = InMemoryTeamsSessionStore()
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "TeamPlanUsageReportTests-\(UUID().uuidString)"))
        let teams = TeamsStore(
            api: api, sessionStore: sessions, signInProvider: FakeAppleSignIn(), historySources: { [] },
            deviceID: { "device-0001" }, deviceName: "Mac", uploadDebounce: .zero, defaults: defaults
        )
        let store = TeamPlansStore(teams: teams, api: api, defaults: defaults)
        api.usageReportResult = try JSONDecoder().decode(Report.self, from: Data(json.utf8))

        await store.load(teamID: "t1")
        XCTAssertFalse(api.log.contains { $0.hasPrefix("planUsageReport") }, "the report waits until it is opened")
        await store.loadUsageReport(teamID: "t1")
        XCTAssertEqual(store.usageReport(teamID: "t1")?.plans.count, 1)
        await store.load(teamID: "t1")
        XCTAssertEqual(api.log.filter { $0.hasPrefix("planUsageReport") }, ["planUsageReport t1 14 8 4", "planUsageReport t1 14 8 4"])

        api.usageReportError = TeamsAPIError(kind: .server, message: "Down")
        await store.loadUsageReport(teamID: "t1")
        XCTAssertNotNil(store.usageReportError(teamID: "t1"))
        XCTAssertNotNil(store.usageReport(teamID: "t1"), "a failed reload keeps the report already shown")
    }
}
