import Foundation
import Observation

/// Teams: the signed-in account, the user's teams, a pending invite, and this Mac's usage upload.
/// Everything is off until the user signs in; uploads start once they are in at least one team.
@MainActor
@Observable
final class TeamsStore {
    struct PendingInvite: Equatable {
        var code: String
        /// Loaded once signed in. Nil while signed out or loading.
        var preview: InvitePreview?
    }

    private(set) var session: TeamsSession?
    private(set) var teams: [TeamSummary] = []
    private(set) var details: [String: TeamDetail] = [:]
    private(set) var pendingInvite: PendingInvite?
    private(set) var isBusy = false
    private(set) var errorMessage: String?
    private(set) var lastUploadAt: Date?
    private(set) var uploadError: String?
    /// The latest stats per team/range/sort, so a reopened leaderboard shows instantly while it reloads.
    private(set) var cachedStats: [StatsKey: TeamStats] = [:]
    /// Today's reactions per team, from the latest stats (and reaction changes, see
    /// `TeamsSocialStore`).
    var reactionsByTeam: [String: TeamReactions] = [:]
    /// Each team's monthly champions (newest first), from the latest stats.
    private(set) var championsByTeam: [String: [TeamChampion]] = [:]
    /// Each team's members' spend in the last hour and ⚡ level, by user id, from the latest stats.
    private(set) var momentumByTeam: [String: [String: TeamMomentum]] = [:]
    /// The cards this Mac leaves out of each team, by team id (see `TeamsStore+AccountSharing`).
    var excludedCards: [String: Set<String>] = [:]
    /// Run after each successful upload, after the team notifications (challenge results).
    @ObservationIgnored var afterUploadHooks: [@MainActor () async -> Void] = []
    /// Run when the zone the app's days run in changes (see `AppTimeZone`), so the app recounts them.
    @ObservationIgnored var onTimeZoneChange: (@MainActor () -> Void)?

    var sessionToken: String? { session?.token }

    /// The viewer's calendar day, the key the stats and challenges use for "today".
    func localToday() -> String {
        DailyUsageAccumulator.dayKey(from: now(), calendar: .current)
    }
    private(set) var statsError: String?
    /// The server spent its daily database budget: boards stay as they are until midnight UTC.
    private(set) var statsPaused = false
    static var statsPausedMessage: String { String(localized: "Team stats are paused until midnight UTC to stay within the server’s daily limit.") }
    /// The team the popover and the Teams window show. Falls back to the first team.
    var selectedTeamID: String? {
        get { teams.contains { $0.id == storedSelectedTeamID } ? storedSelectedTeamID : teams.first?.id }
        set {
            storedSelectedTeamID = newValue
            UserDefaults.standard.set(newValue, forKey: Self.selectedTeamKey)
        }
    }
    private var storedSelectedTeamID: String? = UserDefaults.standard.string(forKey: TeamsStore.selectedTeamKey)
    /// The Teams window and Settings → Teams keep their own team, so switching there leaves the
    /// popover and the menu bar alone. `stored` wins while it is still one of the user's teams;
    /// otherwise they start from the popover's team.
    func teamID(preferring stored: String?) -> String? {
        teams.contains { $0.id == stored } ? stored : selectedTeamID
    }
    private static let selectedTeamKey = "godusage.teams.selectedTeam.v1"

    struct StatsKey: Hashable {
        var teamID: String
        var range: StatsRange
        var sort: StatsSort
        /// The period's last day; nil is today.
        var endingOn: String? = nil
    }

    var user: TeamsUser? { session?.user }
    var isSignedIn: Bool { session != nil }

