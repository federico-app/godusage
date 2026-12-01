import Foundation

/// A Mac told by the team usage sync to read Anthropic, until it reported how that went.
@MainActor
final class ClaudeUsageSyncTicket {
    let account: String
    let intent: ClaudeUsageSyncIntent
    /// The server asks this read to check the reset grants too.
    let checkGrants: Bool
    /// The outcome was reported (or queued as pending).
    var settled = false

    init(account: String, intent: ClaudeUsageSyncIntent, checkGrants: Bool) {
        self.account = account
        self.intent = intent
        self.checkGrants = checkGrants
    }
}

/// How a live read goes: on its own (sync unavailable), or under a sync ticket it must report on.
enum ClaudeLiveRead {
    case direct
    case synced(ClaudeUsageSyncTicket)

    @MainActor var ticket: ClaudeUsageSyncTicket? {
        if case .synced(let ticket) = self { return ticket }
        return nil
    }
}

enum ClaudeLiveReadDecision {
    /// Show this without reading Anthropic.
    case serve(ClaudeMappedUsage)
    case read(ClaudeLiveRead)
}

/// Team usage sync (see `ClaudeUsageSync`): teammates on the same Claude account share readings, so only
/// one Mac per account reads Anthropic about every 15 minutes. When sync can't be used (signed out of
/// Teams, the server unreachable, a login that names no account) the card reads Anthropic directly, as
/// before, and says so in the log.
extension ClaudeProvider {
    /// A report older than this is dropped instead of sent: the server would date it now.
    static let pendingSyncReportMaxAge: TimeInterval = 10 * 60

    /// Decides whether to read Anthropic now. The local cooldown and 15-minute floor come first; a report
    /// still owed to the server goes past them so the server hears it.
    func decideLiveRead(state: ClaudeCredentialState) async -> ClaudeLiveReadDecision {
        let local = locallyServedUsage(state: state)
        if let local, pendingSyncReport == nil { return .serve(local) }
        let direct: ClaudeLiveReadDecision = local.map { .serve($0) } ?? .read(.direct)
        guard let sharing = usageSharing else { return direct }
        guard let account = TeamQuotaAccount.claude(state.expectedAccount) else {
            noteSyncUnavailable("the Claude login names no account")
            return direct
        }
        let intent: ClaudeUsageSyncIntent = syncAfterClaim ? .afterClaim : (ProviderRefreshContext.isManual ? .manual : .auto)
        let answer: ClaudeSyncAnswer
        do {
            answer = try await sharing.sync(account: account, intent: intent, report: takePendingReport(for: account))
        } catch {
            // A refused request most likely carried a report the server can't take: don't resend it.
            if (error as? TeamsAPIError)?.kind == .invalidRequest { pendingSyncReport = nil }
            noteSyncUnavailable(Self.syncFailureReason(error))
            return direct
        }
        if pendingSyncReport?.account == account { pendingSyncReport = nil }
        if intent == .afterClaim { syncAfterClaim = false }
        if syncUnavailableReason != nil {
            AppLog.info(LogTag.plugin("claude"), "team usage sync available again")
            syncUnavailableReason = nil
        }
        return await follow(answer, state: state, account: account, intent: intent, sharing: sharing, retried: false)
    }

    /// The local gates: an active cooldown serves the rate-limited snapshot, and a read under 15 minutes
    /// old (automatic refreshes only, with no window past its reset) serves the cached usage.
    private func locallyServedUsage(state: ClaudeCredentialState) -> ClaudeMappedUsage? {
        if let until = rateLimitedUntil, now() < until {
            AppLog.info(LogTag.plugin("claude"), "rate-limited (cooldown active, serving \(lastGoodUsage == nil ? "badge" : "last-good usage"))")
            return rateLimitedSnapshot(credentials: state.displayOAuth, retryAfterSeconds: Int(until.timeIntervalSince(now()).rounded(.up)))
        }
        if !ProviderRefreshContext.isManual, let fetchedAt = lastGoodUsageAt,
           now().timeIntervalSince(fetchedAt) < ClaudeUsagePacing.minimumInterval,
           !cachedUsagePassedAReset()
        {
            return cachedUsage(credentials: state.displayOAuth)
        }
        return nil
    }

