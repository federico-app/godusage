import XCTest
@testable import GodUsage

/// Team usage sync: teammates on one Claude account each polled Anthropic, which rate-limits per
/// account, so the account stayed blocked for hours. Each Mac now asks the teams server first and only
/// the one told to `fetch` calls Anthropic.
@MainActor
final class ClaudeUsageSyncTests: ClaudeUsageSyncTestCase {
    // MARK: - Answers

    func testUseAdoptsTheSharedReadingWithoutCallingAnthropic() async {
        let sharing = FakeUsageSharing { _ in self.answer(.use, reading: self.reading(percent: 40), observedAt: self.t0.addingTimeInterval(-60)) }
        let (provider, http) = makeProvider(sharing: sharing)

        let snapshot = await provider.refresh()

        XCTAssertEqual(anthropicCalls(http), 0)
        XCTAssertEqual(snapshot.line(label: "Session")?.progressUsed, 40)
        XCTAssertNil(snapshot.warning)
        XCTAssertEqual(snapshot.quotaReadAt, t0.addingTimeInterval(-60))
        XCTAssertEqual(sharing.calls.map(\.intent), [.auto])
        XCTAssertEqual(sharing.calls.first?.account.count, 64)
        XCTAssertNil(sharing.calls.first?.report)
        XCTAssertEqual(store.load(cardID: "claude")?.usage?.fetchedAt, t0.addingTimeInterval(-60), "adopted state is persisted")

        // Inside the 15-minute floor the adopted reading is served without asking again.
        _ = await provider.refresh()
        XCTAssertEqual(sharing.calls.count, 1)
    }

    func testWaitWithABlockServesTheStaleWarning() async {
        let blocked = t0.addingTimeInterval(3600)
        let sharing = FakeUsageSharing { _ in
            self.answer(.wait, reading: self.reading(percent: 70), observedAt: self.t0.addingTimeInterval(-1200), blockedUntil: blocked)
        }
        let (provider, http) = makeProvider(sharing: sharing)

        let snapshot = await provider.refresh()

        XCTAssertEqual(anthropicCalls(http), 0)
        XCTAssertEqual(provider.rateLimitedUntil, blocked)
        XCTAssertEqual(snapshot.warning?.hasPrefix("Updates blocked by Anthropic. Showing values from"), true)
        XCTAssertEqual(snapshot.line(label: "Session")?.progressUsed, 70)

        // A manual refresh respects the shared block too.
        _ = await ProviderRefreshContext.$isManual.withValue(true) { await provider.refresh() }
        XCTAssertEqual(anthropicCalls(http), 0)
        XCTAssertEqual(sharing.calls.count, 1)
    }

    func testWaitForAnotherMacWithNothingCachedAsksOnceMore() async {
        let sharing = FakeUsageSharing { _ in self.answer(.wait, retryAt: self.t0.addingTimeInterval(120)) }
        let (provider, http) = makeProvider(sharing: sharing)

        let snapshot = await provider.refresh()

        XCTAssertEqual(sharing.calls.count, 2, "one retry, then whatever exists")
        XCTAssertEqual(anthropicCalls(http), 0)
        XCTAssertNil(snapshot.line(label: "Session"))

        // The retry can bring the reading the other Mac just reported.
        let script = AnswerScript([answer(.wait), answer(.use, reading: reading(percent: 12), observedAt: t0)])
        let (other, _) = makeProvider(sharing: FakeUsageSharing { _ in try script.answer() }, cardID: "claude@b")
        let shown = await other.refresh()
        XCTAssertEqual(shown.line(label: "Session")?.progressUsed, 12)
    }

    func testFetchReadsAnthropicAndReportsTheReading() async {
        let script = AnswerScript([answer(.fetch, checkGrants: true), answer(.use)])
        let sharing = FakeUsageSharing { _ in try script.answer() }
        let (provider, http) = makeProvider(sharing: sharing)

        let snapshot = await provider.refresh()

        XCTAssertEqual(usagePolls(http), 1)
        XCTAssertEqual(grantsChecks(http), 1)
        XCTAssertEqual(snapshot.line(label: "Session")?.progressUsed, 25)
        XCTAssertEqual(sharing.calls.count, 2)
        let report = sharing.calls[1].report
        XCTAssertEqual(report?.outcome, .ok)
        XCTAssertEqual(report?.reading?.windows.first?.key, "five_hour")
        XCTAssertEqual(report?.reading?.windows.first?.percent, 25)
        XCTAssertEqual(report?.grants?.checked, true)
        XCTAssertEqual(report?.grants?.status?.nextGrantID, "g1")
        XCTAssertEqual(report?.grants?.status?.grants.first?.endsAt, "2026-12-20T00:00:00.000Z")
    }

