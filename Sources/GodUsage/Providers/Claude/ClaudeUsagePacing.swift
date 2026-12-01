import Foundation

/// How often GodUsage may call Claude's `/api/oauth/usage`.
///
/// Anthropic counts that endpoint per account, and several people often share one account (each
/// running GodUsage, plus Claude Code). A 5-minute poll from each of them kept accounts blocked for
/// hours, because every hourly retry after a `Retry-After: 3600` drew another hour. So Claude reads
/// live usage less often than the app-wide refresh, and stretches the wait when 429s repeat.
enum ClaudeUsagePacing {
    /// Least time between automatic live-usage calls after a successful one. The refresh loop ticks
    /// every 5 minutes and drifts by a few seconds per pass, so the floor sits just under 15 minutes:
    /// the call lands on every third tick instead of slipping to the fourth.
    static let minimumInterval: TimeInterval = 15 * 60 - 30

    /// Cooldown after a 429 that carries no usable `Retry-After`.
    static let defaultCooldown: TimeInterval = 5 * 60

    /// Each further 429 in a row adds this share of the base cooldown, up to `maximumMultiplier`.
    static let backoffStep = 0.5
    static let maximumMultiplier = 2.0

    /// The cooldown for the `consecutive`-th 429 in a row (1 for the first). The first honors
    /// Anthropic's `Retry-After` as is; later ones wait 1.5×, then 2× it, so an account that is still
    /// blocked gets fewer probes and the block can lapse.
    static func cooldown(retryAfterSeconds: Int?, consecutive: Int) -> TimeInterval {
        let base = retryAfterSeconds.map(TimeInterval.init) ?? defaultCooldown
        let multiplier = min(maximumMultiplier, 1 + backoffStep * Double(max(0, consecutive - 1)))
        return base * multiplier
    }
}
