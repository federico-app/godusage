import XCTest
@testable import GodUsage

@MainActor
final class TeamsStoreTests: XCTestCase {
    private var api: FakeTeamsAPI!
    private var sessions: InMemoryTeamsSessionStore!
    private var signIn: FakeAppleSignIn!
    private var deviceID: String?
    private var sources: [TeamHistorySource] = []

    override func setUp() async throws {
        api = FakeTeamsAPI()
        sessions = InMemoryTeamsSessionStore()
        signIn = FakeAppleSignIn()
        deviceID = "device-0001"
    }

    private func makeStore() -> TeamsStore {
        TeamsStore(
            api: api,
            sessionStore: sessions,
            signInProvider: signIn,
            historySources: { [unowned self] in self.sources },
            deviceID: { [unowned self] in self.deviceID },
            deviceName: "Test Mac",
            now: { Date(timeIntervalSince1970: 1_791_200_000) },
            uploadDebounce: .zero,
            minimumUploadInterval: 900
        )
    }

    func testSignInSavesTheSessionAndLoadsTeams() async {
        api.teamsResult = [TeamSummary(id: "t1", name: "Crew", role: .member, memberCount: 3)]
        let store = makeStore()
        await store.signIn()

        XCTAssertEqual(api.signInCalls, [FakeTeamsAPI.SignInCall(code: "one-time-code", codeVerifier: "verifier")])
        XCTAssertEqual(store.user?.displayName, "Fede")
        XCTAssertEqual(store.teams.map(\.id), ["t1"])
        XCTAssertEqual(sessions.saved?.token, "session")
        XCTAssertNil(store.errorMessage)
    }

    func testTheAppsDaysFollowTheFirstJoinedTeamUntilSignOut() async {
        defer { NSTimeZone.default = NSTimeZone.system }
        api.teamsResult = [
            TeamSummary(id: "t2", name: "Later", role: .member, memberCount: 2, timeZone: "America/New_York", joinedAt: "2026-11-01T00:00:00.000Z"),
            TeamSummary(id: "t1", name: "Crew", role: .member, memberCount: 3, timeZone: "Pacific/Kiritimati", joinedAt: "2026-10-01T00:00:00.000Z"),
        ]
        let store = makeStore()
        var recounts = 0
        store.onTimeZoneChange = { recounts += 1 }
        await store.signIn()

        XCTAssertEqual(AppTimeZone.zone.identifier, "Pacific/Kiritimati")
        XCTAssertEqual(recounts, 1)

        await store.signOut()
        XCTAssertEqual(AppTimeZone.zone.identifier, NSTimeZone.system.identifier)
        XCTAssertEqual(recounts, 2)
    }

