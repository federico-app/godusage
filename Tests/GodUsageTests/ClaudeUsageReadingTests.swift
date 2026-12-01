import XCTest
@testable import GodUsage

/// `ClaudeUsageReading` is the one path from an Anthropic usage response to the Claude rows, shared by
/// live reads and readings from other Macs. The golden expectations below were captured from the mapper
/// before it was routed through the reading, so these pin the rendering to what it always was.
final class ClaudeUsageReadingTests: XCTestCase {
    private func date(_ iso: String) -> Date { GodUsageISO8601.date(from: iso)! }

    private func body(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private func mapperLines(_ json: String) throws -> [MetricLine] {
        let response = HTTPResponse(statusCode: 200, headers: [:], body: Data(json.utf8))
        return try ClaudeUsageMapper.mapUsageResponse(response, credentials: ClaudeOAuth(subscriptionType: "max")).lines
    }

    /// Both the reading and the mapper render exactly `expected` for `json`.
    private func assertGolden(_ json: String, _ expected: [MetricLine], file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(ClaudeUsageReading(body: try body(json)).lines(), expected, "reading", file: file, line: line)
        XCTAssertEqual(try mapperLines(json), expected, "mapper", file: file, line: line)
    }

    private func percentRow(_ label: String, _ used: Double, _ resetsAt: Date?, weekly: Bool = true) -> MetricLine {
        .progress(
            label: label, used: used, limit: 100, format: .percent, resetsAt: resetsAt,
            periodDurationMs: weekly ? MetricPeriod.weekMs : MetricPeriod.sessionMs
        )
    }

    // MARK: - Golden rendering

    func testNormalResponse() throws {
        try assertGolden("""
        {
          "five_hour": { "utilization": 10, "resets_at": "2099-01-01T00:00:00.000Z" },
          "seven_day": { "utilization": 20.5, "resets_at": "2099-01-08T00:00:00.000Z" },
          "seven_day_sonnet": { "utilization": 5, "resets_at": "2099-01-08T00:00:00.000Z" },
          "seven_day_opus": null,
          "extra_usage": { "is_enabled": true, "used_credits": 500, "monthly_limit": 1000 }
        }
        """, [
            percentRow("Session", 10, date("2099-01-01T00:00:00.000Z"), weekly: false),
            percentRow("Weekly", 20.5, date("2099-01-08T00:00:00.000Z")),
            percentRow("Sonnet", 5, date("2099-01-08T00:00:00.000Z")),
            .progress(label: "Extra usage spent", used: 5, limit: 10, format: .dollars)
        ])
    }

    func testMissingAndMalformedWindowsAreSkipped() throws {
        try assertGolden("""
        { "five_hour": { "utilization": 3 }, "seven_day": null, "seven_day_sonnet": { "resets_at": "2099-01-01T00:00:00Z" } }
        """, [percentRow("Session", 3, nil, weekly: false)])
        try assertGolden("{}", [])
    }

    func testNullAndEmptyResetsAreNil() throws {
        try assertGolden("""
        { "five_hour": { "utilization": 0, "resets_at": null }, "seven_day": { "utilization": 1, "resets_at": "  " } }
        """, [percentRow("Session", 0, nil, weekly: false), percentRow("Weekly", 1, nil)])
    }

    func testNumericResetsAndStringPercent() throws {
        try assertGolden("""
        { "five_hour": { "utilization": "12.5", "resets_at": 2099010100 },
          "seven_day": { "utilization": 7, "resets_at": "2099-06-01T12:00:00.123456" } }
        """, [
            percentRow("Session", 12.5, Date(timeIntervalSince1970: 2_099_010_100), weekly: false),
            percentRow("Weekly", 7, date("2099-06-01T12:00:00.123Z"))
        ])
    }

    func testScopedWeeklyLimitsReadFableOnlyAndFirstMatchWins() throws {
        try assertGolden("""
        {
          "seven_day_sonnet": null,
          "limits": [
            { "kind": "session", "percent": 10, "resets_at": "2099-01-01T00:00:00.000Z" },
            { "kind": "weekly_scoped", "percent": 40, "scope": { "model": { "display_name": "Opus" } } },
            { "kind": "weekly_scoped", "percent": 7, "resets_at": "2099-01-08T00:00:00.000Z",
              "scope": { "model": { "display_name": "Fable", "id": null }, "surface": null } },
            { "kind": "weekly_scoped", "percent": 99, "scope": { "model": { "display_name": "Fable" } } }
          ]
        }
        """, [percentRow("Fable", 7, date("2099-01-08T00:00:00.000Z"))])
    }

    func testOverLimitPercentIsKeptAsIs() throws {
        try assertGolden("""
        { "five_hour": { "utilization": 112.5 }, "seven_day": { "utilization": 100 },
          "limits": [ { "kind": "weekly_scoped", "percent": 130, "scope": { "model": { "display_name": "Fable" } } } ] }
        """, [
            percentRow("Session", 112.5, nil, weekly: false),
            percentRow("Weekly", 100, nil),
            percentRow("Fable", 130, nil)
        ])
    }

    func testExtraUsageVariants() throws {
        // Disabled.
        try assertGolden(#"{"extra_usage":{"is_enabled":false,"used_credits":500,"monthly_limit":1000}}"#, [])
        // Enabled, no cap: an unbounded values row.
        try assertGolden(#"{"extra_usage":{"is_enabled":true,"used_credits":123456}}"#, [
            .values(label: "Extra usage spent", values: [MetricValue(number: 1234.56, kind: .dollars)])
        ])
        // Enabled, zero cap and nothing spent: no row.
        try assertGolden(#"{"extra_usage":{"is_enabled":true,"used_credits":0,"monthly_limit":0}}"#, [])
        // Fractional cents round to the cent, as before.
        try assertGolden(#"{"extra_usage":{"is_enabled":true,"used_credits":250.6,"monthly_limit":"5000"}}"#, [
            .progress(label: "Extra usage spent", used: 2.51, limit: 50, format: .dollars)
        ])
        // Missing spend: no row.
        try assertGolden(#"{"extra_usage":{"is_enabled":true,"monthly_limit":5000}}"#, [])
    }

    // MARK: - JSON

    private var sample: ClaudeUsageReading {
        ClaudeUsageReading(
            windows: [
                .init(key: "five_hour", percent: 12.5, resetsAt: date("2099-01-01T05:00:00.250Z")),
                .init(key: "seven_day", percent: 40, resetsAt: nil),
                .init(key: "weekly_scoped:Fable", percent: 7, resetsAt: date("2099-01-08T00:00:00Z"))
            ],
            extraUsage: .init(usedCents: 500, monthlyLimitCents: nil)
        )
    }

    func testJSONRoundTrip() throws {
        let reading = sample
        let decoded = try ClaudeUsageReading.decode(try reading.encoded())
        XCTAssertEqual(decoded, reading)
        XCTAssertEqual(decoded.lines(), reading.lines())

        let live = ClaudeUsageReading(body: try body("""
        { "five_hour": { "utilization": 3, "resets_at": "2099-06-01T12:00:00.123456" },
          "extra_usage": { "is_enabled": true, "used_credits": 1, "monthly_limit": 2 } }
        """))
        XCTAssertEqual(try ClaudeUsageReading.decode(try live.encoded()), live)
    }

    func testEncodedJSONMatchesTheDocumentedShape() throws {
        let json = String(decoding: try sample.encoded(), as: UTF8.self)
        XCTAssertEqual(json, #"{"extraUsage":{"monthlyLimitCents":null,"usedCents":500},"schema":1,"windows":["#
            + #"{"key":"five_hour","percent":12.5,"resetsAt":"2099-01-01T05:00:00.250Z"},"#
            + #"{"key":"seven_day","percent":40,"resetsAt":null},"#
            + #"{"key":"weekly_scoped:Fable","percent":7,"resetsAt":"2099-01-08T00:00:00.000Z"}]}"#)

        let noExtra = ClaudeUsageReading(windows: [])
        XCTAssertEqual(String(decoding: try noExtra.encoded(), as: UTF8.self), #"{"extraUsage":null,"schema":1,"windows":[]}"#)
    }

    func testUnknownKeysAndFieldsAreIgnored() throws {
        let json = """
        { "schema": 2, "future": true,
          "windows": [
            { "key": "seven_day_mythos", "percent": 50, "resetsAt": null },
            { "key": "weekly_scoped:Opus", "percent": 30, "resetsAt": null },
            { "key": "five_hour", "percent": 9, "resetsAt": "2099-01-01T00:00:00Z", "color": "red" }
          ],
          "extraUsage": { "usedCents": 0, "currency": "EUR" } }
        """
        let reading = try ClaudeUsageReading.decode(Data(json.utf8))
        XCTAssertEqual(reading.schema, 2)
        XCTAssertEqual(reading.windows.count, 3)
        XCTAssertNil(reading.extraUsage?.monthlyLimitCents)
        XCTAssertEqual(reading.lines(), [percentRow("Session", 9, date("2099-01-01T00:00:00Z"), weekly: false)])
    }

    func testInvalidDateFailsToDecode() {
        let json = #"{"schema":1,"windows":[{"key":"five_hour","percent":1,"resetsAt":"yesterday"}],"extraUsage":null}"#
        XCTAssertThrowsError(try ClaudeUsageReading.decode(Data(json.utf8)))
    }
}
