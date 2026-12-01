import Foundation

/// Claude usage sync: teammates on one Claude account share its usage readings through the teams
/// backend (`POST /v1/claude-usage/sync`), so only one Mac per account asks Anthropic about every 15
/// minutes. Anthropic rate-limits its usage endpoint per account, and up to six people may share one.
///
/// Before a live read, each Mac asks the server, which answers `use` (here is a fresh reading), `wait`
/// (another Mac is fetching, or the account is rate-limited) or `fetch` (this Mac reads Anthropic now).
/// After a fetch the Mac reports what Anthropic returned. The server's validation
/// (`backend/src/claudeUsageSync.ts`) is the contract for every type here.
enum ClaudeUsageSyncIntent: String, Codable, Sendable {
    /// A scheduled refresh: a fresh shared reading or another Mac's fetch is enough.
    case auto
    /// A click on refresh: reads live unless the account is blocked.
    case manual
    /// The refresh after a reset claim: reads live and re-checks the reset grants.
    case afterClaim
}

/// Anthropic's reset-grant block (`cedar_ember`), in Anthropic's own shape, so a shared block goes
/// through the same `ClaudeResetGrantStatus.parse` as one read live. `ends_at` is always ISO 8601.
struct ClaudeSharedGrantStatus: Codable, Equatable, Sendable {
    struct Grant: Codable, Equatable, Sendable {
        var id: String
        var resetsLeft: Int
        var endsAt: String?
        var clears: [String]

        private enum CodingKeys: String, CodingKey {
            case id, clears
            case resetsLeft = "resets_left"
            case endsAt = "ends_at"
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(resetsLeft, forKey: .resetsLeft)
            try container.encode(endsAt, forKey: .endsAt)
            try container.encode(clears, forKey: .clears)
        }
    }

    var eligible: Bool
    var grants: [Grant]
    var nextGrantID: String?

    private enum CodingKeys: String, CodingKey {
        case eligible, grants
        case nextGrantID = "next_grant_id"
    }

    init(_ status: ClaudeResetGrantStatus) {
        eligible = status.eligible
        grants = status.grants.map {
            Grant(id: $0.id, resetsLeft: $0.resetsLeft, endsAt: $0.endsAt.map(GodUsageISO8601.string(from:)), clears: $0.clears)
        }
        nextGrantID = status.nextGrantID
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(eligible, forKey: .eligible)
        try container.encode(grants, forKey: .grants)
        try container.encode(nextGrantID, forKey: .nextGrantID)
    }

    /// The typed status, read exactly like a live `cedar_ember` block.
    var status: ClaudeResetGrantStatus? {
        let object: [String: Any] = [
            "eligible": eligible,
            "next_grant_id": nextGrantID as Any,
            "grants": grants.map { grant -> [String: Any] in
                ["id": grant.id, "resets_left": grant.resetsLeft, "ends_at": grant.endsAt as Any, "clears": grant.clears]
            }
        ]
        return ClaudeResetGrantStatus.parse(object)
    }
}

/// What this Mac's last call to Anthropic returned.
struct ClaudeUsageSyncReport: Encodable, Equatable, Sendable {
    enum Outcome: String, Encodable, Sendable { case ok, rateLimited, failed }

    /// `checked` false (or the whole value nil) when this Mac didn't read the reset grants; `status`
    /// nil when it did and the account is outside the program.
    struct Grants: Encodable, Equatable, Sendable {
        var checked: Bool
        var status: ClaudeSharedGrantStatus?

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(checked, forKey: .checked)
            try container.encode(status, forKey: .status)
        }