    func testExportReturnsTheServerDocumentOrShowsTheError() async {
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        let store = makeStore()
        let data = await store.exportData()
        XCTAssertEqual(data.map { String(decoding: $0, as: UTF8.self) }, #"{"schema":"godusage.export.v1"}"#)

        api.exportError = TeamsAPIError(kind: .network, message: "Offline.")
        let failed = await store.exportData()
        XCTAssertNil(failed)
        XCTAssertEqual(store.errorMessage, "Offline.")
    }

    func testCancelledSignInShowsNoError() async {
        signIn.error = AppleSignInError.cancelled
        let store = makeStore()
        await store.signIn()
        XCTAssertFalse(store.isSignedIn)
        XCTAssertNil(store.errorMessage)
    }

    func testAnExpiredSessionSignsOutWithAMessage() async {
        sessions.saved = TeamsSession(token: "old", user: TeamsUser(id: "u1", displayName: "Fede"))
        api.meError = TeamsAPIError(kind: .unauthorized, message: "Sign in again.")
        let store = makeStore()
        XCTAssertTrue(store.isSignedIn)

        await store.refresh()

        XCTAssertFalse(store.isSignedIn)
        XCTAssertNil(sessions.saved)
        XCTAssertEqual(store.errorMessage, "Your teams sign-in ended. Sign in again.")
    }

    func testSignOutRemovesThisMacsUsageFirst() async {
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        let store = makeStore()
        await store.signOut()
        XCTAssertEqual(api.log, ["deleteDevice device-0001", "signOut"])
        XCTAssertFalse(store.isSignedIn)
    }

    func testSignOutStaysSignedInWhenRemovingUsageFails() async {
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        api.deleteDeviceError = TeamsAPIError(kind: .network, message: "Offline.")
        let store = makeStore()
        await store.signOut()
        XCTAssertTrue(store.isSignedIn, "signing out must not strand this Mac's usage on the server")
        XCTAssertEqual(store.errorMessage, "Offline.")
    }

    func testUploadWaitsForADurableDeviceID() async {
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        deviceID = nil
        let store = makeStore()
        await store.uploadNow()
        XCTAssertTrue(api.uploads.isEmpty)
        XCTAssertNotNil(store.uploadError)

        deviceID = "device-0001"
        await store.uploadNow()
        XCTAssertEqual(api.uploads.map(\.deviceID), ["device-0001"])
        XCTAssertEqual(api.uploads.first?.upload.deviceName, "Test Mac")
        XCTAssertNil(store.uploadError)
    }

    func testScheduledUploadsAreThrottledUnlessForced() async throws {
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        api.teamsResult = [TeamSummary(id: "t1", name: "Crew", role: .member, memberCount: 2)]
        let store = makeStore()
        await store.refresh() // loads teams and schedules the first upload
        try await waitUntil { self.api.uploads.count == 1 }

        store.scheduleUpload()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(api.uploads.count, 1, "unchanged usage inside the interval is skipped")

        store.scheduleUpload(force: true)
        try await waitUntil { self.api.uploads.count == 2 }
    }

    func testChangedUsageUploadsInsideTheInterval() async throws {
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        api.teamsResult = [TeamSummary(id: "t1", name: "Crew", role: .member, memberCount: 2)]
        let store = makeStore()
        await store.refresh()
        try await waitUntil { self.api.uploads.count == 1 }

        let history = ProviderUsageHistory(series: DailyUsageSeries(daily: [
            DailyUsageEntry(date: "2026-10-05", totalTokens: 1_000, costUSD: 1.5),
        ]))
        sources = [TeamHistorySource(cardID: "claude", scope: .machineLocal, history: history)]
        store.scheduleUpload()
        try await waitUntil { self.api.uploads.count == 2 }
        XCTAssertEqual(api.uploads.last?.upload.providers.map(\.provider), ["claude"])
        XCTAssertNil(api.uploads.first?.upload.partial, "the first upload after launch sends the whole window")
        XCTAssertEqual(api.uploads.last?.upload.partial, true, "later ones send only what changed")
        XCTAssertNil(api.uploads.last?.upload.windowStart)
    }

    func testOnlyAServerThatTakesPartialUploadsGetsThem() async throws {
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        api.teamsResult = [TeamSummary(id: "t1", name: "Crew", role: .member, memberCount: 2)]
        api.takesPartialUploads = false
        let store = makeStore()
        await store.refresh()
        try await waitUntil { self.api.uploads.count == 1 }

        sources = [TeamHistorySource(cardID: "claude", scope: .machineLocal, history: ProviderUsageHistory(series: DailyUsageSeries(daily: [
            DailyUsageEntry(date: "2026-10-04", totalTokens: 1_000, costUSD: 1.5),
        ])))]
        store.scheduleUpload()
        try await waitUntil { self.api.uploads.count == 2 }
        XCTAssertNil(api.uploads.last?.upload.partial)
        XCTAssertNotNil(api.uploads.last?.upload.windowStart)
    }

    func testABoardLoadsTodayAndTheMonthInTheSameRequest() async {
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        api.statsResult = board([("u1", "Fede", 1, 5)])
        api.statsPaused = true
        let store = makeStore()
        let extras = TeamsStore.extraBoards(range: .month, sort: .tokens, endingOn: nil)
        await store.loadStats(teamID: "t1", range: .month, sort: .tokens, include: extras)

        XCTAssertEqual(api.statsCalls.count, 1)
        XCTAssertEqual(api.statsCalls.first?.include, [.today, .monthToDate])
        XCTAssertNotNil(store.cachedStats[.init(teamID: "t1", range: .today, sort: .cost)])
        XCTAssertNotNil(store.cachedStats[.init(teamID: "t1", range: .monthToDate, sort: .cost)])
        XCTAssertTrue(store.statsPaused)
        XCTAssertEqual(TeamsStore.extraBoards(range: .today, sort: .cost, endingOn: nil), [.monthToDate])
        XCTAssertEqual(TeamsStore.extraBoards(range: .week, sort: .cost, endingOn: "2026-09-30"), [])
    }

    func testAForcedUploadSurvivesALaterPlainSchedule() async throws {
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        api.teamsResult = [TeamSummary(id: "t1", name: "Crew", role: .member, memberCount: 2)]
        let store = makeStore()
        await store.refresh()
        try await waitUntil { self.api.uploads.count == 1 }

        store.scheduleUpload(force: true)
        store.scheduleUpload()
        try await waitUntil { self.api.uploads.count == 2 }
    }

    func testNoUploadsWithoutATeam() async throws {
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        let store = makeStore()
        await store.refresh()
        store.scheduleUpload()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(api.uploads.isEmpty)
    }

    func testAnInviteReceivedWhileSignedOutIsShownAfterSignIn() async throws {
        let store = makeStore()
        let received = await store.receiveInvite("godusage://join/AbC_123-xyz0")
        XCTAssertTrue(received)
        XCTAssertEqual(store.pendingInvite?.code, "AbC_123-xyz0")
        XCTAssertNil(store.pendingInvite?.preview)

        await store.signIn()
        XCTAssertEqual(store.pendingInvite?.preview?.team.name, "Crew")

        await store.acceptPendingInvite()
        XCTAssertNil(store.pendingInvite)
        XCTAssertEqual(store.teams.map(\.name), ["Crew"])
        XCTAssertEqual(store.details["t1"]?.members.count, 2)
    }

    func testAnExpiredInviteClearsWithItsMessage() async {
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        api.inviteError = TeamsAPIError(kind: .notFound, message: "This invite link is no longer valid.")
        let store = makeStore()
        await store.receiveInvite("AbC_123-xyz0")
        XCTAssertNil(store.pendingInvite)
        XCTAssertEqual(store.errorMessage, "This invite link is no longer valid.")
    }

    func testChangingARoleStoresTheUpdatedTeam() async {
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        let store = makeStore()
        await store.setRole(.owner, of: "u2", in: "t1")
        XCTAssertTrue(api.log.contains("setMemberRole t1 u2 owner"))
        XCTAssertNotNil(store.details["t1"])
        XCTAssertNil(store.errorMessage)
    }

    func testLeavingYourselfOutSendsYourOwnID() async {
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        let store = makeStore()
        await store.setCountsUsage(false, of: "u1", in: "t1")
        XCTAssertTrue(api.log.contains("setCountsUsage t1 u1 false"))
        XCTAssertNotNil(store.details["t1"])
    }

    func testMakingAMemberAViewerSendsTheirID() async {
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        let store = makeStore()
        await store.setCountsUsage(false, of: "u2", in: "t1")
        await store.setCountsUsage(true, of: "u2", in: "t1")
        XCTAssertEqual(api.log.suffix(2), ["setCountsUsage t1 u2 false", "setCountsUsage t1 u2 true"])
        XCTAssertNil(store.errorMessage)
    }

    func testAMemberFromAnOlderBackendCounts() throws {
        let json = #"{"id":"u1","displayName":"Fede","role":"owner","joinedAt":"2026-10-05T00:00:00Z"}"#
        XCTAssertTrue(try JSONDecoder().decode(TeamMember.self, from: Data(json.utf8)).counts)
        let out = #"{"id":"u1","displayName":"Fede","role":"owner","joinedAt":"2026-10-05T00:00:00Z","countsUsage":false}"#
        XCTAssertFalse(try JSONDecoder().decode(TeamMember.self, from: Data(out.utf8)).counts)
    }

    func testLeavingForgetsTheTeam() async {
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        api.teamsResult = [TeamSummary(id: "t1", name: "Crew", role: .member, memberCount: 2)]
        let store = makeStore()
        await store.refresh()
        await store.leaveTeam("t1")
        XCTAssertTrue(store.teams.isEmpty)
        XCTAssertTrue(api.log.contains("removeMember t1 u1"))
    }

    private func board(_ members: [(String, String, Int, Double)]) -> TeamStats {
        TeamStats(
            range: .init(name: .today, from: "2026-10-05", to: "2026-10-05"),
            sort: .cost,
            totals: UsageTotals(tokens: members.count, costUSD: members.reduce(0) { $0 + $1.3 }),
            members: members.map { TeamStats.Member(userID: $0.0, displayName: $0.1, rank: $0.2, tokens: 1, costUSD: $0.3, providers: []) },
            providers: [],
            models: [],
            daily: []
        )
    }

    func testMenuBarStandingFollowsTheSettingAndTheSelectedTeam() async {
        let defaults = UserDefaults(suiteName: "TeamsStoreTests-\(UUID().uuidString)")!
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        api.teamsResult = [TeamSummary(id: "t1", name: "Crew", role: .member, memberCount: 2)]
        api.statsResult = board([("ada", "Ada", 1, 9), ("u1", "Fede", 2, 5)])
        let store = TeamsStore(
            api: api, sessionStore: sessions, signInProvider: signIn, historySources: { [] }, deviceID: { "device-0001" },
            deviceName: "Mac", uploadDebounce: .zero, defaults: defaults
        )
        await store.refresh()
        await store.loadStats(teamID: "t1", range: .today, sort: .cost)
        XCTAssertNil(store.menuBarStanding, "off by default")

        store.showRankInMenuBar = true
        // Fede spent $5 of the team's $14 today.
        XCTAssertEqual(store.menuBarStanding?.rank, 2)
        XCTAssertEqual(store.menuBarStanding?.share, "36%")
        XCTAssertEqual(store.menuBarStanding?.spendUSD, 5)
    }

    /// `GET /v1/team` serves the standing with the menu bar setting off, and asking for it keeps
    /// today's board loading for a while.
    func testLocalAPIGetsTheStandingWithTheSettingOff() async {
        let defaults = UserDefaults(suiteName: "TeamsStoreTests-\(UUID().uuidString)")!
        let clock = SyncClock(Date(timeIntervalSince1970: 1_791_200_000))
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        api.teamsResult = [TeamSummary(id: "t1", name: "Crew", role: .member, memberCount: 2)]
        api.statsResult = board([("ada", "Ada", 1, 9), ("u1", "Fede", 2, 5)])
        let store = TeamsStore(
            api: api, sessionStore: sessions, signInProvider: signIn, historySources: { [] }, deviceID: { "device-0001" },
            deviceName: "Mac", now: { clock.now }, uploadDebounce: .zero, defaults: defaults
        )
        await store.refresh()
        XCTAssertFalse(store.wantsTodayStanding)
        XCTAssertTrue(store.noteLocalAPIStandingRequest(), "first request: load now")
        XCTAssertFalse(store.noteLocalAPIStandingRequest(), "already kept fresh")
        XCTAssertTrue(store.wantsTodayStanding)
        await store.loadTodayStanding()

        XCTAssertNil(store.menuBarStanding)
        XCTAssertEqual(store.todayStanding?.rank, 2)
        XCTAssertEqual(store.todayStanding?.spendUSD, 5)

        clock.set(clock.now + TeamsStore.localAPIStandingInterest + 1)
        XCTAssertFalse(store.wantsTodayStanding, "no request lately")
    }

    func testShareText() {
        XCTAssertEqual(TeamsStore.shareText(5, of: 14), "36%")
        XCTAssertEqual(TeamsStore.shareText(14, of: 14), "100%")
        XCTAssertEqual(TeamsStore.shareText(0.01, of: 14), "<1%")
        XCTAssertEqual(TeamsStore.shareText(0, of: 14), "0%")
        XCTAssertNil(TeamsStore.shareText(0, of: 0))
    }

    func testOvertakesNotifyAfterTheBaseline() async {
        let defaults = UserDefaults(suiteName: "TeamsStoreTests-\(UUID().uuidString)")!
        var posted: [String] = []
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        api.teamsResult = [TeamSummary(id: "t1", name: "Crew", role: .member, memberCount: 2)]
        let store = TeamsStore(
            api: api, sessionStore: sessions, signInProvider: signIn, historySources: { [] }, deviceID: { "device-0001" },
            deviceName: "Mac", uploadDebounce: .zero,
            notificationSettings: { (true, false) },
            postNotification: { _, title, _, _ in posted.append(title); return true },
            defaults: defaults
        )
        await store.refresh()

        api.statsResult = board([("u1", "Fede", 1, 9), ("ada", "Ada", 2, 5)])
        await store.checkTeamEvents()
        XCTAssertTrue(posted.isEmpty, "the first check only records the baseline")

        api.statsResult = board([("ada", "Ada", 1, 12), ("u1", "Fede", 2, 9)])
        await store.checkTeamEvents()
        XCTAssertEqual(posted, ["Ada Passed You"])

        await store.checkTeamEvents()
        XCTAssertEqual(posted.count, 1, "an unchanged standing does not alert again")
    }

    func testTwoChecksAtOnceAlertOnce() async {
        let defaults = UserDefaults(suiteName: "TeamsStoreTests-\(UUID().uuidString)")!
        var posted: [String] = []
        sessions.saved = TeamsSession(token: "s", user: TeamsUser(id: "u1", displayName: "Fede"))
        api.teamsResult = [TeamSummary(id: "t1", name: "Crew", role: .member, memberCount: 2)]
        let store = TeamsStore(
            api: api, sessionStore: sessions, signInProvider: signIn, historySources: { [] }, deviceID: { "device-0001" },
            deviceName: "Mac", uploadDebounce: .zero,
            notificationSettings: { (true, false) },
            postNotification: { _, title, _, _ in posted.append(title); return true },
            defaults: defaults
        )
        await store.refresh()
        api.statsResult = board([("u1", "Fede", 1, 9), ("ada", "Ada", 2, 5)])
        await store.checkTeamEvents()

        api.statsResult = board([("ada", "Ada", 1, 12), ("u1", "Fede", 2, 9)])
        async let first: Void = store.checkTeamEvents()
        async let second: Void = store.checkTeamEvents()
        _ = await (first, second)
        XCTAssertEqual(posted, ["Ada Passed You"])
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<100 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }
}

// MARK: - Fakes

@MainActor
final class InMemoryTeamsSessionStore: TeamsSessionStoring {
    var saved: TeamsSession?
    func load() throws -> TeamsSession? { saved }
    func save(_ session: TeamsSession?) throws { saved = session }
}

@MainActor
final class FakeAppleSignIn: AppleSignInProviding {
    var error: Error?
    func signIn() async throws -> AppleSignInResult {
        if let error { throw error }
        return AppleSignInResult(code: "one-time-code", codeVerifier: "verifier")
    }
}

final class FakeTeamsAPI: TeamsAPI, @unchecked Sendable {
    struct SignInCall: Equatable {
        var code: String
        var codeVerifier: String
    }