    func testRateLimitReportsRetryAfterAndAdoptsTheTeamBlock() async {
        let script = AnswerScript([answer(.fetch), answer(.wait, blockedUntil: t0.addingTimeInterval(5400))])
        let sharing = FakeUsageSharing { _ in try script.answer() }
        let (provider, http) = makeProvider(sharing: sharing, usageStatus: 429)

        let snapshot = await provider.refresh()

        XCTAssertEqual(usagePolls(http), 1)
        XCTAssertEqual(sharing.calls[1].report?.outcome, .rateLimited)
        XCTAssertEqual(sharing.calls[1].report?.retryAfterSeconds, 3600)
        XCTAssertEqual(provider.rateLimitedUntil, t0.addingTimeInterval(5400), "the server's block, not the local cooldown")
        XCTAssertEqual(snapshot.warning?.hasPrefix("Updates blocked by Anthropic"), true)
    }

    func testAFailedFetchReportsFailed() async {
        let script = AnswerScript([answer(.fetch), answer(.wait, retryAt: t0.addingTimeInterval(60))])
        let sharing = FakeUsageSharing { _ in try script.answer() }
        let (provider, http) = makeProvider(sharing: sharing, usageStatus: 503)

        _ = await provider.refresh()

        XCTAssertEqual(usagePolls(http), 1)
        XCTAssertEqual(sharing.calls.count, 2)
        XCTAssertEqual(sharing.calls[1].report?.outcome, .failed, "teammates back off a minute instead of waiting out the lease")
    }

    func testManualAndAfterClaimIntents() async {
        let sharing = FakeUsageSharing { _ in self.answer(.use, reading: self.reading(percent: 5), observedAt: self.t0) }
        let (provider, _) = makeProvider(sharing: sharing)
        _ = await ProviderRefreshContext.$isManual.withValue(true) { await provider.refresh() }
        provider.forgetLiveUsageAfterResetClaim()
        _ = await provider.refresh()
        provider.lastGoodUsageAt = nil
        _ = await provider.refresh()
        XCTAssertEqual(sharing.calls.map(\.intent), [.manual, .afterClaim, .auto])
    }

    // MARK: - Falling back

    func testUnavailableSyncReadsDirectlyAndSaysSo() async {
        let sharing = FakeUsageSharing { _ in throw ClaudeUsageSyncError.unavailable("not signed in to Teams") }
        let (provider, http) = makeProvider(sharing: sharing)

        let snapshot = await provider.refresh()

        XCTAssertEqual(usagePolls(http), 1)
        XCTAssertNotNil(snapshot.line(label: "Session"))
        XCTAssertEqual(provider.syncUnavailableReason, "not signed in to Teams")

        let refused = FakeUsageSharing { _ in throw TeamsAPIError(kind: .invalidRequest, message: "Unknown window key.") }
        let (other, otherHTTP) = makeProvider(sharing: refused, cardID: "claude@b")
        _ = await other.refresh()
        XCTAssertEqual(usagePolls(otherHTTP), 1)
        XCTAssertEqual(other.syncUnavailableReason, "the server refused the request: Unknown window key.")
    }

    func testLoginWithoutAnAccountReadsDirectly() async {
        let sharing = FakeUsageSharing { _ in self.answer(.use) }
        let (provider, http) = makeProvider(sharing: sharing, stateFile: nil)

        _ = await provider.refresh()

        XCTAssertEqual(sharing.calls.count, 0)
        XCTAssertEqual(usagePolls(http), 1)
        XCTAssertEqual(provider.syncUnavailableReason, "the Claude login names no account")
    }

    // MARK: - Details

