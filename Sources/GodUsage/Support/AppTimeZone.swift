import Foundation

/// The time zone the app's days run in: the team's (see docs/teams.md), else the Mac's.
///
/// Each team has a time zone, Europe/Rome unless an owner changed it. This Mac counts usage by day,
/// and a day belongs to every team it is shared with, so the Mac counts in one zone: the zone of the
/// team it joined first. Teams in different zones then disagree, and Settings says so. Without a
/// team, days follow the Mac's own zone, as before.
///
/// The zone is applied process-wide through `NSTimeZone.default`, which `Calendar.current` and every
/// `DateFormatter` follow. `TimeZone.current` and a date format style's default zone don't: code
/// that needs the zone reads `AppTimeZone.zone`, and day labels use `inAppTimeZone()`.
enum AppTimeZone {
    /// The last team zone adopted, so the right days apply from launch, before the teams load.
    static let defaultsKey = "teamTimeZone"

    /// The zone the app's days run in right now.
    static var zone: TimeZone { NSTimeZone.default }

    /// The zone of the team this account joined first, or nil without teams. Teams from an older
    /// server carry no zone and don't count.
    static func teamZoneIdentifier(for teams: [TeamSummary]) -> String? {
        teams.filter { $0.timeZone != nil }
            .min { ($0.joinedAt ?? "", $0.id) < ($1.joinedAt ?? "", $1.id) }?
            .timeZone
    }

    /// True when the teams don't share one zone, so some of them see this Mac's days shifted.
    static func teamsDisagree(_ teams: [TeamSummary]) -> Bool {
        Set(teams.compactMap(\.timeZone)).count > 1
    }

    /// Adopts `identifier` (nil follows the Mac), remembers it for the next launch, and applies it.
    /// Returns true when the zone the days run in changed.
    @discardableResult
    static func adopt(_ identifier: String?, defaults: UserDefaults = .standard) -> Bool {
        if let identifier {
            defaults.set(identifier, forKey: defaultsKey)
        } else {
            defaults.removeObject(forKey: defaultsKey)
        }
        return apply(defaults: defaults)
    }

    /// Applies the remembered zone. Called at launch and when the Mac's own zone changes: following
    /// the Mac means re-reading its zone, because `NSTimeZone.default` keeps the zone it was given.
    /// Returns true when the zone the days run in changed.
    @discardableResult
    static func apply(defaults: UserDefaults = .standard) -> Bool {
        NSTimeZone.resetSystemTimeZone()
        let zone = resolve(defaults.string(forKey: defaultsKey))
        guard zone.identifier != NSTimeZone.default.identifier else { return false }
        NSTimeZone.default = zone
        AppLog.info(.lifecycle, "days run in \(zone.identifier)")
        return true
    }

    /// The zone `identifier` names, or the Mac's when it is nil. One this Mac doesn't know (its zone
    /// database renamed it) also falls back to the Mac's, and is logged.
    static func resolve(_ identifier: String?, system: TimeZone = NSTimeZone.system) -> TimeZone {
        guard let identifier, !identifier.isEmpty else { return system }
        guard let zone = TimeZone(identifier: identifier) else {
            AppLog.error(.lifecycle, "unknown team time zone \(identifier); days follow the Mac's (\(system.identifier))")
            return system
        }
        return zone
    }

    /// The zones an owner can pick for a team, by identifier.
    static var choices: [String] { TimeZone.knownTimeZoneIdentifiers.sorted() }
}

extension Date.FormatStyle {
    /// This style in the app's time zone (`AppTimeZone`). A date format's own default is the Mac's
    /// zone, which doesn't follow the team's: with the Mac west of it, a day key parsed at the
    /// team's midnight would read as the day before.
    func inAppTimeZone() -> Self {
        var style = self
        style.timeZone = AppTimeZone.zone
        return style
    }
}