    var signInCalls: [SignInCall] = []
    var log: [String] = []
    var uploads: [(deviceID: String, upload: TeamUsageUpload)] = []
    var teamsResult: [TeamSummary] = []
    var meError: Error?
    var deleteDeviceError: Error?
    var inviteError: Error?

    private let crew = TeamDetail(
        id: "t1",
        name: "Crew",
        role: .member,
        createdAt: "2026-10-05T00:00:00Z",
        inviteURL: URL(string: "https://api.example/join/AbC_123-xyz0")!,
        publicBoardURL: nil,
        members: [
            TeamMember(id: "owner", displayName: "Owner", role: .owner, joinedAt: "2026-10-05T00:00:00Z"),
            TeamMember(id: "u1", displayName: "Fede", role: .member, joinedAt: "2026-10-05T00:00:00Z"),
        ]
    )

    func exchangeAppleSignIn(code: String, codeVerifier: String) async throws -> TeamsSession {
        signInCalls.append(SignInCall(code: code, codeVerifier: codeVerifier))
        return TeamsSession(token: "session", user: TeamsUser(id: "u1", displayName: "Fede"))
    }

    func signOut(token: String) async throws { log.append("signOut") }

    func me(token: String) async throws -> TeamsUser {
        if let meError { throw meError }
        return TeamsUser(id: "u1", displayName: "Fede")
    }

