import Foundation

/// A teams backend failure with a message that is safe to show as-is.
struct TeamsAPIError: Error, LocalizedError, Equatable {
    enum Kind: Equatable {
        /// The session is gone (expired, signed out elsewhere, account deleted). Sign in again.
        case unauthorized
        case notFound
        case conflict
        case invalidRequest
        case server
        case network
    }

    var kind: Kind
    var message: String

    var errorDescription: String? { message }
}

protocol TeamsAPI: Sendable {
    /// Trades the web sign-in's one-time code (and its PKCE verifier) for a session.
    func exchangeAppleSignIn(code: String, codeVerifier: String) async throws -> TeamsSession
    func signOut(token: String) async throws
    func me(token: String) async throws -> TeamsUser
    func rename(token: String, displayName: String) async throws -> TeamsUser
    func deleteAccount(token: String) async throws
    /// Everything the server keeps about the account, as JSON.
    func exportData(token: String) async throws -> Data
    func teams(token: String) async throws -> [TeamSummary]
    func team(token: String, id: String) async throws -> TeamDetail
    func createTeam(token: String, name: String) async throws -> TeamDetail
    func updateTeam(token: String, id: String, name: String?, publicBoard: Bool?, timeZone: String?) async throws -> TeamDetail
    func deleteTeam(token: String, id: String) async throws
    func rotateInvite(token: String, teamID: String) async throws -> TeamDetail
    func removeMember(token: String, teamID: String, userID: String) async throws
    func setMemberRole(token: String, teamID: String, userID: String, role: TeamRole) async throws -> TeamDetail
    /// Whether the signed-in owner (`userID`) counts toward the team's usage and plans.
    func setCountsUsage(token: String, teamID: String, userID: String, counts: Bool) async throws -> TeamDetail
    func invite(token: String, code: String) async throws -> InvitePreview
    func acceptInvite(token: String, code: String) async throws -> TeamDetail
    /// `include` (`today`, `monthToDate`) adds those spend boards to the response's `extra`.
    func stats(token: String, teamID: String, range: StatsRange, sort: StatsSort, today: String, include: [StatsRange]) async throws -> TeamStatsResponse
    /// Returns whether the server takes partial uploads (older servers would read one as a full
    /// window and drop the days it leaves out).
    func uploadUsage(token: String, deviceID: String, upload: TeamUsageUpload) async throws -> Bool
    func setReaction(token: String, teamID: String, userID: String, reaction: TeamReaction, on: Bool) async throws -> TeamReactions
    func challenges(token: String, teamID: String, today: String) async throws -> [TeamChallenge]
    func createChallenge(token: String, teamID: String, kind: ChallengeKind, days: Int, today: String) async throws -> TeamChallenge
    func deleteChallenge(token: String, teamID: String, challengeID: String) async throws
    func deleteDevice(token: String, deviceID: String) async throws
    func plans(token: String, teamID: String, today: String) async throws -> TeamPlansReport
    func savePlans(token: String, teamID: String, plans: [TeamPlan], workingDays: [Int]?, today: String) async throws -> TeamPlansReport
    /// Hides one account from a plan's quota figures, or shows it again. Owners only.
    func setPlanAccountHidden(token: String, teamID: String, planID: String, account: String, hidden: Bool, today: String) async throws -> TeamPlansReport
    /// Marks a claimed reset the Macs inferred as not a reset for the team, or counts it again. Owners only.
    func setPlanClaimDismissed(token: String, teamID: String, claim: TeamPlanClaimRef, dismissed: Bool, today: String) async throws -> TeamPlansReport
    /// The plans' last `weeks` calendar weeks of quota use.
    func planHistory(token: String, teamID: String, today: String, weeks: Int) async throws -> TeamPlanHistory
    /// The Claude and Codex plans' share of the weekly limit used against their API value: the last
    /// `days` days, `weeks` weekly windows and `cycles` billing cycles.
    func planUsageReport(token: String, teamID: String, today: String, days: Int, weeks: Int, cycles: Int) async throws -> TeamPlanUsageReport
    func schedules(token: String, teamID: String) async throws -> TeamSchedules
    func saveSchedule(token: String, teamID: String, userID: String, schedule: TeamSchedule?) async throws
    /// A one-time code the iPhone app trades for a session of this account (shown as a QR code).
    func createPairingCode(token: String) async throws -> PairingCode
    func linkedDevices(token: String) async throws -> [LinkedDevice]
    func unlinkDevice(token: String, id: String) async throws
    /// Asks whether to read Claude usage live for an account, reporting the last read (see `ClaudeUsageSync`).
    func claudeUsageSync(token: String, body: ClaudeUsageSyncRequest) async throws -> ClaudeSyncAnswer
}