        private enum CodingKeys: String, CodingKey { case checked, status }
    }

    var outcome: Outcome
    var reading: ClaudeUsageReading?
    var grants: Grants?
    var retryAfterSeconds: Int?
    /// When the call to Anthropic was made, so a report sent late can be aged or dropped. Not sent.
    var madeAt: Date
    /// How long before sending Anthropic answered (0–600): 0 for a report sent right away, the time
    /// waited for a pending one. The server dates the reading and any block from it.
    var ageSeconds = 0

    private enum CodingKeys: String, CodingKey { case outcome, reading, grants, retryAfterSeconds, ageSeconds }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(outcome, forKey: .outcome)
        try container.encode(reading, forKey: .reading)
        try container.encode(grants, forKey: .grants)
        try container.encode(retryAfterSeconds, forKey: .retryAfterSeconds)
        try container.encode(ageSeconds, forKey: .ageSeconds)
    }
}

// MARK: - What the server accepts

/// The server refuses a whole report over one value it can't take (`parseReading` / `parseGrantStatus`
/// in `backend/src/claudeUsageSync.ts`), so a report is brought inside those limits first, and any change
/// is logged.
extension ClaudeUsageSyncReport {
    static let maxWindows = 8
    static let percentRange: ClosedRange<Double> = 0...1000
    static let maxCents = 1_000_000_000
    private static let windowKeyPatterns = ["^[a-z0-9_]{1,40}$", "^weekly_scoped:[A-Za-z0-9 ._-]{1,40}$"]

    /// The reading as the server takes it: unknown keys, repeats and non-finite percents dropped,
    /// percents clamped to 0–1000, reset times outside an hour ago to 8 days ahead left out, at most 8
    /// windows, and extra usage left out when its cents are out of range.
    static func shareable(_ reading: ClaudeUsageReading, now: Date) -> ClaudeUsageReading {
        var changes: [String] = []
        var seen = Set<String>()
        var windows: [ClaudeUsageReading.Window] = []
        for var window in reading.windows {
            guard windowKeyPatterns.contains(where: { window.key.range(of: $0, options: .regularExpression) != nil }),
                  !seen.contains(window.key), window.percent.isFinite
            else {
                changes.append("dropped window \(window.key)")
                continue
            }
            seen.insert(window.key)
            let clamped = min(max(window.percent, percentRange.lowerBound), percentRange.upperBound)
            if clamped != window.percent {
                changes.append("clamped \(window.key) from \(window.percent)")
                window.percent = clamped
            }
            if let resetsAt = window.resetsAt,
               resetsAt < now.addingTimeInterval(-3600) || resetsAt > now.addingTimeInterval(8 * 86_400)
            {
                changes.append("left out \(window.key)'s reset time")
                window.resetsAt = nil
            }
            windows.append(window)
        }
        if windows.count > maxWindows {
            changes.append("kept the first \(maxWindows) of \(windows.count) windows")
            windows = Array(windows.prefix(maxWindows))
        }
        var extraUsage = reading.extraUsage
        if let extra = extraUsage {
            let cents = (0...maxCents)
            if !cents.contains(extra.usedCents) || !(extra.monthlyLimitCents.map(cents.contains) ?? true) {
                changes.append("left out extra usage")
                extraUsage = nil
            }
        }
        if !changes.isEmpty {
            AppLog.warn(LogTag.plugin("claude"), "team usage sync: fitted the reading to the server's limits (\(changes.joined(separator: ", ")))")
        }
        return ClaudeUsageReading(windows: windows, extraUsage: extraUsage)
    }

    /// The grants part of a report for a check that answered `status`, or nil (not shared, logged) when
    /// the block holds something the server refuses. Changing a grant could make a teammate claim the
    /// wrong one, so a block that doesn't fit is never altered.
    static func shareable(_ status: ClaudeResetGrantStatus?, now: Date) -> Grants? {
        guard let status else { return Grants(checked: true, status: nil) }
        let latestEnd = now.addingTimeInterval(400 * 86_400)
        let fits = status.grants.count <= 20
            && (status.nextGrantID?.utf16.count ?? 0) <= 128
            && status.grants.allSatisfy { grant in
                (1...128).contains(grant.id.utf16.count)
                    && (0...1000).contains(grant.resetsLeft)
                    && (grant.endsAt.map { $0 <= latestEnd } ?? true)
                    && grant.clears.count <= 8
                    && grant.clears.allSatisfy { $0.utf16.count <= 40 }
            }
        guard fits else {
            AppLog.warn(LogTag.plugin("claude"), "team usage sync: the reset grants don't fit the server's limits; not sharing them")
            return nil
        }
        return Grants(checked: true, status: ClaudeSharedGrantStatus(status))
    }
}