    @ObservationIgnored private let api: any TeamsAPI
    @ObservationIgnored private let sessionStore: any TeamsSessionStoring
    @ObservationIgnored private let signInProvider: any AppleSignInProviding
    @ObservationIgnored let historySources: @MainActor () -> [TeamHistorySource]
    @ObservationIgnored private let deviceID: @MainActor () -> String?
    @ObservationIgnored private let deviceName: String
    @ObservationIgnored let now: @Sendable () -> Date
    /// When `GET /v1/team` last asked for the standing (see `wantsTodayStanding`).
    @ObservationIgnored var localAPIStandingAskedAt: Date?
    static let localAPIStandingInterest: TimeInterval = 30 * 60
    @ObservationIgnored private let uploadDebounce: Duration
    @ObservationIgnored private let minimumUploadInterval: TimeInterval
    @ObservationIgnored private var uploadTask: Task<Void, Never>?
    /// A forced upload stays forced when a plain schedule replaces its pending task.
    @ObservationIgnored private var uploadForcePending = false
    /// The last body the server accepted, so an unchanged one waits for `minimumUploadInterval`.
    @ObservationIgnored private var lastUploaded: TeamUsageUpload?
    /// Learned from the last upload's response; until then every upload is a full one.
    @ObservationIgnored private var serverTakesPartialUploads = false
    @ObservationIgnored private let notificationSettings: @MainActor () -> (overtakes: Bool, weeklyRecap: Bool)
    @ObservationIgnored private let postNotification: @MainActor (_ id: String, _ title: String, _ subtitle: String, _ body: String) async -> Bool
    @ObservationIgnored let defaults: UserDefaults
    private static let overtakeSnapshotKey = "godusage.teams.overtakeSnapshot.v1"
    private static let menuBarRankKey = "godusage.teams.menuBarRank.v1"
    private static let quotaLogKey = "godusage.teams.quotaLog.v1"
    /// The menu-bar strip group id for the team standing (not a provider).
    static let menuBarGroupID = "team"

    /// Shows your rank and today's spend in the selected team on the menu bar. Off by default.
    var showRankInMenuBar: Bool {
        didSet {
            defaults.set(showRankInMenuBar, forKey: Self.menuBarRankKey)
            if showRankInMenuBar, let teamID = selectedTeamID {
                Task { await loadStats(teamID: teamID, range: .today, sort: .cost) }
            }
        }
    }

    private static let weeklyRecapWeekKey = "godusage.teams.weeklyRecapWeek.v1"

    init(
        api: any TeamsAPI = TeamsAPIClient(),
        sessionStore: any TeamsSessionStoring = TeamsSessionFileStore(),
        signInProvider: any AppleSignInProviding = AppleWebSignIn(),
        historySources: @escaping @MainActor () -> [TeamHistorySource],
        deviceID: @escaping @MainActor () -> String?,
        deviceName: String = Host.current().localizedName ?? ProcessInfo.processInfo.hostName,
        now: @escaping @Sendable () -> Date = { Date() },
        uploadDebounce: Duration = .seconds(5),
        minimumUploadInterval: TimeInterval = 15 * 60,
        notificationSettings: @escaping @MainActor () -> (overtakes: Bool, weeklyRecap: Bool) = { (false, false) },
        postNotification: @escaping @MainActor (String, String, String, String) async -> Bool = { _, _, _, _ in false },
        defaults: UserDefaults = .standard
    ) {
        self.notificationSettings = notificationSettings
        self.postNotification = postNotification
        self.defaults = defaults
        self.showRankInMenuBar = defaults.bool(forKey: Self.menuBarRankKey)
        self.excludedCards = Self.loadExcludedCards(from: defaults)
        self.api = api
        self.sessionStore = sessionStore
        self.signInProvider = signInProvider
        self.historySources = historySources
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.now = now
        self.uploadDebounce = uploadDebounce
        self.minimumUploadInterval = minimumUploadInterval
        do {
            session = try sessionStore.load()
        } catch {
            AppLog.error(.teams, "couldn't read the saved teams session: \(error)")
            errorMessage = String(localized: "GodUsage couldn’t read your saved teams sign-in. Sign in again.")
        }
    }

    func dismissError() {
        errorMessage = nil
    }

    // MARK: - Account

    /// Loads the account and team list. Called when a teams surface opens and at launch.
    func refresh() async {
        guard let token = session?.token else { return }
        await perform {
            async let user = api.me(token: token)
            async let teams = api.teams(token: token)
            let (loadedUser, loadedTeams) = try await (user, teams)
            setUser(loadedUser)
            self.teams = loadedTeams
            syncTimeZone()
            details = details.filter { id, _ in loadedTeams.contains { $0.id == id } }
        }
        await loadPendingInvitePreview()
        scheduleUpload()
    }

