import XCTest
@testable import GodUsage

/// The `/v1/claude-usage/sync` wire shape against `backend/src/claudeUsageSync.ts`, and the fitting
/// that keeps a report inside the server's limits (it refuses the whole report over one bad value).
final class ClaudeUsageSyncWireTests: XCTestCase {
    private let now = GodUsageISO8601.date(from: "2026-11-30T09:00:00.000Z")!

    func testRequestAndAnswerMatchTheServer() async throws {
        let answerJSON = """
        {"serverNow":"2026-11-30T09:00:05.000Z","action":"use",
         "reading":{"schema":1,"windows":[{"key":"five_hour","percent":42,"resetsAt":"2026-11-30T11:00:00.000Z"},
           {"key":"weekly_scoped:Fable","percent":3,"resetsAt":null}],"extraUsage":{"usedCents":1234,"monthlyLimitCents":5000}},
         "observedAt":"2026-11-30T08:58:00.000Z",
         "grants":{"eligible":true,"grants":[{"id":"grant-1","resets_left":1,"ends_at":"2026-12-30T00:00:00.000Z","clears":["five_hour","seven_day"]}],"next_grant_id":"grant-1"},
         "grantsCheckedAt":"2026-11-30T08:30:00.000Z","blockedUntil":null,"retryAt":null,"checkGrants":false}
        """
        let http = FakeHTTPClient(response: HTTPResponse(statusCode: 200, headers: [:], body: Data(answerJSON.utf8)))
        let client = TeamsAPIClient(baseURL: URL(string: "https://api.example.com")!, http: http)
        let status = ClaudeResetGrantStatus(
            eligible: true,
            grants: [.init(id: "g1", resetsLeft: 2, endsAt: Date(timeIntervalSince1970: 1_800_000_000), clears: ["five_hour"])],
            nextGrantID: "g1"
        )
        let report = ClaudeUsageSyncReport(
            outcome: .ok,
            reading: ClaudeUsageReading(
                windows: [.init(key: "five_hour", percent: 42.5, resetsAt: now.addingTimeInterval(3600))],
                extraUsage: .init(usedCents: 120, monthlyLimitCents: nil)
            ),
            grants: ClaudeUsageSyncReport.shareable(status, now: now),
            retryAfterSeconds: nil,
            madeAt: now
        )
        let body = ClaudeUsageSyncRequest(deviceID: "mac-00000001", account: String(repeating: "a", count: 64), intent: .afterClaim, report: report)

        let answer = try await client.claudeUsageSync(token: "tok", body: body)

        let request = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.url.absoluteString, "https://api.example.com/v1/claude-usage/sync")
        XCTAssertEqual(request.headers["authorization"], "Bearer tok")
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: Any])
        XCTAssertEqual(sent["deviceID"] as? String, "mac-00000001")
        XCTAssertEqual(sent["intent"] as? String, "afterClaim")
        let sentReport = try XCTUnwrap(sent["report"] as? [String: Any])
        XCTAssertEqual(sentReport["outcome"] as? String, "ok")
        XCTAssertTrue(sentReport["retryAfterSeconds"] is NSNull)
        XCTAssertNil(sentReport["madeAt"], "local bookkeeping never leaves the Mac")
        XCTAssertEqual(sentReport["ageSeconds"] as? Int, 0, "sent right after the read")
        let sentReading = try XCTUnwrap(sentReport["reading"] as? [String: Any])
        XCTAssertEqual(sentReading["schema"] as? Int, 1)
        let window = try XCTUnwrap((sentReading["windows"] as? [[String: Any]])?.first)
        XCTAssertEqual(window["resetsAt"] as? String, "2026-11-30T10:00:00.000Z")
        XCTAssertEqual((sentReading["extraUsage"] as? [String: Any])?["monthlyLimitCents"] as? NSNull, NSNull())
        let grants = try XCTUnwrap(sentReport["grants"] as? [String: Any])
        XCTAssertEqual(grants["checked"] as? Bool, true)
        let grant = try XCTUnwrap(((grants["status"] as? [String: Any])?["grants"] as? [[String: Any]])?.first)
        XCTAssertEqual(grant["resets_left"] as? Int, 2)
        XCTAssertEqual(grant["ends_at"] as? String, "2027-01-15T08:00:00.000Z", "an ISO time, never a number")

        XCTAssertEqual(answer.action, .use)
        XCTAssertEqual(answer.serverNow, GodUsageISO8601.date(from: "2026-11-30T09:00:05.000Z"))
        XCTAssertEqual(answer.reading?.windows.count, 2)
        XCTAssertEqual(answer.reading?.extraUsage?.usedCents, 1234)
        XCTAssertNil(answer.blockedUntil)
        XCTAssertEqual(answer.grants?.status?.claimableGrantID, "grant-1", "read through the same parser as a live block")
        XCTAssertEqual(answer.grants?.status?.grants.first?.clears, ["five_hour", "seven_day"])
    }

    func testAFirstSyncSendsANullReport() async throws {
        let answerJSON = #"{"serverNow":"2026-11-30T09:00:00.000Z","action":"fetch","reading":null,"observedAt":null,"grants":null,"grantsCheckedAt":null,"blockedUntil":null,"retryAt":null,"checkGrants":true}"#
        let http = FakeHTTPClient(response: HTTPResponse(statusCode: 200, headers: [:], body: Data(answerJSON.utf8)))
        let client = TeamsAPIClient(baseURL: URL(string: "https://api.example.com")!, http: http)

        let answer = try await client.claudeUsageSync(
            token: "tok", body: ClaudeUsageSyncRequest(deviceID: "mac-1", account: "abc", intent: .auto, report: nil)
        )

        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(http.requests.first?.body)) as? [String: Any])
        XCTAssertTrue(sent["report"] is NSNull)
        XCTAssertEqual(answer.action, .fetch)
        XCTAssertTrue(answer.checkGrants)
        XCTAssertNil(answer.reading)
    }

    func testARefusedRequestIsAnInvalidRequestError() async {
        let body = #"{"error":{"code":"bad_request","message":"Unknown window key."}}"#
        let http = FakeHTTPClient(response: HTTPResponse(statusCode: 400, headers: [:], body: Data(body.utf8)))
        let client = TeamsAPIClient(baseURL: URL(string: "https://api.example.com")!, http: http)
        do {
            _ = try await client.claudeUsageSync(token: "t", body: ClaudeUsageSyncRequest(deviceID: "d", account: "a", intent: .auto, report: nil))
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? TeamsAPIError, TeamsAPIError(kind: .invalidRequest, message: "Unknown window key."))
        }
    }

    func testReadingIsFittedToTheServersLimits() {
        let reading = ClaudeUsageReading(
            windows: [
                .init(key: "five_hour", percent: 1500, resetsAt: now.addingTimeInterval(9 * 86_400)),
                .init(key: "seven_day", percent: -3, resetsAt: now.addingTimeInterval(-2 * 3600)),
                .init(key: "seven_day", percent: 5, resetsAt: nil),
                .init(key: "Bad Key", percent: 5, resetsAt: nil),
                .init(key: "seven_day_sonnet", percent: .nan, resetsAt: nil),
                .init(key: "weekly_scoped:Fable", percent: 12, resetsAt: now.addingTimeInterval(3600))
            ] + (0..<8).map { .init(key: "w\($0)", percent: 1, resetsAt: nil) },
            extraUsage: .init(usedCents: -1, monthlyLimitCents: nil)
        )

        let shared = ClaudeUsageSyncReport.shareable(reading, now: now)

        XCTAssertEqual(shared.windows.count, 8)
        XCTAssertEqual(shared.windows[0], .init(key: "five_hour", percent: 1000, resetsAt: nil))
        XCTAssertEqual(shared.windows[1], .init(key: "seven_day", percent: 0, resetsAt: nil))
        XCTAssertEqual(shared.windows[2], .init(key: "weekly_scoped:Fable", percent: 12, resetsAt: now.addingTimeInterval(3600)))
        XCTAssertNil(shared.extraUsage)

        let fine = ClaudeUsageReading(windows: [.init(key: "five_hour", percent: 42, resetsAt: now)], extraUsage: .init(usedCents: 5, monthlyLimitCents: 100))
        XCTAssertEqual(ClaudeUsageSyncReport.shareable(fine, now: now), fine)
    }

    func testGrantsThatDontFitAreNotShared() {
        let tooFar = ClaudeResetGrantStatus(
            eligible: true,
            grants: [.init(id: "g1", resetsLeft: 1, endsAt: now.addingTimeInterval(401 * 86_400), clears: [])],
            nextGrantID: "g1"
        )
        XCTAssertNil(ClaudeUsageSyncReport.shareable(tooFar, now: now))
        XCTAssertEqual(ClaudeUsageSyncReport.shareable(nil, now: now), .init(checked: true, status: nil), "checked, outside the program")
    }
}