extension TeamsAPI {
    /// Fakes that don't sync throw, so the Claude card reads Anthropic directly.
    func claudeUsageSync(token: String, body: ClaudeUsageSyncRequest) async throws -> ClaudeSyncAnswer {
        throw ClaudeUsageSyncError.unavailable("this teams API can't sync Claude usage")
    }
}

/// The teams backend over HTTPS. Dev builds (`….dev` bundle id) talk to the dev server, which has
/// its own database and accepts only dev-build sign-ins, so testing never touches real teams.
/// Apps before 1.1.0 call the old `*.federico-c80.workers.dev` hosts, which proxy to the same servers.
struct TeamsAPIClient: TeamsAPI {
    static let productionBaseURL = URL(string: "https://api.godusage.com")!
    static let developmentBaseURL = URL(string: "https://api-dev.godusage.com")!
    /// `defaults write <bundle id> godusage.teams.apiBaseURL http://127.0.0.1:8787` points a build at
    /// a local server (`docker compose` in `backend/`).
    static let baseURLOverrideKey = "godusage.teams.apiBaseURL"

    static func defaultBaseURL(bundleIdentifier: String? = Bundle.main.bundleIdentifier, defaults: UserDefaults = .standard) -> URL {
        if let override = defaults.string(forKey: baseURLOverrideKey), let url = URL(string: override), url.scheme != nil {
            return url
        }
        return AppChannel.isDev(bundleIdentifier: bundleIdentifier) ? developmentBaseURL : productionBaseURL
    }

    let baseURL: URL
    let http: any HTTPClient

    init(baseURL: URL = TeamsAPIClient.defaultBaseURL(), http: any HTTPClient = URLSessionHTTPClient()) {
        self.baseURL = baseURL
        self.http = http
    }

    func exchangeAppleSignIn(code: String, codeVerifier: String) async throws -> TeamsSession {
        struct Body: Encodable { var code: String; var codeVerifier: String }
        return try await send("POST", "/v1/auth/apple/exchange", body: Body(code: code, codeVerifier: codeVerifier))
    }

    func signOut(token: String) async throws {
        try await sendEmpty("POST", "/v1/auth/logout", token: token)
    }

    func me(token: String) async throws -> TeamsUser {
        let response: UserEnvelope = try await send("GET", "/v1/me", token: token)
        return response.user
    }

    func rename(token: String, displayName: String) async throws -> TeamsUser {
        struct Body: Encodable { var displayName: String }
        let response: UserEnvelope = try await send("PATCH", "/v1/me", token: token, body: Body(displayName: displayName))
        return response.user
    }

    func deleteAccount(token: String) async throws {
        try await sendEmpty("DELETE", "/v1/me", token: token)
    }

    func exportData(token: String) async throws -> Data {
        try await perform("GET", "/v1/me/export", token: token, body: NoBody?.none).body
    }

    /// The service's privacy policy and terms, linked from the sign-in.
    var privacyURL: URL { baseURL.appendingPathComponent("privacy") }
    var termsURL: URL { baseURL.appendingPathComponent("terms") }

    func teams(token: String) async throws -> [TeamSummary] {
        struct Envelope: Decodable { var teams: [TeamSummary] }
        let response: Envelope = try await send("GET", "/v1/teams", token: token)
        return response.teams
    }

    func team(token: String, id: String) async throws -> TeamDetail {
        let response: TeamEnvelope = try await send("GET", "/v1/teams/\(escaped(id))", token: token)
        return response.team
    }

    func createTeam(token: String, name: String) async throws -> TeamDetail {
        struct Body: Encodable { var name: String }
        let response: TeamEnvelope = try await send("POST", "/v1/teams", token: token, body: Body(name: name))
        return response.team
    }

