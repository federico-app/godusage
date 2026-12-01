import XCTest
@testable import GodUsage

/// Shared fixture for the Claude team usage sync tests: a Claude card with a state-file account, a fake
/// sync server, and an Anthropic fake that counts requests.
@MainActor
class ClaudeUsageSyncTestCase: XCTestCase {
    let t0 = GodUsageISO8601.date(from: "2026-11-30T09:00:00.000Z")!
    static let state = #"{"oauthAccount":{"accountUuid":"ACC-TEAM","organizationUuid":"ORG-TEAM","emailAddress":"dev@example.com"}}"#
    static let login = #"{"claudeAiOauth":{"accessToken":"token-a","refreshToken":"refresh-a","subscriptionType":"max","scopes":["user:profile"]}}"#
    nonisolated static let profileBody = #"{"account":{"uuid":"ACC-TEAM","email":"dev@example.com"},"organization":{"uuid":"ORG-TEAM","organization_type":"claude_max"}}"#
    nonisolated static let usageBody = #"{"five_hour":{"utilization":25,"resets_at":"2026-11-30T11:00:00.000Z"}}"#
    nonisolated static let grantsBody = """
    {"cedar_ember":{"eligible":true,"next_grant_id":"g1","grants":[{"id":"g1","resets_left":1,"ends_at":"2026-12-20T00:00:00Z"}]}}
    """

    var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("claude-sync-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Fixture

    var store: ClaudeUsagePacingStore { ClaudeUsagePacingStore(directory: directory) }

    func reading(percent: Double) -> ClaudeUsageReading {
        ClaudeUsageReading(windows: [.init(key: "five_hour", percent: percent, resetsAt: t0.addingTimeInterval(7200))])
    }

    func answer(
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

    func makeProvider(
        sharing: FakeUsageSharing,
        clock: SyncClock? = nil,
        cardID: String = "claude",
        stateFile: String? = state,
        usageStatus: Int = 200,
        grantsStatus: Int = 200,
        usageBody: String = usageBody
    ) -> (ClaudeProvider, RoutingHTTPClient) {
        let clock = clock ?? SyncClock(t0)
        let http = RoutingHTTPClient { request in
            if request.url.path.hasSuffix("/api/oauth/profile") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(Self.profileBody.utf8))
            }
            if request.isClaudeResetGrantsCheck {
                return HTTPResponse(statusCode: grantsStatus, headers: [:], body: Data(Self.grantsBody.utf8))
            }
            if usageStatus != 200 {
                return HTTPResponse(statusCode: usageStatus, headers: usageStatus == 429 ? ["retry-after": "3600"] : [:], body: Data())
            }
            return HTTPResponse(statusCode: 200, headers: [:], body: Data(usageBody.utf8))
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

    func usagePolls(_ http: RoutingHTTPClient) -> Int { http.requests.filter(\.isClaudeUsagePoll).count }
    func grantsChecks(_ http: RoutingHTTPClient) -> Int { http.requests.filter(\.isClaudeResetGrantsCheck).count }
    func anthropicCalls(_ http: RoutingHTTPClient) -> Int { http.requests.count }}


@MainActor
final class FakeUsageSharing: ClaudeUsageSharing {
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
final class AnswerScript {
    private var answers: [ClaudeSyncAnswer?]
    init(_ answers: [ClaudeSyncAnswer?]) { self.answers = answers }
    func next() -> ClaudeSyncAnswer? { answers.count > 1 ? answers.removeFirst() : answers[0] }
    func answer() throws -> ClaudeSyncAnswer {
        guard let answer = next() else { throw TeamsAPIError(kind: .network, message: "offline") }
        return answer
    }
}

final class SyncClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    var now: Date { lock.withLock { value } }
    func set(_ value: Date) { lock.withLock { self.value = value } }
}

extension MetricLine {
    var progressUsed: Double? {
        if case .progress(_, let used, _, _, _, _, _) = self { return used }
        return nil
    }
}
