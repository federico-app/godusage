import XCTest
@testable import GodUsage

/// Regressions from the team usage sync review: reset claims racing a sync, pending reports outliving
/// their account or claim, the grants check repeating, and a skewed Mac clock.
@MainActor
final class ClaudeUsageSyncRaceTests: ClaudeUsageSyncTestCase {
    /// A failed (or unshareable) grants check never moves the server's check time, so it asked on every
    /// fetch: a second Anthropic call every 15 minutes. The local hourly backoff still holds.
    func testAFailedGrantsCheckWaitsAnHourEvenWhenTheServerAsks() async {
        let clock = SyncClock(t0)
        let sharing = FakeUsageSharing { _ in self.answer(.fetch, checkGrants: true) }
        let (provider, http) = makeProvider(sharing: sharing, clock: clock, grantsStatus: 429)

        _ = await provider.refresh()
        XCTAssertEqual(grantsChecks(http), 1)
        XCTAssertNil(sharing.calls[1].report?.grants, "nothing to share")

        clock.set(t0.addingTimeInterval(20 * 60))
        _ = await provider.refresh()
        XCTAssertEqual(usagePolls(http), 2)
        XCTAssertEqual(grantsChecks(http), 1, "within the hour of the failed check")

        // After a claim the grants are checked at once.
        provider.forgetGrantsAfterResetClaim()
        provider.forgetLiveUsageAfterResetClaim()
        _ = await provider.refresh()
        XCTAssertEqual(grantsChecks(http), 2)
        XCTAssertEqual(sharing.calls.last.map { $0.intent }, .afterClaim)
    }

    /// A pending `ok` report re-published pre-claim meters as fresh after a claim.
    func testAClaimDropsThePendingReport() async {
        let script = AnswerScript([answer(.fetch), nil, answer(.fetch)])
        let sharing = FakeUsageSharing { _ in try script.answer() }
        let (provider, _) = makeProvider(sharing: sharing)
        _ = await provider.refresh()
        XCTAssertNotNil(provider.pendingSyncReport)

        provider.forgetGrantsAfterResetClaim()
        provider.forgetLiveUsageAfterResetClaim()
        _ = await provider.refresh()

        XCTAssertEqual(sharing.calls[2].intent, .afterClaim)
        XCTAssertNil(sharing.calls[2].report, "the pre-claim reading is not sent")
    }

    /// A `use` answer in flight while a claim completed restored the pre-claim meters and grants, and
    /// the 15-minute floor then kept them on screen.
    func testAnAnswerFromBeforeAClaimIsNotAdopted() async {
        var target: ClaudeProvider?
        let status = ClaudeResetGrantStatus(
            eligible: true, grants: [.init(id: "g1", resetsLeft: 1, endsAt: nil, clears: [])], nextGrantID: "g1"
        )
        let sharing = FakeUsageSharing { call in
            if call.intent == .auto {
                target?.forgetGrantsAfterResetClaim()
                target?.forgetLiveUsageAfterResetClaim()
            }
            var answer = self.answer(.use, reading: self.reading(percent: 90), observedAt: self.t0)
            answer.grants = ClaudeSharedGrantStatus(status)
            answer.grantsCheckedAt = self.t0
            return answer
        }
        let (provider, _) = makeProvider(sharing: sharing)
        target = provider

        let snapshot = await provider.refresh()

        XCTAssertNil(snapshot.line(label: "Session"))
        XCTAssertNil(provider.lastGoodUsage)
        XCTAssertNil(provider.resetGrantsCheck)

        // The post-claim refresh asks again, as a claim follow-up, and takes that answer.
        let after = await provider.refresh()
        XCTAssertEqual(sharing.calls.map(\.intent), [.auto, .afterClaim])
        XCTAssertNotNil(after.line(label: "Session"))
    }

    func testABlockFromBeforeAClaimIsNotAdopted() async {
        var target: ClaudeProvider?
        let sharing = FakeUsageSharing { _ in
            target?.forgetGrantsAfterResetClaim()
            target?.forgetLiveUsageAfterResetClaim()
            return self.answer(.wait, blockedUntil: self.t0.addingTimeInterval(3600))
        }
        let (provider, _) = makeProvider(sharing: sharing)
        target = provider

        _ = await provider.refresh()

        XCTAssertNil(provider.rateLimitedUntil)
    }

    /// A pending report for another account was never sent or cleared, and bypassed the local cooldown
    /// on every refresh (a `fetch` then cleared it).
    func testAPendingReportForAnotherAccountIsDropped() async {
        let script = AnswerScript([answer(.wait, blockedUntil: t0.addingTimeInterval(3600)), answer(.fetch)])
        let sharing = FakeUsageSharing { _ in try script.answer() }
        let (provider, http) = makeProvider(sharing: sharing)
        _ = await provider.refresh()
        provider.pendingSyncReport = ClaudePendingSyncReport(
            account: String(repeating: "b", count: 64),
            report: ClaudeUsageSyncReport(outcome: .failed, madeAt: t0),
            claimEpoch: provider.resetClaimEpoch
        )

        _ = await provider.refresh()

        XCTAssertNil(provider.pendingSyncReport)
        XCTAssertEqual(sharing.calls.count, 1, "the cooldown served the card without asking")
        XCTAssertEqual(provider.rateLimitedUntil, t0.addingTimeInterval(3600))
        XCTAssertEqual(usagePolls(http), 0)
    }

    /// Clearing the sent report after the await also wiped a newer one a concurrent refresh queued.
    func testANewerPendingReportQueuedMeanwhileIsKept() async {
        var target: ClaudeProvider?
        let newer = ClaudeUsageSyncReport(outcome: .rateLimited, retryAfterSeconds: 60, madeAt: t0.addingTimeInterval(240))
        let clock = SyncClock(t0)
        let script = AnswerScript([answer(.fetch), nil, answer(.use)])
        let sharing = FakeUsageSharing { call in
            let answer = try script.answer()
            if call.report != nil, let provider = target {
                provider.pendingSyncReport = ClaudePendingSyncReport(account: call.account, report: newer, claimEpoch: provider.resetClaimEpoch)
            }
            return answer
        }
        let (provider, _) = makeProvider(sharing: sharing, clock: clock)
        target = provider
        _ = await provider.refresh()
        XCTAssertEqual(provider.pendingSyncReport?.report.outcome, .ok)

        clock.set(t0.addingTimeInterval(5 * 60))
        _ = await provider.refresh()

        XCTAssertEqual(sharing.calls[2].report?.outcome, .ok)
        XCTAssertEqual(provider.pendingSyncReport?.report, newer)
    }

    /// The reading's reset times are fitted to the server's clock (from the last answer), not the Mac's.
    func testReportsAreFittedToTheServersClock() async {
        // This Mac runs an hour ahead; the window reset 90 minutes ago by its clock, 30 by the server's.
        let resetBody = #"{"five_hour":{"utilization":25,"resets_at":"2026-11-30T07:30:00.000Z"}}"#
        var fetch = answer(.fetch)
        fetch.serverNow = t0.addingTimeInterval(-3600)
        var use = answer(.use)
        use.serverNow = fetch.serverNow
        let script = AnswerScript([fetch, use])
        let sharing = FakeUsageSharing { _ in try script.answer() }
        let (provider, _) = makeProvider(sharing: sharing, usageBody: resetBody)

        _ = await provider.refresh()

        XCTAssertEqual(provider.syncClockOffset, 3600)
        XCTAssertEqual(sharing.calls[1].report?.reading?.windows.first?.resetsAt, t0.addingTimeInterval(-90 * 60))
    }
}