    func updateTeam(token: String, id: String, name: String?, publicBoard: Bool?, timeZone: String?) async throws -> TeamDetail {
        struct Body: Encodable { var name: String?; var publicBoard: Bool?; var timeZone: String? }
        let response: TeamEnvelope = try await send(
            "PATCH", "/v1/teams/\(escaped(id))", token: token, body: Body(name: name, publicBoard: publicBoard, timeZone: timeZone)
        )
        return response.team
    }

    func deleteTeam(token: String, id: String) async throws {
        try await sendEmpty("DELETE", "/v1/teams/\(escaped(id))", token: token)
    }

    func rotateInvite(token: String, teamID: String) async throws -> TeamDetail {
        let response: TeamEnvelope = try await send("POST", "/v1/teams/\(escaped(teamID))/invite", token: token)
        return response.team
    }

    func removeMember(token: String, teamID: String, userID: String) async throws {
        try await sendEmpty("DELETE", "/v1/teams/\(escaped(teamID))/members/\(escaped(userID))", token: token)
    }

    func setMemberRole(token: String, teamID: String, userID: String, role: TeamRole) async throws -> TeamDetail {
        struct Body: Encodable { var role: TeamRole }
        let response: TeamEnvelope = try await send(
            "PATCH", "/v1/teams/\(escaped(teamID))/members/\(escaped(userID))", token: token, body: Body(role: role)
        )
        return response.team
    }

    func setCountsUsage(token: String, teamID: String, userID: String, counts: Bool) async throws -> TeamDetail {
        struct Body: Encodable { var countsUsage: Bool }
        let response: TeamEnvelope = try await send(
            "PATCH", "/v1/teams/\(escaped(teamID))/members/\(escaped(userID))", token: token, body: Body(countsUsage: counts)
        )
        return response.team
    }

    func invite(token: String, code: String) async throws -> InvitePreview {
        try await send("GET", "/v1/invites/\(escaped(code))", token: token)
    }

    func acceptInvite(token: String, code: String) async throws -> TeamDetail {
        let response: TeamEnvelope = try await send("POST", "/v1/invites/\(escaped(code))/accept", token: token)
        return response.team
    }

    func stats(token: String, teamID: String, range: StatsRange, sort: StatsSort, today: String, include: [StatsRange]) async throws -> TeamStatsResponse {
        var query = "range=\(range.rawValue)&sort=\(sort.rawValue)&today=\(escaped(today))"
        if !include.isEmpty { query += "&include=\(include.map(\.rawValue).joined(separator: ","))" }
        return try await send("GET", "/v1/teams/\(escaped(teamID))/stats?\(query)", token: token)
    }

    func uploadUsage(token: String, deviceID: String, upload: TeamUsageUpload) async throws -> Bool {
        struct Envelope: Decodable { var partialUploads: Bool? }
        let response: Envelope = try await send("PUT", "/v1/devices/\(escaped(deviceID))/usage", token: token, body: upload)
        return response.partialUploads ?? false
    }

    func setReaction(token: String, teamID: String, userID: String, reaction: TeamReaction, on: Bool) async throws -> TeamReactions {
        struct Envelope: Decodable { var week: String; var reactions: [String: MemberReactions] }
        let path = "/v1/teams/\(escaped(teamID))/members/\(escaped(userID))/reactions/\(reaction.rawValue)"
        let response: Envelope = try await send(on ? "PUT" : "DELETE", path, token: token)
        return TeamReactions(week: response.week, byMember: response.reactions)
    }

    func challenges(token: String, teamID: String, today: String) async throws -> [TeamChallenge] {
        struct Envelope: Decodable { var challenges: [TeamChallenge] }
        let response: Envelope = try await send("GET", "/v1/teams/\(escaped(teamID))/challenges?today=\(escaped(today))", token: token)
        return response.challenges
    }

    func createChallenge(token: String, teamID: String, kind: ChallengeKind, days: Int, today: String) async throws -> TeamChallenge {
        struct Body: Encodable { var kind: ChallengeKind; var days: Int; var today: String }
        struct Envelope: Decodable { var challenge: TeamChallenge }
        let response: Envelope = try await send(
            "POST", "/v1/teams/\(escaped(teamID))/challenges", token: token, body: Body(kind: kind, days: days, today: today)
        )
        return response.challenge
    }

