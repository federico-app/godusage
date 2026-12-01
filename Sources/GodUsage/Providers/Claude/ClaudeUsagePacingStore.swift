import Foundation

/// The usage pacing one Claude card carries across launches: the last good usage read, the 429
/// cooldown, and the hourly reset-grants answer. Without it every relaunch (a Sparkle update, a dev
/// build) read live usage straight away, ignoring both the 15-minute floor and an active
/// `Retry-After`, and a 429 then showed a bare badge instead of the last bars.
///
/// Each part names the login it belongs to by `ClaudeProvider.credentialFingerprint` (a hash of the
/// token pair, never a token), so a restored part is only used for that same login.
struct ClaudeUsagePacingState: Codable, Equatable, Sendable {
    struct Usage: Codable, Equatable, Sendable {
        var credentialFingerprint: Data
        /// The last good read's meters (plus its Rate Limit Resets row); nil before the first good read.
        var lines: [MetricLine]?
        var fetchedAt: Date?
        var rateLimitedUntil: Date?
        var consecutiveRateLimits: Int
    }

    struct ResetGrants: Codable, Equatable, Sendable {
        var credentialFingerprint: Data
        var checkedAt: Date
        var status: ClaudeResetGrantStatus?
    }

    var usage: Usage?
    var resetGrants: ResetGrants?

    var isEmpty: Bool { usage == nil && resetGrants == nil }
}

/// One small JSON file per Claude card under `Application Support/GodUsage/claude-usage-pacing/`,
/// named by a hash of the card's provider id so extra account cards never share a file. It is a local
/// cache: an unreadable file is logged and ignored, and the card starts fresh.
struct ClaudeUsagePacingStore: Sendable {
    private struct File: Codable {
        var schemaVersion: Int
        var cardID: String
        var state: ClaudeUsagePacingState
    }

    private static let schemaVersion = 1

    var directory: URL

    init(directory: URL = ClaudeUsagePacingStore.defaultDirectory) {
        self.directory = directory
    }

    func load(cardID: String) -> ClaudeUsagePacingState? {
        let url = fileURL(cardID: cardID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
            guard file.schemaVersion == Self.schemaVersion, file.cardID == cardID else {
                AppLog.warn(LogTag.plugin("claude"), "usage pacing cache for \(cardID) has another format; starting fresh")
                return nil
            }
            return file.state
        } catch {
            AppLog.warn(LogTag.plugin("claude"), "usage pacing cache for \(cardID) could not be read; starting fresh: \(error.localizedDescription)")
            return nil
        }
    }

    /// Writes the state, or removes the file when nothing is left to carry over.
    func save(_ state: ClaudeUsagePacingState, cardID: String) {
        let url = fileURL(cardID: cardID)
        do {
            if state.isEmpty {
                guard FileManager.default.fileExists(atPath: url.path) else { return }
                try FileManager.default.removeItem(at: url)
                return
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = File(schemaVersion: Self.schemaVersion, cardID: cardID, state: state)
            try JSONEncoder().encode(file).write(to: url, options: .atomic)
        } catch {
            AppLog.warn(LogTag.plugin("claude"), "usage pacing cache for \(cardID) could not be saved: \(error.localizedDescription)")
        }
    }

    func fileURL(cardID: String) -> URL {
        directory.appendingPathComponent("\(JSONLScanCachePaths.stableFingerprint(cardID)).json")
    }

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GodUsage/claude-usage-pacing", isDirectory: true)
    }
}
