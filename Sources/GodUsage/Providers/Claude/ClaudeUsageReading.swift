import Foundation

/// The typed, stable form of one Claude usage read: just the numbers the dashboard renders, nothing
/// else from the Anthropic response. Live reads go response body → reading → `lines()`, and a reading
/// shared from another Mac renders through the same `lines()`, so both always look the same.
///
/// The JSON form (see `encoder` / `decoder`) is also read by the teams backend, so its shape is a
/// contract: bump `schema` when it changes incompatibly.
struct ClaudeUsageReading: Codable, Equatable, Sendable {
    static let schema = 1

    /// One usage window. `key` is the Anthropic response key (`five_hour`, `seven_day`,
    /// `seven_day_sonnet`) or `weekly_scoped:<model display name>` for a per-model weekly limit from the
    /// `limits` array. `percent` is 0–100 as Anthropic reports it and can exceed 100 when over the limit.
    struct Window: Codable, Equatable, Sendable {
        var key: String
        var percent: Double
        var resetsAt: Date?

        private enum CodingKeys: String, CodingKey { case key, percent, resetsAt }

        init(key: String, percent: Double, resetsAt: Date?) {
            self.key = key
            self.percent = percent
            self.resetsAt = resetsAt
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            key = try container.decode(String.self, forKey: .key)
            percent = try container.decode(Double.self, forKey: .percent)
            resetsAt = try container.decodeIfPresent(Date.self, forKey: .resetsAt)
        }