    func deleteChallenge(token: String, teamID: String, challengeID: String) async throws {
        try await sendEmpty("DELETE", "/v1/teams/\(escaped(teamID))/challenges/\(escaped(challengeID))", token: token)
    }

    func deleteDevice(token: String, deviceID: String) async throws {
        do {
            try await sendEmpty("DELETE", "/v1/devices/\(escaped(deviceID))", token: token)
        } catch let error as TeamsAPIError where error.kind == .notFound {
            // This Mac never uploaded, so there is nothing to remove.
        }
    }

    /// Live Pace needs your time zone: today runs midnight to midnight in it.
    private var timeZoneQuery: String { "&tz=\(escaped(AppTimeZone.zone.identifier))" }

    func plans(token: String, teamID: String, today: String) async throws -> TeamPlansReport {
        try await send("GET", "/v1/teams/\(escaped(teamID))/plans?today=\(escaped(today))\(timeZoneQuery)", token: token)
    }

    func savePlans(token: String, teamID: String, plans: [TeamPlan], workingDays: [Int]?, today: String) async throws -> TeamPlansReport {
        /// `workingDays` is left out when nil, so the server keeps them.
        struct Body: Encodable {
            var plans: [TeamPlan]
            var workingDays: [Int]?
        }
        let body = Body(plans: plans, workingDays: workingDays)
        return try await send("PUT", "/v1/teams/\(escaped(teamID))/plans?today=\(escaped(today))\(timeZoneQuery)", token: token, body: body)
    }

    func setPlanAccountHidden(token: String, teamID: String, planID: String, account: String, hidden: Bool, today: String) async throws -> TeamPlansReport {
        struct Body: Encodable {
            var account: String
            var hidden: Bool
        }
        let path = "/v1/teams/\(escaped(teamID))/plans/\(escaped(planID))/hidden-accounts?today=\(escaped(today))\(timeZoneQuery)"
        return try await send("PUT", path, token: token, body: Body(account: account, hidden: hidden))
    }

    func setPlanClaimDismissed(token: String, teamID: String, claim: TeamPlanClaimRef, dismissed: Bool, today: String) async throws -> TeamPlansReport {
        struct Body: Encodable {
            var provider: String
            var account: String
            var windowEndsAt: String
            var at: String
            var dismissed: Bool
        }
        let body = Body(provider: claim.provider, account: claim.account, windowEndsAt: claim.windowEndsAt, at: claim.at, dismissed: dismissed)
        return try await send("PUT", "/v1/teams/\(escaped(teamID))/plans/claim-dismissals?today=\(escaped(today))\(timeZoneQuery)", token: token, body: body)
    }

    func schedules(token: String, teamID: String) async throws -> TeamSchedules {
        try await send("GET", "/v1/teams/\(escaped(teamID))/schedules", token: token)
    }