    private func follow(
        _ answer: ClaudeSyncAnswer,
        state: ClaudeCredentialState,
        account: String,
        intent: ClaudeUsageSyncIntent,
        sharing: ClaudeUsageSharing,
        retried: Bool
    ) async -> ClaudeLiveReadDecision {
        let clock = ClaudeSyncClock(serverNow: answer.serverNow, localNow: now())
        adoptShared(answer, clock: clock, adoptReading: true)
        let tag = LogTag.plugin("claude")
        let nothingYet = ClaudeMappedUsage(
            plan: ClaudeUsageMapper.formatPlan(
                subscriptionType: state.displayOAuth.subscriptionType, rateLimitTier: state.displayOAuth.rateLimitTier
            ),
            lines: []
        )
        switch answer.action {
        case .use:
            rateLimitedUntil = nil
            consecutiveRateLimits = 0
            persistPacingState()
            AppLog.info(tag, "using a teammate's Claude usage reading")
            return .serve(cachedUsage(credentials: state.displayOAuth) ?? nothingYet)
        case .fetch:
            rateLimitedUntil = nil
            persistPacingState()
            return .read(.synced(ClaudeUsageSyncTicket(account: account, intent: intent, checkGrants: answer.checkGrants)))
        case .wait:
            if let until = clock.local(answer.blockedUntil), until > now() {
                rateLimitedUntil = until
                persistPacingState()
                AppLog.info(tag, "Anthropic is rate-limiting this account for the whole team; waiting \(Int(until.timeIntervalSince(now())))s")
                return .serve(rateLimitedSnapshot(
                    credentials: state.displayOAuth, retryAfterSeconds: Int(until.timeIntervalSince(now()).rounded(.up))
                ))
            }
            persistPacingState()
            if let cached = cachedUsage(credentials: state.displayOAuth) { return .serve(cached) }
            guard !retried else {
                AppLog.info(tag, "another Mac is still reading Claude usage; showing it on the next refresh")
                return .serve(nothingYet)
            }
            // Nothing to show yet (a first launch): the Mac reading now reports within seconds.
            AppLog.info(tag, "another Mac is reading Claude usage; asking again shortly")
            try? await Task.sleep(for: syncLeaseRetryDelay)
            guard !Task.isCancelled else { return .serve(nothingYet) }
            do {
                let again = try await sharing.sync(account: account, intent: intent, report: nil)
                return await follow(again, state: state, account: account, intent: intent, sharing: sharing, retried: true)
            } catch {
                noteSyncUnavailable(Self.syncFailureReason(error))
                return .serve(nothingYet)
            }
        }
    }

    /// Takes a reading newer than this card's own and a grants check newer than its own. Shared grants are
    /// keyed to this Mac's login, so the claim spends them only with it (and the card's account check).
    private func adoptShared(_ answer: ClaudeSyncAnswer, clock: ClaudeSyncClock, adoptReading: Bool) {
        var grantsChanged = false
        if let fingerprint = cachedCredentialFingerprint, let checkedAt = clock.local(answer.grantsCheckedAt) {
            let own = resetGrantsCheck?.credentialFingerprint == fingerprint ? resetGrantsCheck : nil
            if own.map({ checkedAt > $0.checkedAt }) ?? true {
                resetGrantsCheck = ClaudeResetGrantsCheck(
                    credentialFingerprint: fingerprint, checkedAt: checkedAt, status: answer.grants?.status
                )
                grantsChanged = true
            }
        }
        let grantsLine = cachedCredentialFingerprint.flatMap { fingerprint in
            resetGrantsCheck?.credentialFingerprint == fingerprint ? resetGrantsCheck?.status?.line(now: now()) : nil
        }
        if adoptReading, let reading = answer.reading, let observedAt = clock.local(answer.observedAt),
           lastGoodUsageAt.map({ observedAt > $0 }) ?? true
        {
            lastGoodUsage = ClaudeMappedUsage(plan: nil, lines: reading.lines() + (grantsLine.map { [$0] } ?? []))
            lastGoodUsageAt = observedAt
        } else if grantsChanged, var usage = lastGoodUsage {
            usage.lines = usage.lines.filter { $0.label != "Rate Limit Resets" } + (grantsLine.map { [$0] } ?? [])
            lastGoodUsage = usage
        }
    }

    // MARK: - Reports

