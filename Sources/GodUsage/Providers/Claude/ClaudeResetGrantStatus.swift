import Foundation

/// A typed read of the reset-grants body's `cedar_ember` block (Anthropic's one-off usage-limit reset
/// grants). Both the Rate Limit Resets row and the claim read this one model, so the row can't offer a
/// reset the claim would refuse to spend.
struct ClaudeResetGrantStatus: Codable, Equatable, Sendable {
    struct Grant: Codable, Equatable, Sendable {
        var id: String
        var resetsLeft: Int
        var endsAt: Date?
        var clears: [String]
    }

    var eligible: Bool
    var grants: [Grant]
    var nextGrantID: String?

    /// `nil` for a missing or `null` block (plans outside the program) and for a block with a malformed
    /// grant: like Claude Code, a block GodUsage can't fully read is rejected (and logged) rather than
    /// half-trusted, because the claim spends what this block names.
    static func parse(_ value: Any?) -> ClaudeResetGrantStatus? {
        guard let object = value as? [String: Any] else { return nil }
        var grants: [Grant] = []
        for entry in object["grants"] as? [Any] ?? [] {
            guard let grant = entry as? [String: Any],
                  let id = grant["id"] as? String, !id.isEmpty,
                  let left = ProviderParse.number(grant["resets_left"]), left.isFinite
            else {
                AppLog.warn(LogTag.plugin("claude"), "reset grants block has a malformed grant; ignoring the block")
                return nil
            }
            grants.append(Grant(
                id: id,
                resetsLeft: max(0, Int(left.rounded(.down))),
                endsAt: ClaudeUsageMapper.resetDate(grant["ends_at"]),
                clears: grant["clears"] as? [String] ?? []
            ))
        }
        let nextGrantID = (object["next_grant_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return ClaudeResetGrantStatus(
            eligible: object["eligible"] as? Bool == true,
            grants: grants,
            nextGrantID: nextGrantID
        )
    }

    /// The grant a claim would spend: Anthropic names it in `next_grant_id`, and an ineligible account
    /// can't claim at all.
    var claimableGrantID: String? {
        guard eligible, let nextGrantID,
              grants.contains(where: { $0.id == nextGrantID && $0.resetsLeft > 0 })
        else { return nil }
        return nextGrantID
    }

    /// The confirm card's line, built from the windows the next grant refills. `nil` (the generic line)
    /// when the grant names no window GodUsage knows.
    var confirmDetail: String? {
        guard let id = claimableGrantID, let grant = grants.first(where: { $0.id == id }) else { return nil }
        let session = grant.clears.contains("five_hour")
        let weekly = grant.clears.contains("seven_day")
        switch (session, weekly) {
        case (true, true): return String(localized: "Refills your session and weekly limits now. This can't be undone.")
        case (true, false): return String(localized: "Refills your session limits now. This can't be undone.")
        case (false, true): return String(localized: "Refills your weekly limits now. This can't be undone.")
        case (false, false): return nil
        }
    }

    /// The row reads "N available" and each remaining reset's grant deadline rides along in
    /// `expiriesAt` for the resets popover; a grant with several resets left contributes one expiry per
    /// reset. Grants past their deadline or with none left are skipped, and an ineligible account reads
    /// "0 available". Paused grants still count: they are owned, just not usable this instant.
    func line(now: Date) -> MetricLine {
        var count = 0
        var expiries: [Date] = []
        if eligible {
            for grant in grants where grant.resetsLeft >= 1 {
                if let endsAt = grant.endsAt, endsAt <= now { continue }
                count += grant.resetsLeft
                if let endsAt = grant.endsAt { expiries += Array(repeating: endsAt, count: grant.resetsLeft) }
            }
        }
        return .values(
            label: "Rate Limit Resets",
            values: [MetricValue(number: Double(count), kind: .count, label: "available")],
            expiriesAt: expiries.sorted()
        )
    }
}