    func rename(token: String, displayName: String) async throws -> TeamsUser { TeamsUser(id: "u1", displayName: displayName) }
    func deleteAccount(token: String) async throws { log.append("deleteAccount") }
    var exportError: Error?
    func exportData(token: String) async throws -> Data {
        if let exportError { throw exportError }
        return Data(#"{"schema":"godusage.export.v1"}"#.utf8)
    }
    func teams(token: String) async throws -> [TeamSummary] { teamsResult }
    func team(token: String, id: String) async throws -> TeamDetail { crew }
    func createTeam(token: String, name: String) async throws -> TeamDetail { crew }
    func updateTeam(token: String, id: String, name: String?, publicBoard: Bool?, timeZone: String?) async throws -> TeamDetail { crew }
    func deleteTeam(token: String, id: String) async throws { log.append("deleteTeam \(id)") }
    func rotateInvite(token: String, teamID: String) async throws -> TeamDetail { crew }

    func removeMember(token: String, teamID: String, userID: String) async throws {
        log.append("removeMember \(teamID) \(userID)")
    }

    func setMemberRole(token: String, teamID: String, userID: String, role: TeamRole) async throws -> TeamDetail {
        log.append("setMemberRole \(teamID) \(userID) \(role.rawValue)")
        return crew
    }

    func setCountsUsage(token: String, teamID: String, userID: String, counts: Bool) async throws -> TeamDetail {
        log.append("setCountsUsage \(teamID) \(userID) \(counts)")
        return crew
    }

    func invite(token: String, code: String) async throws -> InvitePreview {
        if let inviteError { throw inviteError }
        return InvitePreview(team: .init(id: "t1", name: "Crew", memberCount: 1), alreadyMember: false)
    }

    func acceptInvite(token: String, code: String) async throws -> TeamDetail { crew }

    var statsResult: TeamStats?
    var statsCalls: [(range: StatsRange, include: [StatsRange])] = []
    var statsPaused: Bool?
    var statsReactions: TeamReactions?
    func stats(token: String, teamID: String, range: StatsRange, sort: StatsSort, today: String, include: [StatsRange]) async throws -> TeamStatsResponse {
        statsCalls.append((range, include))
        guard let statsResult else { throw TeamsAPIError(kind: .server, message: "unused") }
        let extra = Dictionary(uniqueKeysWithValues: include.map { ($0.rawValue, statsResult) })
        return TeamStatsResponse(team: .init(id: teamID, name: "Crew"), stats: statsResult, reactions: statsReactions, extra: include.isEmpty ? nil : extra, paused: statsPaused)
    }

    var takesPartialUploads = true
    func uploadUsage(token: String, deviceID: String, upload: TeamUsageUpload) async throws -> Bool {
        uploads.append((deviceID, upload))
        return takesPartialUploads
    }

    func deleteDevice(token: String, deviceID: String) async throws {
        if let deleteDeviceError { throw deleteDeviceError }
        log.append("deleteDevice \(deviceID)")
    }

    var reactionCalls: [(String, TeamReaction, Bool)] = []
    func setReaction(token: String, teamID: String, userID: String, reaction: TeamReaction, on: Bool) async throws -> TeamReactions {
        reactionCalls.append((userID, reaction, on))
        let mine: [TeamReaction] = on ? [reaction] : []
        return TeamReactions(week: "2026-W41", byMember: [userID: MemberReactions(fire: reaction == .fire && on ? 3 : 2, clap: 0, clown: 0, mine: mine)])
    }

    var challengesResult: [TeamChallenge] = []
    func challenges(token: String, teamID: String, today: String) async throws -> [TeamChallenge] { challengesResult }
    func createChallenge(token: String, teamID: String, kind: ChallengeKind, days: Int, today: String) async throws -> TeamChallenge {
        log.append("createChallenge \(kind.rawValue) \(days)")
        return TeamChallenge(id: "c-new", kind: kind, startsOn: today, endsOn: today, createdBy: "u1", finished: false, daysLeft: days, standings: [], winners: [])
    }
    func deleteChallenge(token: String, teamID: String, challengeID: String) async throws { log.append("deleteChallenge \(challengeID)") }
    var plansResult = TeamPlansReport(plans: [], totals: .init(monthlyCostUSD: 0, valueUSD: 0, projectedValueUSD: 0), canEdit: true)
    func plans(token: String, teamID: String, today: String) async throws -> TeamPlansReport { plansResult }
    func savePlans(token: String, teamID: String, plans: [TeamPlan], workingDays: [Int]?, today: String) async throws -> TeamPlansReport {
        log.append("savePlans \(plans.map(\.name).joined(separator: ","))")
        return plansResult
    }
    func setPlanAccountHidden(token: String, teamID: String, planID: String, account: String, hidden: Bool, today: String) async throws -> TeamPlansReport {
        log.append("setPlanAccountHidden \(planID) \(account) \(hidden)")
        return plansResult
    }
    var claimDismissalError: Error?
    func setPlanClaimDismissed(token: String, teamID: String, claim: TeamPlanClaimRef, dismissed: Bool, today: String) async throws -> TeamPlansReport {
        log.append("setPlanClaimDismissed \(claim.provider) \(claim.account) \(claim.windowEndsAt) \(claim.at) \(dismissed)")
        if let claimDismissalError { throw claimDismissalError }
        return plansResult
    }
    var schedulesResult = TeamSchedules(defaultSchedule: .standard, canEditOthers: true, members: [])
    func schedules(token: String, teamID: String) async throws -> TeamSchedules { schedulesResult }
    func saveSchedule(token: String, teamID: String, userID: String, schedule: TeamSchedule?) async throws {
        log.append("saveSchedule \(userID) \(schedule.map { "\($0.start)-\($0.end)" } ?? "default")")
    }
    var historyResult = TeamPlanHistory(plans: [])
    var historyError: Error?
    func planHistory(token: String, teamID: String, today: String, weeks: Int) async throws -> TeamPlanHistory {
        log.append("planHistory \(teamID) \(weeks)")
        if let historyError { throw historyError }
        return historyResult
    }
    var usageReportResult = TeamPlanUsageReport(plans: [], workingDays: nil)
    var usageReportError: Error?
    func planUsageReport(token: String, teamID: String, today: String, days: Int, weeks: Int, cycles: Int) async throws -> TeamPlanUsageReport {
        log.append("planUsageReport \(teamID) \(days) \(weeks) \(cycles)")
        if let usageReportError { throw usageReportError }
        return usageReportResult
    }

    var pairingCodes: [PairingCode] = []
    var linkedDevicesResults: [[LinkedDevice]] = []
    var linkedDevicesError: Error?
    var unlinkError: Error?
    func createPairingCode(token: String) async throws -> PairingCode {
        log.append("createPairingCode")
        return pairingCodes.removeFirst()
    }
    /// Each call returns the next result; the last one repeats.
    func linkedDevices(token: String) async throws -> [LinkedDevice] {
        if let linkedDevicesError { throw linkedDevicesError }
        return linkedDevicesResults.count > 1 ? linkedDevicesResults.removeFirst() : linkedDevicesResults.first ?? []
    }
    func unlinkDevice(token: String, id: String) async throws {
        log.append("unlink \(id)")
        if let unlinkError { throw unlinkError }
    }
}