    func signIn() async {
        let result: AppleSignInResult
        do {
            result = try await signInProvider.signIn()
        } catch AppleSignInError.cancelled {
            return
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        await perform {
            let session = try await api.exchangeAppleSignIn(code: result.code, codeVerifier: result.codeVerifier)
            try saveSession(session)
            AppLog.info(.teams, "signed in to teams")
        }
        await refresh()
        scheduleUpload(force: true)
    }

    /// Removes this Mac's usage from the server, then ends the session. Other Macs on the same
    /// account keep sharing until they sign out too.
    func signOut() async {
        guard let token = session?.token else { return }
        await perform {
            if let deviceID = deviceID() {
                try await api.deleteDevice(token: token, deviceID: deviceID)
            }
            try await api.signOut(token: token)
            clearSession()
            AppLog.info(.teams, "signed out of teams")
        }
    }

    func rename(to displayName: String) async {
        guard let token = session?.token else { return }
        await perform {
            setUser(try await api.rename(token: token, displayName: displayName))
        }
    }

    /// Everything the server keeps about the account, as JSON, or nil after an error (shown).
    func exportData() async -> Data? {
        guard let token = session?.token else { return nil }
        var data: Data?
        await perform { data = try await api.exportData(token: token) }
        return data
    }

    /// Deletes the account, its usage on every Mac, and the teams it owns.
    func deleteAccount() async {
        guard let token = session?.token else { return }
        await perform {
            try await api.deleteAccount(token: token)
            clearSession()
            AppLog.info(.teams, "teams account deleted")
        }
    }

    // MARK: - Teams

    func loadTeam(_ id: String) async {
        guard let token = session?.token else { return }
        await perform { store(try await api.team(token: token, id: id)) }
    }

    @discardableResult
    func createTeam(named name: String) async -> TeamDetail? {
        guard let token = session?.token else { return nil }
        var created: TeamDetail?
        await perform {
            let team = try await api.createTeam(token: token, name: name)
            store(team)
            created = team
        }
        if created != nil { scheduleUpload(force: true) }
        return created
    }

    func renameTeam(_ id: String, to name: String) async {
        guard let token = session?.token else { return }
        await perform { store(try await api.updateTeam(token: token, id: id, name: name, publicBoard: nil, timeZone: nil)) }
    }

    func setPublicBoard(_ id: String, shared: Bool) async {
        guard let token = session?.token else { return }
        await perform { store(try await api.updateTeam(token: token, id: id, name: nil, publicBoard: shared, timeZone: nil)) }
    }

    /// Owner only. Every member's app moves its days to the new zone once it reloads the teams.
    func setTimeZone(_ id: String, to identifier: String) async {
        guard let token = session?.token else { return }
        await perform { store(try await api.updateTeam(token: token, id: id, name: nil, publicBoard: nil, timeZone: identifier)) }
    }

    func rotateInvite(_ id: String) async {
        guard let token = session?.token else { return }
        await perform { store(try await api.rotateInvite(token: token, teamID: id)) }
    }

    func removeMember(_ userID: String, from teamID: String) async {
        guard let token = session?.token else { return }
        await perform {
            try await api.removeMember(token: token, teamID: teamID, userID: userID)
            store(try await api.team(token: token, id: teamID))
        }
    }

    func setRole(_ role: TeamRole, of userID: String, in teamID: String) async {
        guard let token = session?.token else { return }
        await perform { store(try await api.setMemberRole(token: token, teamID: teamID, userID: userID, role: role)) }
    }

    /// An owner can leave themself out of the team's usage and plans, to run a team they don't use, or
    /// make a member a viewer: their usage, accounts, and plans leave the team until an owner counts them again.
    func setCountsUsage(_ counts: Bool, of userID: String, in teamID: String) async {
        guard let token = session?.token else { return }
        await perform { store(try await api.setCountsUsage(token: token, teamID: teamID, userID: userID, counts: counts)) }
    }

    func leaveTeam(_ id: String) async {
        guard let token = session?.token, let userID = user?.id else { return }
        await perform {
            try await api.removeMember(token: token, teamID: id, userID: userID)
            forget(id)
        }
    }

    func deleteTeam(_ id: String) async {
        guard let token = session?.token else { return }
        await perform {
            try await api.deleteTeam(token: token, id: id)
            forget(id)
        }
    }

    /// Reloads one leaderboard into `cachedStats`. Errors land in `statsError`; the cached value stays.
    /// `include` asks for Today's and Month to Date's spend boards in the same request.
    func loadStats(teamID: String, range: StatsRange, sort: StatsSort, endingOn: String? = nil, include: [StatsRange] = []) async {
        do {
            cachedStats[StatsKey(teamID: teamID, range: range, sort: sort, endingOn: endingOn)] =
                try await stats(for: teamID, range: range, sort: sort, endingOn: endingOn, include: include)
            statsError = nil
        } catch {
            statsError = error.localizedDescription
        }
    }

    /// The boards to ask for beside `range`/`sort` so the crown (👑) and the month-end projection
    /// load with it. Only for today's boards: a past period's extras would end on its own last day.
    static func extraBoards(range: StatsRange, sort: StatsSort, endingOn: String?) -> [StatsRange] {
        guard endingOn == nil else { return [] }
        return [StatsRange.today, .monthToDate].filter { $0 != range || sort != .cost }
    }

    /// `endingOn` picks the period's last day (a past week, month, or year); nil means today.
    /// `include` (`today`, `monthToDate`) also loads those spend boards into `cachedStats`.
    func stats(for teamID: String, range: StatsRange, sort: StatsSort, endingOn: String? = nil, include: [StatsRange] = []) async throws -> TeamStats {
        guard let token = session?.token else { throw TeamsAPIError(kind: .unauthorized, message: String(localized: "Sign in to see team stats.")) }
        let today = endingOn ?? DailyUsageAccumulator.dayKey(from: now(), calendar: .current)
        do {
            let response = try await api.stats(token: token, teamID: teamID, range: range, sort: sort, today: today, include: include)
            if let reactions = response.reactions { reactionsByTeam[teamID] = reactions }
            if let champions = response.champions { championsByTeam[teamID] = champions }
            momentumByTeam[teamID] = response.momentum ?? [:]
            for (name, stats) in response.extra ?? [:] {
                guard let extraRange = StatsRange(rawValue: name) else { continue }
                cachedStats[StatsKey(teamID: teamID, range: extraRange, sort: .cost, endingOn: endingOn)] = stats
            }
            cachedStats[StatsKey(teamID: teamID, range: range, sort: sort, endingOn: endingOn)] = response.stats
            statsPaused = response.paused ?? false
            return response.stats
        } catch let error as TeamsAPIError where error.kind == .unauthorized {
            sessionExpired()
            throw error
        }
    }

    // MARK: - Invites

    /// Takes an invite from a link the app was opened with, or one the user pasted. Returns false
    /// when the text holds no invite code.
    @discardableResult
    func receiveInvite(_ text: String) async -> Bool {
        guard let code = TeamInviteLink.code(fromText: text) else { return false }
        pendingInvite = PendingInvite(code: code)
        AppLog.info(.teams, "received a team invite")
        await loadPendingInvitePreview()
        return true
    }

    func acceptPendingInvite() async {
        guard let token = session?.token, let invite = pendingInvite else { return }
        var joined = false
        await perform {
            store(try await api.acceptInvite(token: token, code: invite.code))
            pendingInvite = nil
            joined = true
        }
        if joined { scheduleUpload(force: true) }
    }

    func dismissPendingInvite() {
        pendingInvite = nil
    }

    private func loadPendingInvitePreview() async {
        guard let token = session?.token, let invite = pendingInvite, invite.preview == nil else { return }
        await perform {
            let preview = try await api.invite(token: token, code: invite.code)
            if pendingInvite?.code == invite.code { pendingInvite?.preview = preview }
        } onNotFound: { [weak self] in
            self?.pendingInvite = nil
        }
    }

    // MARK: - Upload

    /// Debounced, so a refresh storm costs one request. Changed usage uploads right away; unchanged
    /// usage at most once per `minimumUploadInterval`, so teammates still see this Mac as synced.
    /// `force` (sign-in, joining or creating a team) always uploads.
    func scheduleUpload(force: Bool = false) {
        guard session != nil, !teams.isEmpty || force else { return }
        uploadForcePending = uploadForcePending || force
        uploadTask?.cancel()
        uploadTask = Task { [weak self, uploadDebounce] in
            try? await Task.sleep(for: uploadDebounce)
            guard !Task.isCancelled, let self else { return }
            let force = self.uploadForcePending
            self.uploadForcePending = false
            await self.uploadNow(force: force)
        }
    }

    func uploadNow(force: Bool = true) async {
        guard let token = session?.token else { return }
        guard let deviceID = deviceID() else {
            AppLog.warn(.teams, "teams upload skipped: this Mac's device identity is unresolved")
            uploadError = String(localized: "This Mac’s identity isn’t resolved yet, so its usage isn’t shared.")
            return
        }
        let sources = historySources()
        var upload = TeamUsageUpload.make(
            sources: sources,
            deviceName: deviceName,
            dayKeys: UsageHistoryWindow.dayKeys(through: now()),
            excludedCards: uploadExclusions(),
            accountKey: { Self.accountKey(for: $0, deviceID: deviceID) }
        )
        upload.quotaWindows = recordQuota(sources.flatMap(\.quotas), deviceID: deviceID)
        if !force, upload == lastUploaded, let lastUploadAt,
           now().timeIntervalSince(lastUploadAt) < minimumUploadInterval {
            return
        }
        // After the first upload, only what changed goes up: the server then rewrites a day or two
        // instead of re-reading the whole window. A forced upload resends everything.
        let canSendPartial = !force && serverTakesPartialUploads
        let body = canSendPartial ? (lastUploaded.flatMap { TeamUsageUpload.partial(from: $0, to: upload) } ?? upload) : upload
        do {
            serverTakesPartialUploads = try await api.uploadUsage(token: token, deviceID: deviceID, upload: body)
            lastUploadAt = now()
            lastUploaded = upload
            uploadError = nil
            AppLog.info(.teams, "teams usage uploaded (\(upload.providers.count) providers)")
            await checkTeamEvents()
            for hook in afterUploadHooks { await hook() }
        } catch let error as TeamsAPIError where error.kind == .unauthorized {
            sessionExpired()
        } catch {
            uploadError = error.localizedDescription
            AppLog.error(.teams, "teams usage upload failed: \(error.localizedDescription)")
        }
    }

    /// Folds this pass's quota readings into the saved log and returns it as the upload sends it.
    /// A login that names no account (see `TeamQuotaAccount`) is named by this Mac and its card.
    private func recordQuota(_ readings: [TeamQuotaReading], deviceID: String) -> [TeamUsageUpload.QuotaWindow] {
        var log = TeamQuotaLog()
        if let data = defaults.data(forKey: Self.quotaLogKey) {
            do {
                log = try JSONDecoder().decode(TeamQuotaLog.self, from: data)
            } catch {
                AppLog.error(.teams, "couldn't read the saved quota log, starting a new one: \(error)")
            }
        }
        log.record(readings, perDeviceKey: { reading in
            TeamAccountKey.make(provider: reading.provider, accountID: Self.localAccountID(cardID: reading.cardID, deviceID: deviceID))
        }, now: now(), recordedClaims: ResetClaimLedger.claims(defaults: defaults, now: now()))
        do {
            defaults.set(try JSONEncoder().encode(log), forKey: Self.quotaLogKey)
        } catch {
            AppLog.error(.teams, "couldn't save the quota log: \(error)")
        }
        return log.wire
    }

    // MARK: - Team notifications

    @ObservationIgnored private var eventsCheck: Task<Void, Never>?

    /// Overtake alerts and the weekly recap. Runs after each upload, so after a refresh that changed
    /// usage or at least every 15 minutes, and only while one of the two is turned on. Checks run one
    /// at a time: two at once would read the same baseline and send the same alert twice.
    func checkTeamEvents() async {
        let previous = eventsCheck
        let check = Task { @MainActor in
            await previous?.value
            await runTeamEventsCheck()
        }
        eventsCheck = check
        await check.value
    }

    private func runTeamEventsCheck() async {
        let settings = notificationSettings()
        guard let me = user?.id, !teams.isEmpty else { return }
        if wantsTodayStanding {
            await loadTodayStanding()
        }
        if settings.overtakes {
            await checkOvertakes(me: me)
        } else {
            // A stale baseline would alert about old moves when the setting is turned back on.
            defaults.removeObject(forKey: Self.overtakeSnapshotKey)
        }
        if settings.weeklyRecap {
            await sendWeeklyRecapIfDue(me: me)
        }
    }

    private func checkOvertakes(me: String) async {
        var snapshots = (defaults.dictionary(forKey: Self.overtakeSnapshotKey) as? [String: [String]]) ?? [:]
        for team in teams {
            let range = TeamEvents.overtakeRange, sort = TeamEvents.overtakeSort
            guard let stats = try? await stats(for: team.id, range: range, sort: sort) else { continue }
            cachedStats[StatsKey(teamID: team.id, range: range, sort: sort)] = stats
            let overtakers = TeamEvents.newOvertakers(previousAbove: snapshots[team.id].map(Set.init), stats: stats, me: me)
            if !overtakers.isEmpty {
                let message = TeamEvents.overtakeMessage(overtakers, team: team.name)
                _ = await postNotification("team-overtake", message.title, team.name, message.body)
            }
            snapshots[team.id] = Array(TeamEvents.membersAbove(me, in: stats))
        }
        defaults.set(snapshots, forKey: Self.overtakeSnapshotKey)
    }

    private func sendWeeklyRecapIfDue(me: String) async {
        guard let due = TeamEvents.weeklyRecapDue(now: now(), lastSentWeek: defaults.string(forKey: Self.weeklyRecapWeekKey)) else { return }
        var delivered = false
        for team in teams {
            guard let stats = try? await stats(for: team.id, range: .week, sort: .cost, endingOn: due.endDay),
                  let message = TeamEvents.weeklyRecapMessage(stats: stats, team: team.name, me: me)
            else { continue }
            if await postNotification("team-weekly-recap", message.title, String(localized: "Week ending \(TeamsFormat.dayLabel(due.endDay))"), message.body) {
                delivered = true
            }
        }
        // Retried on the next check when nothing could be delivered (no permission yet, offline).
        if delivered { defaults.set(due.week, forKey: Self.weeklyRecapWeekKey) }
    }

    // MARK: - Helpers

    private func perform(_ operation: () async throws -> Void, onNotFound: (() -> Void)? = nil) async {
        isBusy = true
        defer { isBusy = false }
        do {
            try await operation()
            errorMessage = nil
        } catch let error as TeamsAPIError where error.kind == .unauthorized {
            sessionExpired()
        } catch let error as TeamsAPIError where error.kind == .notFound && onNotFound != nil {
            onNotFound?()
            errorMessage = error.message
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func store(_ team: TeamDetail) {
        details[team.id] = team
        if let index = teams.firstIndex(where: { $0.id == team.id }) {
            var summary = team.summary(for: user?.id)
            summary.joinedAt = summary.joinedAt ?? teams[index].joinedAt
            teams[index] = summary
        } else {
            teams.append(team.summary(for: user?.id))
            teams.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        syncTimeZone()
    }

    private func forget(_ teamID: String) {
        details[teamID] = nil
        teams.removeAll { $0.id == teamID }
        syncTimeZone()
    }

    /// Moves the app's days to the zone of the first-joined team (see `AppTimeZone`), and tells the
    /// app when it changed so it recounts and re-shares them.
    private func syncTimeZone() {
        let identifier = session == nil ? nil : AppTimeZone.teamZoneIdentifier(for: teams)
        guard AppTimeZone.adopt(identifier, defaults: defaults) else { return }
        onTimeZoneChange?()
    }

    private func setUser(_ user: TeamsUser) {
        guard var session, session.user != user else { return }
        session.user = user
        do { try saveSession(session) } catch {
            AppLog.error(.teams, "couldn't save the teams session: \(error)")
        }
    }

    private func saveSession(_ session: TeamsSession) throws {
        do {
            try sessionStore.save(session)
        } catch {
            AppLog.error(.teams, "couldn't save the teams session: \(error)")
            throw TeamsAPIError(kind: .server, message: String(localized: "GodUsage couldn’t save your sign-in on this Mac."))
        }
        self.session = session
    }

    private func clearSession() {
        uploadTask?.cancel()
        session = nil
        teams = []
        details = [:]
        syncTimeZone()
        uploadForcePending = false
        lastUploadAt = nil
        lastUploaded = nil
        uploadError = nil
        cachedStats = [:]
        reactionsByTeam = [:]
        championsByTeam = [:]
        momentumByTeam = [:]
        statsError = nil
        do { try sessionStore.save(nil) } catch {
            AppLog.error(.teams, "couldn't remove the saved teams session: \(error)")
        }
    }

    private func sessionExpired() {
        AppLog.warn(.teams, "teams session is no longer valid; signed out")
        clearSession()
        errorMessage = String(localized: "Your teams sign-in ended. Sign in again.")
    }
}