    /// Reports a 429 and returns the account-wide block the server set, or nil (local cooldown) when the
    /// read wasn't synced or the report didn't reach the server.
    func reportRateLimited(_ liveRead: ClaudeLiveRead, retryAfterSeconds: Int?) async -> Date? {
        guard let ticket = liveRead.ticket else { return nil }
        let report = ClaudeUsageSyncReport(
            outcome: .rateLimited, reading: nil, grants: nil,
            retryAfterSeconds: retryAfterSeconds.map { min(max($0, 0), 86_400) }, madeAt: now()
        )
        guard let answer = await send(report, ticket: ticket) else { return nil }
        let clock = ClaudeSyncClock(serverNow: answer.serverNow, localNow: now())
        adoptShared(answer, clock: clock, adoptReading: false)
        return clock.local(answer.blockedUntil).flatMap { $0 > now() ? $0 : nil }
    }

    /// Shares a good read (and the reset grants, when the server asked this read to check them).
    func reportReading(_ liveRead: ClaudeLiveRead, reading: ClaudeUsageReading, grants: ResetGrantsRead) async {
        guard let ticket = liveRead.ticket else { return }
        let report = ClaudeUsageSyncReport(
            outcome: .ok,
            reading: ClaudeUsageSyncReport.shareable(reading, now: now()),
            grants: grants.checked ? ClaudeUsageSyncReport.shareable(grants.status, now: now()) : nil,
            retryAfterSeconds: nil,
            madeAt: now()
        )
        guard let answer = await send(report, ticket: ticket) else { return }
        adoptShared(answer, clock: ClaudeSyncClock(serverNow: answer.serverNow, localNow: now()), adoptReading: false)
    }

    /// A synced read that ended without a reading or a 429 (a network or server error, an expired or
    /// mismatched login) reports `failed`, so teammates back off a minute instead of waiting out the lease.
    func settleUnfinishedSync(_ liveRead: ClaudeLiveRead) async {
        guard let ticket = liveRead.ticket, !ticket.settled else { return }
        let report = ClaudeUsageSyncReport(outcome: .failed, reading: nil, grants: nil, retryAfterSeconds: nil, madeAt: now())
        _ = await send(report, ticket: ticket)
    }

    private func send(_ report: ClaudeUsageSyncReport, ticket: ClaudeUsageSyncTicket) async -> ClaudeSyncAnswer? {
        ticket.settled = true
        guard let usageSharing else { return nil }
        do {
            return try await usageSharing.sync(account: ticket.account, intent: ticket.intent, report: report)
        } catch {
            let refused = (error as? TeamsAPIError)?.kind == .invalidRequest
            if refused {
                AppLog.error(LogTag.plugin("claude"), "team usage sync refused the \(report.outcome.rawValue) report; dropping it: \(Self.syncFailureReason(error))")
            } else {
                AppLog.warn(LogTag.plugin("claude"), "team usage sync report (\(report.outcome.rawValue)) not sent; sending it with the next sync: \(Self.syncFailureReason(error))")
                pendingSyncReport = (ticket.account, report)
            }
            return nil
        }
    }

    /// The pending report for this account, aged to now, or nil. A rate limit counts down the time
    /// already waited; a reading must still pass the server's checks.
    private func takePendingReport(for account: String) -> ClaudeUsageSyncReport? {
        guard let pending = pendingSyncReport, pending.account == account else { return nil }
        var report = pending.report
        let age = now().timeIntervalSince(report.madeAt)
        guard age <= Self.pendingSyncReportMaxAge else {
            AppLog.info(LogTag.plugin("claude"), "dropping a team usage sync report from \(Int(age))s ago")
            pendingSyncReport = nil
            return nil
        }
        report.retryAfterSeconds = report.retryAfterSeconds.map { max(0, $0 - Int(age)) }
        report.reading = report.reading.map { ClaudeUsageSyncReport.shareable($0, now: now()) }
        return report
    }

    /// Logs once per reason, so a Mac signed out of Teams doesn't repeat it every refresh.
    private func noteSyncUnavailable(_ reason: String) {
        guard reason != syncUnavailableReason else { return }
        syncUnavailableReason = reason
        AppLog.warn(LogTag.plugin("claude"), "team usage sync unavailable (\(reason)); reading Anthropic directly")
    }

    private static func syncFailureReason(_ error: Error) -> String {
        switch error {
        case let error as ClaudeUsageSyncError:
            return error.errorDescription ?? "unavailable"
        case let error as TeamsAPIError:
            return error.kind == .invalidRequest ? "the server refused the request: \(error.message)" : "\(error.kind): \(error.message)"
        default:
            return error.localizedDescription
        }
    }
}