        /// Always writes `resetsAt`, as `null` when unknown, so the wire shape has no missing keys.
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(key, forKey: .key)
            try container.encode(percent, forKey: .percent)
            try container.encode(resetsAt, forKey: .resetsAt)
        }
    }

    /// Pay-as-you-go spend beyond the plan, present only when extra usage is enabled. Whole cents,
    /// which is all the dashboard shows (the mapper always rounded to the cent).
    struct ExtraUsage: Codable, Equatable, Sendable {
        var usedCents: Int
        var monthlyLimitCents: Int?

        private enum CodingKeys: String, CodingKey { case usedCents, monthlyLimitCents }

        init(usedCents: Int, monthlyLimitCents: Int?) {
            self.usedCents = usedCents
            self.monthlyLimitCents = monthlyLimitCents
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            usedCents = try container.decode(Int.self, forKey: .usedCents)
            monthlyLimitCents = try container.decodeIfPresent(Int.self, forKey: .monthlyLimitCents)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(usedCents, forKey: .usedCents)
            try container.encode(monthlyLimitCents, forKey: .monthlyLimitCents)
        }
    }

    var schema: Int
    var windows: [Window]
    var extraUsage: ExtraUsage?

    private enum CodingKeys: String, CodingKey { case schema, windows, extraUsage }

    init(schema: Int = ClaudeUsageReading.schema, windows: [Window], extraUsage: ExtraUsage? = nil) {
        self.schema = schema
        self.windows = windows
        self.extraUsage = extraUsage
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schema = try container.decode(Int.self, forKey: .schema)
        windows = try container.decode([Window].self, forKey: .windows)
        extraUsage = try container.decodeIfPresent(ExtraUsage.self, forKey: .extraUsage)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schema, forKey: .schema)
        try container.encode(windows, forKey: .windows)
        try container.encode(extraUsage, forKey: .extraUsage)
    }

    // MARK: - Rendering

    /// The windows the dashboard renders, in row order. Keys not listed here (e.g. from a newer app)
    /// are kept in the reading but not rendered.
    static let renderedWindows: [(key: String, label: String, periodDurationMs: Int)] = [
        ("five_hour", "Session", MetricPeriod.sessionMs),
        ("seven_day", "Weekly", MetricPeriod.weekMs),
        ("seven_day_sonnet", "Sonnet", MetricPeriod.weekMs),
        (scopedKey(model: "Fable"), "Fable", MetricPeriod.weekMs)
    ]

    /// The per-model weekly limits read from the `limits` array, by `scope.model.display_name`.
    static let scopedWeeklyModels = ["Fable"]

    static func scopedKey(model: String) -> String { "weekly_scoped:\(model)" }

    func lines() -> [MetricLine] {
        var lines: [MetricLine] = []
        for rendered in Self.renderedWindows {
            guard let window = windows.first(where: { $0.key == rendered.key }) else { continue }
            lines.append(.progress(
                label: rendered.label,
                used: window.percent,
                limit: 100,
                format: .percent,
                resetsAt: window.resetsAt,
                periodDurationMs: rendered.periodDurationMs
            ))
        }
        if let extraUsage {
            let used = Double(extraUsage.usedCents) / 100
            if let limitCents = extraUsage.monthlyLimitCents, limitCents > 0 {
                lines.append(.progress(
                    label: "Extra usage spent",
                    used: used,
                    limit: Double(limitCents) / 100,
                    format: .dollars
                ))
            } else if used > 0 {
                // No monthly cap: an unbounded spend, carried raw so it formats through `MetricFormatter`
                // (compact like the spend tiles, e.g. "$1.2K spent") instead of a baked full-currency string.
                lines.append(.values(label: "Extra usage spent", values: [MetricValue(number: used, kind: .dollars)]))
            }
        }
        return lines
    }

    // MARK: - Parsing the Anthropic response

    /// Reads the fields the dashboard renders from a `/api/oauth/usage` response body. Missing or
    /// malformed windows are simply absent.
    init(body: [String: Any]) {
        var windows: [Window] = []
        for key in ["five_hour", "seven_day", "seven_day_sonnet"] {
            guard let object = body[key] as? [String: Any],
                  let percent = ProviderParse.number(object["utilization"])
            else { continue }
            windows.append(Window(key: key, percent: percent, resetsAt: ClaudeUsageMapper.resetDate(object["resets_at"])))
        }
        for model in Self.scopedWeeklyModels {
            if let window = Self.scopedWeeklyWindow(body["limits"], modelName: model) {
                windows.append(window)
            }
        }
        self.init(windows: windows, extraUsage: Self.extraUsage(body["extra_usage"]))
    }

    /// A model-scoped weekly limit from the `limits` array — `kind: "weekly_scoped"` with
    /// `scope.model.display_name` naming the model (e.g. "Fable"). Anthropic moved the per-model
    /// weekly windows off the legacy top-level `seven_day_<model>` keys (which now come back null)
    /// and into this array, so each scoped row is read by display name. `percent` is 0–100.
    /// The first matching entry wins.
    private static func scopedWeeklyWindow(_ limits: Any?, modelName: String) -> Window? {
        guard let array = limits as? [Any] else { return nil }
        for entry in array {
            guard let object = entry as? [String: Any],
                  object["kind"] as? String == "weekly_scoped",
                  let scope = object["scope"] as? [String: Any],
                  let model = scope["model"] as? [String: Any],
                  model["display_name"] as? String == modelName,
                  let percent = ProviderParse.number(object["percent"])
            else { continue }
            return Window(
                key: scopedKey(model: modelName),
                percent: percent,
                resetsAt: ClaudeUsageMapper.resetDate(object["resets_at"])
            )
        }
        return nil
    }

    private static func extraUsage(_ value: Any?) -> ExtraUsage? {
        guard let object = value as? [String: Any],
              object["is_enabled"] as? Bool == true,
              let used = ProviderParse.number(object["used_credits"]).flatMap(wholeCents)
        else { return nil }
        let limit = ProviderParse.number(object["monthly_limit"]).flatMap(wholeCents)
        return ExtraUsage(usedCents: used, monthlyLimitCents: limit)
    }

    /// Cents rounded to the whole cent, the same rounding `ProviderParse.centsToDollars` applies.
    private static func wholeCents(_ cents: Double) -> Int? {
        Int(exactly: cents.rounded())
    }

    // MARK: - JSON

    /// The one JSON encoding for readings: ISO 8601 dates with milliseconds, sorted keys.
    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(GodUsageISO8601.string(from: date))
        }
        return encoder
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            guard let date = GodUsageISO8601.date(from: text) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO 8601 date: \(text)")
            }
            return date
        }
        return decoder
    }

    func encoded() throws -> Data { try Self.encoder.encode(self) }

    static func decode(_ data: Data) throws -> ClaudeUsageReading { try decoder.decode(Self.self, from: data) }
}
