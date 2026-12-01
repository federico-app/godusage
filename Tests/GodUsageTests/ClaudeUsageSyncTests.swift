import XCTest
@testable import GodUsage

/// Team usage sync: teammates on one Claude account each polled Anthropic, which rate-limits per
/// account, so the account stayed blocked for hours. Each Mac now asks the teams server first and only
/// the one told to `fetch` calls Anthropic.
@MainActor
final class ClaudeUsageSyncTests: XCTestCase {
    private let t0 = GodUsageISO8601.date(from: "2026-11-30T09:00:00.000Z")!
    private static let state = #"{"oauthAccount":{"accountUuid":"ACC-TEAM","organizationUuid":"ORG-TEAM","emailAddress":"dev@example.com"}}"#
    private static let login = #"{"claudeAiOauth":{"accessToken":"token-a","refreshToken":"refresh-a","subscriptionType":"max","scopes":["user:profile"]}}"#
    nonisolated private static let profileBody = #"{"account":{"uuid":"ACC-TEAM","email":"dev@example.com"},"organization":{"uuid":"ORG-TEAM","organization_type":"claude_max"}}"#
    nonisolated private static let usageBody = #"{"five_hour":{"utilization":25,"resets_at":"2026-11-30T11:00:00.000Z"}}"#
    nonisolated private static let grantsBody = """
    {"cedar_ember":{"eligible":true,"next_grant_id":"g1","grants":[{"id":"g1","resets_left":1,"ends_at":"2026-12-20T00:00:00Z"}]}}
    """

    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("claude-sync-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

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

        // Within the hour, but the server asks (another Mac's check is missing or old).
        clock.set(t0.addingTimeInterval(20 * 60))
        _ = await provider.refresh()
        XCTAssertEqual(grantsChecks(http), 2)

        // Over an hour since this Mac checked, but the server holds a newer check from a teammate.
        clock.set(t0.addingTimeInterval(90 * 60))
        _ = await provider.refresh()
        XCTAssertEqual(grantsChecks(http), 2)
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

    // MARK: - Fixture

    private var store: ClaudeUsagePacingStore { ClaudeUsagePacingStore(directory: directory) }

    private func reading(percent: Double) -> ClaudeUsageReading {
        ClaudeUsageReading(windows: [.init(key: "five_hour", percent: percent, resetsAt: t0.addingTimeInterval(7200))])
    }

    private func answer(
        _ action: ClaudeSyncAnswer.Action,
        reading: ClaudeUsageReading? = nil,
        observedAt: Date? = nil,
        blockedUntil: Date? = nil,
        retryAt: Date? = nil,
        checkGrants: Bool = false
    ) -> ClaudeSyncAnswer {
        ClaudeSyncAnswer(
            serverNow: t0, action: action, reading: reading, observedAt: observedAt, grants: nil, grantsCheckedAt: nil,
            blockedUntil: blockedUntil, retryAt: retryAt, checkGrants: checkGrants
        )
    }

    private func makeProvider(
        sharing: FakeUsageSharing,
        clock: SyncClock? = nil,
        cardID: String = "claude",
        stateFile: String? = state,
        usageStatus: Int = 200
    ) -> (ClaudeProvider, RoutingHTTPClient) {
        let clock = clock ?? SyncClock(t0)
        let http = RoutingHTTPClient { request in
            if request.url.path.hasSuffix("/api/oauth/profile") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(Self.profileBody.utf8))
            }
            if request.isClaudeResetGrantsCheck {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(Self.grantsBody.utf8))
            }
            if usageStatus != 200 {
                return HTTPResponse(statusCode: usageStatus, headers: usageStatus == 429 ? ["retry-after": "3600"] : [:], body: Data())
            }
            return HTTPResponse(statusCode: 200, headers: [:], body: Data(Self.usageBody.utf8))
        }
        var files = ["/tmp/claude/.credentials.json": Self.login]
        if let stateFile { files["/tmp/claude/.claude.json"] = stateFile }
        let provider = ClaudeProvider(
            provider: ClaudeProvider.makeProvider(id: cardID),
            authStore: ClaudeAuthStore(
                environment: FakeEnvironment(["CLAUDE_CONFIG_DIR": "/tmp/claude"]),
                files: FakeFiles(files),
                keychain: FakeKeychain(),
                now: { clock.now }
            ),
            usageClient: ClaudeUsageClient(httpClient: http),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            now: { clock.now },
            pricing: { TestPricing.bundled },
            pacingStore: store,
            usageSharing: sharing
        )
        provider.syncLeaseRetryDelay = .zero
        return (provider, http)
    }

    private func usagePolls(_ http: RoutingHTTPClient) -> Int { http.requests.filter(\.isClaudeUsagePoll).count }
    private func grantsChecks(_ http: RoutingHTTPClient) -> Int { http.requests.filter(\.isClaudeResetGrantsCheck).count }
    private func anthropicCalls(_ http: RoutingHTTPClient) -> Int { http.requests.count }
}

@MainActor
private final class FakeUsageSharing: ClaudeUsageSharing {
    struct Call {
        var account: String
        var intent: ClaudeUsageSyncIntent
        var report: ClaudeUsageSyncReport?
    }

    private(set) var calls: [Call] = []
    private let handler: @MainActor (Call) throws -> ClaudeSyncAnswer

    init(handler: @escaping @MainActor (Call) throws -> ClaudeSyncAnswer) {
        self.handler = handler
    }

    func sync(account: String, intent: ClaudeUsageSyncIntent, report: ClaudeUsageSyncReport?) async throws -> ClaudeSyncAnswer {
        let call = Call(account: account, intent: intent, report: report)
        calls.append(call)
        return try handler(call)
    }
}

/// Hands out scripted answers in order; the last one repeats. A nil entry stands for a failed call.
@MainActor
private final class AnswerScript {
    private var answers: [ClaudeSyncAnswer?]
    init(_ answers: [ClaudeSyncAnswer?]) { self.answers = answers }
    func next() -> ClaudeSyncAnswer? { answers.count > 1 ? answers.removeFirst() : answers[0] }
    func answer() throws -> ClaudeSyncAnswer {
        guard let answer = next() else { throw TeamsAPIError(kind: .network, message: "offline") }
        return answer
    }
}

private final class SyncClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    var now: Date { lock.withLock { value } }
    func set(_ value: Date) { lock.withLock { self.value = value } }
}

private extension MetricLine {
    var progressUsed: Double? {
        if case .progress(_, let used, _, _, _, _, _) = self { return used }
        return nil
    }
}