    func testServerTimesAreTranslatedToThisMacsClock() async {
        // The server's clock runs an hour ahead of this Mac's.
        let skew: TimeInterval = 3600
        let sharing = FakeUsageSharing { _ in
            var answer = self.answer(.wait, reading: self.reading(percent: 9), observedAt: self.t0.addingTimeInterval(skew - 300),
                                     blockedUntil: self.t0.addingTimeInterval(skew + 600))
            answer.serverNow = self.t0.addingTimeInterval(skew)
            return answer
        }
        let (provider, _) = makeProvider(sharing: sharing)

        let snapshot = await provider.refresh()

        XCTAssertEqual(provider.lastGoodUsageAt, t0.addingTimeInterval(-300))
        XCTAssertEqual(provider.rateLimitedUntil, t0.addingTimeInterval(600))
        XCTAssertEqual(snapshot.quotaReadAt, t0.addingTimeInterval(-300))
    }

    func testTheServerDecidesWhenToCheckGrants() async {
        let clock = SyncClock(t0)
        let script = AnswerScript([
            answer(.fetch, checkGrants: true), answer(.use),
            answer(.fetch, checkGrants: true), answer(.use),
            answer(.fetch, checkGrants: false), answer(.use)
        ])
        let sharing = FakeUsageSharing { _ in try script.answer() }
        let (provider, http) = makeProvider(sharing: sharing, clock: clock)

        _ = await provider.refresh()
        XCTAssertEqual(grantsChecks(http), 1)
        XCTAssertEqual(sharing.calls[1].report?.grants?.checked, true)

        // The server asks again (its check time didn't move), but this Mac checked within the hour.
        clock.set(t0.addingTimeInterval(20 * 60))
        _ = await provider.refresh()
        XCTAssertEqual(grantsChecks(http), 1)
        XCTAssertNil(sharing.calls[3].report?.grants)

        // Over an hour since this Mac checked, but the server holds a newer check from a teammate.
        clock.set(t0.addingTimeInterval(90 * 60))
        _ = await provider.refresh()
        XCTAssertEqual(grantsChecks(http), 1)
        XCTAssertNil(sharing.calls[5].report?.grants)
    }

    func testAReportThatDidNotArriveGoesWithTheNextSync() async {
        let clock = SyncClock(t0)
        let script = AnswerScript([answer(.fetch), nil, answer(.use, reading: reading(percent: 25), observedAt: t0.addingTimeInterval(60))])
        let sharing = FakeUsageSharing { _ in
            guard let answer = script.next() else { throw TeamsAPIError(kind: .network, message: "offline") }
            return answer
        }
        let (provider, http) = makeProvider(sharing: sharing, clock: clock)

        _ = await provider.refresh()
        XCTAssertEqual(provider.pendingSyncReport?.report.outcome, .ok)

        // Inside the 15-minute floor, but the owed report still goes out.
        clock.set(t0.addingTimeInterval(5 * 60))
        _ = await provider.refresh()
        XCTAssertEqual(sharing.calls.count, 3)
        XCTAssertEqual(sharing.calls[2].report?.outcome, .ok)
        XCTAssertEqual(sharing.calls[2].report?.ageSeconds, 300, "the server dates the reading to Anthropic's answer")
        XCTAssertEqual(sharing.calls[1].report?.ageSeconds, 0)
        XCTAssertNil(provider.pendingSyncReport)
        XCTAssertEqual(usagePolls(http), 1)
    }

    func testSharedGrantsEnableTheClaimOnThisMac() async {
        let status = ClaudeResetGrantStatus(
            eligible: true,
            grants: [.init(id: "g1", resetsLeft: 1, endsAt: t0.addingTimeInterval(86_400), clears: ["five_hour"])],
            nextGrantID: "g1"
        )
        let sharing = FakeUsageSharing { _ in
            var answer = self.answer(.use, reading: self.reading(percent: 3), observedAt: self.t0)
            answer.grants = ClaudeSharedGrantStatus(status)
            answer.grantsCheckedAt = self.t0
            return answer
        }
        let (provider, _) = makeProvider(sharing: sharing)

        let snapshot = await provider.refresh()

        XCTAssertTrue(ClaudeResetClaimService(provider: provider).isClaimable)
        XCTAssertEqual(provider.resetGrantsCheck?.credentialFingerprint, provider.cachedCredentialFingerprint, "keyed to this Mac's login")
        XCTAssertEqual(provider.resetGrantsCheck?.status, status)
        XCTAssertNotNil(snapshot.line(label: "Rate Limit Resets"))
    }
}
