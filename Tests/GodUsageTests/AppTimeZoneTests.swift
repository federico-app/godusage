import XCTest
@testable import GodUsage

@MainActor
final class AppTimeZoneTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "AppTimeZoneTests"

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        NSTimeZone.default = NSTimeZone.system
    }

    private func team(_ id: String, zone: String?, joined: String?) -> TeamSummary {
        TeamSummary(id: id, name: id, role: .member, memberCount: 2, timeZone: zone, joinedAt: joined)
    }

    func testTheFirstJoinedTeamSetsTheZone() {
        let teams = [
            team("later", zone: "America/New_York", joined: "2026-11-01T10:00:00.000Z"),
            team("first", zone: "Europe/Rome", joined: "2026-10-01T10:00:00.000Z"),
            team("old-server", zone: nil, joined: "2026-09-01T10:00:00.000Z"),
        ]
        XCTAssertEqual(AppTimeZone.teamZoneIdentifier(for: teams), "Europe/Rome")
        XCTAssertTrue(AppTimeZone.teamsDisagree(teams))
        XCTAssertFalse(AppTimeZone.teamsDisagree([teams[1], teams[2]]))
        XCTAssertNil(AppTimeZone.teamZoneIdentifier(for: [teams[2]]))
        XCTAssertNil(AppTimeZone.teamZoneIdentifier(for: []))
    }

    func testAdoptingAZoneMovesTheDaysAndRemembersIt() {
        XCTAssertTrue(AppTimeZone.adopt("Pacific/Kiritimati", defaults: defaults))
        XCTAssertEqual(AppTimeZone.zone.identifier, "Pacific/Kiritimati")
        XCTAssertEqual(Calendar.current.timeZone.identifier, "Pacific/Kiritimati")
        XCTAssertEqual(defaults.string(forKey: AppTimeZone.defaultsKey), "Pacific/Kiritimati")
        XCTAssertFalse(AppTimeZone.adopt("Pacific/Kiritimati", defaults: defaults), "the same zone again changes nothing")

        XCTAssertTrue(AppTimeZone.adopt(nil, defaults: defaults))
        XCTAssertEqual(AppTimeZone.zone.identifier, NSTimeZone.system.identifier)
        XCTAssertNil(defaults.string(forKey: AppTimeZone.defaultsKey))
    }

    func testDaysTurnOverAtTheTeamsMidnightWithDaylightSavingTime() {
        AppTimeZone.adopt("Europe/Rome", defaults: defaults)
        // 23:30 UTC is 00:30 the next day in Rome in winter (UTC+1)…
        XCTAssertEqual(DailyUsageAccumulator.dayKey(from: Date(timeIntervalSince1970: 1_797_377_400)), "2026-12-16")
        // …and 22:30 UTC is still 23:30 the same day.
        XCTAssertEqual(DailyUsageAccumulator.dayKey(from: Date(timeIntervalSince1970: 1_797_373_800)), "2026-12-15")
        // In summer (UTC+2), 22:30 UTC is already 00:30 the next day.
        XCTAssertEqual(DailyUsageAccumulator.dayKey(from: Date(timeIntervalSince1970: 1_783_290_600)), "2026-07-06")
    }

    func testAnUnknownZoneFollowsTheMac() {
        let mac = TimeZone(identifier: "Asia/Shanghai")!
        XCTAssertEqual(AppTimeZone.resolve("Mars/Olympus", system: mac), mac)
        XCTAssertEqual(AppTimeZone.resolve(nil, system: mac), mac)
        XCTAssertEqual(AppTimeZone.resolve("Europe/Rome", system: mac).identifier, "Europe/Rome")
    }

    func testDayLabelsUseTheTeamsZone() {
        AppTimeZone.adopt("Pacific/Kiritimati", defaults: defaults)
        XCTAssertEqual(Date.FormatStyle.dateTime.day().inAppTimeZone().timeZone.identifier, "Pacific/Kiritimati")
    }
}