/// The request body. `account` is the `TeamQuotaAccount.claude` fingerprint.
struct ClaudeUsageSyncRequest: Encodable, Sendable {
    var deviceID: String
    var account: String
    var intent: ClaudeUsageSyncIntent
    var report: ClaudeUsageSyncReport?

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(deviceID, forKey: .deviceID)
        try container.encode(account, forKey: .account)
        try container.encode(intent, forKey: .intent)
        try container.encode(report, forKey: .report)
    }

    private enum CodingKeys: String, CodingKey { case deviceID, account, intent, report }
}

/// The server's answer. Every time is the server's clock: see `ClaudeSyncClock`.
struct ClaudeSyncAnswer: Decodable, Equatable, Sendable {
    enum Action: String, Decodable, Sendable { case use, wait, fetch }

    var serverNow: Date
    var action: Action
    /// The newest reading this Mac may see, and when (server time) it was reported.
    var reading: ClaudeUsageReading?
    var observedAt: Date?
    var grants: ClaudeSharedGrantStatus?
    var grantsCheckedAt: Date?
    /// The account is rate-limited until then, for every Mac.
    var blockedUntil: Date?
    var retryAt: Date?
    /// Read the reset grants along with this fetch (replaces the local hourly check while sync works).
    var checkGrants: Bool
}

/// Converts server times to this Mac's clock: `local = server + (localNow − serverNow)`, taken when
/// the answer arrived, so a Mac whose clock is off still waits the right length of time.
struct ClaudeSyncClock: Sendable {
    var offset: TimeInterval

    init(serverNow: Date, localNow: Date) {
        offset = localNow.timeIntervalSince(serverNow)
    }

    func local(_ server: Date?) -> Date? {
        server.map { $0.addingTimeInterval(offset) }
    }
}

enum ClaudeUsageSyncError: Error, Equatable, LocalizedError {
    /// Sync can't run right now (signed out of Teams, no durable device id, …). The reason is logged.
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason): reason
        }
    }
}

/// The seam `ClaudeProvider` asks before reading Claude usage live. Throws when sync can't be used;
/// the provider then reads Anthropic directly, as before sync existed.
@MainActor
protocol ClaudeUsageSharing: AnyObject {
    func sync(account: String, intent: ClaudeUsageSyncIntent, report: ClaudeUsageSyncReport?) async throws -> ClaudeSyncAnswer
}

/// The app's `ClaudeUsageSharing`. Created before the providers and bound to the Teams session once
/// `TeamsStore` exists. Always on: any Mac signed in to Teams shares (the server decides with whom).
@MainActor
final class ClaudeUsageSyncCoordinator: ClaudeUsageSharing {
    private let api: any TeamsAPI
    private var token: (@MainActor () -> String?)?
    private var deviceID: (@MainActor () -> String?)?

    init(api: any TeamsAPI = TeamsAPIClient()) {
        self.api = api
    }

    func bind(token: @escaping @MainActor () -> String?, deviceID: @escaping @MainActor () -> String?) {
        self.token = token
        self.deviceID = deviceID
    }

    func sync(account: String, intent: ClaudeUsageSyncIntent, report: ClaudeUsageSyncReport?) async throws -> ClaudeSyncAnswer {
        guard let token, let deviceID else { throw ClaudeUsageSyncError.unavailable("teams not ready yet") }
        guard let session = token() else { throw ClaudeUsageSyncError.unavailable("not signed in to Teams") }
        guard let device = deviceID() else { throw ClaudeUsageSyncError.unavailable("this Mac has no durable device id") }
        let request = ClaudeUsageSyncRequest(deviceID: device, account: account, intent: intent, report: report)
        return try await api.claudeUsageSync(token: session, body: request)
    }
}