    func saveSchedule(token: String, teamID: String, userID: String, schedule: TeamSchedule?) async throws {
        /// Null resets the member to the team default, so it is always sent.
        struct Body: Encodable {
            var schedule: TeamSchedule?
            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(schedule, forKey: .schedule)
            }
            enum CodingKeys: String, CodingKey { case schedule }
        }
        try await sendEmpty(
            "PUT", "/v1/teams/\(escaped(teamID))/members/\(escaped(userID))/schedule", token: token, body: Body(schedule: schedule)
        )
    }

    func planHistory(token: String, teamID: String, today: String, weeks: Int) async throws -> TeamPlanHistory {
        try await send("GET", "/v1/teams/\(escaped(teamID))/plans/history?today=\(escaped(today))&weeks=\(weeks)", token: token)
    }

    func planUsageReport(token: String, teamID: String, today: String, days: Int, weeks: Int, cycles: Int) async throws -> TeamPlanUsageReport {
        try await send(
            "GET", "/v1/teams/\(escaped(teamID))/plans/usage-report?today=\(escaped(today))&days=\(days)&weeks=\(weeks)&cycles=\(cycles)", token: token
        )
    }

    func createPairingCode(token: String) async throws -> PairingCode {
        try await send("POST", "/v1/auth/pairing", token: token)
    }

    func linkedDevices(token: String) async throws -> [LinkedDevice] {
        struct Envelope: Decodable { var devices: [LinkedDevice] }
        let response: Envelope = try await send("GET", "/v1/me/linked-devices", token: token)
        return response.devices
    }

    func unlinkDevice(token: String, id: String) async throws {
        try await sendEmpty("DELETE", "/v1/me/linked-devices/\(escaped(id))", token: token)
    }

    /// Readings carry ISO 8601 times, so this call uses the reading's own JSON coders.
    func claudeUsageSync(token: String, body: ClaudeUsageSyncRequest) async throws -> ClaudeSyncAnswer {
        try await send(
            "POST", "/v1/claude-usage/sync", token: token, body: body,
            encoder: ClaudeUsageReading.encoder, decoder: ClaudeUsageReading.decoder
        )
    }

    // MARK: - Transport

    private struct UserEnvelope: Decodable { var user: TeamsUser }
    private struct TeamEnvelope: Decodable { var team: TeamDetail }
    private struct NoBody: Encodable {}
    private struct ErrorEnvelope: Decodable {
        struct Detail: Decodable { var code: String; var message: String }
        var error: Detail
    }

    private func escaped(_ component: String) -> String {
        component.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?&=#"))) ?? component
    }

    private func send<Response: Decodable>(
        _ method: String, _ path: String, token: String? = nil, body: (some Encodable)? = NoBody?.none,
        encoder: JSONEncoder = JSONEncoder(), decoder: JSONDecoder = JSONDecoder()
    ) async throws -> Response {
        let response = try await perform(method, path, token: token, body: body, encoder: encoder)
        do {
            return try decoder.decode(Response.self, from: response.body)
        } catch {
            AppLog.error(.teams, "\(method) \(pathWithoutQuery(path)) returned an unreadable response: \(error)")
            throw TeamsAPIError(kind: .server, message: String(localized: "The teams server sent a response GodUsage couldn’t read. Update GodUsage and try again."))
        }
    }

    private func sendEmpty(_ method: String, _ path: String, token: String? = nil, body: (some Encodable)? = NoBody?.none) async throws {
        _ = try await perform(method, path, token: token, body: body)
    }

    private func perform(
        _ method: String, _ path: String, token: String?, body: (some Encodable)?, encoder: JSONEncoder = JSONEncoder()
    ) async throws -> HTTPResponse {
        guard let url = URL(string: path, relativeTo: baseURL) else {
            throw TeamsAPIError(kind: .invalidRequest, message: String(localized: "Invalid teams request."))
        }
        var headers = ["accept": "application/json"]
        if let token { headers["authorization"] = "Bearer \(token)" }
        var data: Data?
        if let body {
            headers["content-type"] = "application/json"
            data = try encoder.encode(body)
        }

        let response: HTTPResponse
        do {
            response = try await http.send(HTTPRequest(method: method, url: url, headers: headers, body: data, timeout: 20))
        } catch {
            AppLog.warn(.teams, "\(method) \(pathWithoutQuery(path)) failed: \(error.localizedDescription)")
            throw TeamsAPIError(kind: .network, message: String(localized: "Couldn’t reach the teams server. Check your connection and try again."))
        }
        guard (200..<300).contains(response.statusCode) else {
            throw Self.error(from: response, method: method, path: pathWithoutQuery(path))
        }
        return response
    }

    private static func error(from response: HTTPResponse, method: String, path: String) -> TeamsAPIError {
        let message = (try? JSONDecoder().decode(ErrorEnvelope.self, from: response.body))?.error.message
        AppLog.warn(.teams, "\(method) \(path) -> \(response.statusCode)")
        let kind: TeamsAPIError.Kind = switch response.statusCode {
        case 401: .unauthorized
        case 404: .notFound
        case 409: .conflict
        case 400, 403, 405, 413: .invalidRequest
        default: .server
        }
        let fallback = kind == .server
            ? String(localized: "The teams server had a problem (HTTP \(response.statusCode)). Try again later.")
            : String(localized: "The teams request failed (HTTP \(response.statusCode)).")
        return TeamsAPIError(kind: kind, message: message ?? fallback)
    }

    private func pathWithoutQuery(_ path: String) -> String {
        String(path.split(separator: "?", maxSplits: 1).first ?? Substring(path))
    }
}
