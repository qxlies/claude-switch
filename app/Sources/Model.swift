import Foundation
import SwiftUI

/// Mirrors `claude-switch status --json`.
struct Status: Decodable, Equatable {
    var version: String
    var currentAccount: String?
    var currentProfile: String?
    var workspace: Workspace?
    var mismatch: Bool
    /// "account", "organization" or "strays" (see the script's mismatch_reason)
    var mismatchReason: String?
    var busy: Bool
    var appMode: String?
    var tokensToday: Int?
    var home: String?
    var profiles: [Profile]

    var active: Profile? { profiles.first { $0.active } }

    /// Title and hint for the "move chats" banner.
    var mismatchText: (title: String, detail: String) {
        switch mismatchReason {
        case "organization":
            return ("Claude switched this account's organization", "Your chats are still in the old one. Move them to where Claude looks now.")
        case "strays":
            let n = workspace?.strayChats ?? 0
            return ("\(n) chat\(n == 1 ? " was" : "s were") saved elsewhere",
                    "They were written under another account or organization. Bring them back into the shared workspace.")
        default:
            return ("Chats are under another account", "You signed in without Claude Switch. Move the shared workspace to this account.")
        }
    }
}

struct Workspace: Decodable, Equatable {
    var acct: String
    var org: String
    var chats: Int
    var cowork: Int
    var lastActivity: Double?
    var strayChats: Int?
}

struct Profile: Decodable, Identifiable, Hashable {
    var name: String
    var accountUuid: String
    var orgUuid: String
    var addedAt: String?
    var active: Bool
    var hasSavedSignIn: Bool
    var holdsWorkspace: Bool
    var usage: Usage?
    /// File holding this account's encrypted sign-in (used only by the opt-in live usage)
    var signInFile: String?

    var id: String { name }

    var stateLabel: String {
        if active { return "Signed in" }
        return hasSavedSignIn ? "Ready to switch" : "Needs sign-in"
    }
}

struct Usage: Decodable, Hashable {
    var fiveHour: Double?
    var weekly: Double?
    var at: Double?
    /// "live" (fetched by Claude Switch) or "claude" (Claude Desktop's own history)
    var source: String?
    var fiveHourResetsAt: Double?
    var weeklyResetsAt: Double?
    var history: [UsagePoint]

    var updated: Date? { at.map { Date(timeIntervalSince1970: $0 / 1000) } }
    var isLive: Bool { source == "live" }
    var fiveHourResets: Date? { fiveHourResetsAt.map { Date(timeIntervalSince1970: $0 / 1000) } }
    var weeklyResets: Date? { weeklyResetsAt.map { Date(timeIntervalSince1970: $0 / 1000) } }

    /// The 5-hour window has rolled over since the reading (known exactly for live readings).
    var fiveHourIsStale: Bool {
        if let reset = fiveHourResets { return Date() >= reset }
        guard let updated else { return true }
        return Date().timeIntervalSince(updated) > 5 * 3600
    }

    var weeklyIsStale: Bool {
        if let reset = weeklyResets { return Date() >= reset }
        return false
    }

    /// How old a reading can get before the UI calls it out.
    var isOld: Bool { updated.map { Date().timeIntervalSince($0) > 30 * 60 } ?? true }
}

struct UsagePoint: Decodable, Hashable {
    var t: Double
    var fiveHour: Double?
    var weekly: Double?
}

// MARK: - Formatting

enum Fmt {
    static func relative(_ date: Date?) -> String {
        guard let date else { return "never" }
        if Date().timeIntervalSince(date) < 60 { return "just now" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f.localizedString(for: date, relativeTo: Date())
    }

    static func relative(ms: Double?) -> String {
        relative(ms.map { Date(timeIntervalSince1970: $0 / 1000) })
    }

    /// "resets in 2 hr 5 min" / "resets Fri 14:00"
    static func resets(_ date: Date?) -> String? {
        guard let date, date > Date() else { return nil }
        let left = date.timeIntervalSinceNow
        if left < 24 * 3600 {
            let f = DateComponentsFormatter()
            f.allowedUnits = left < 3600 ? [.minute] : [.hour, .minute]
            f.unitsStyle = .short
            return f.string(from: max(60, left)).map { "resets in \($0)" }
        }
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("EEE HH:mm")
        return "resets \(f.string(from: date))"
    }

    static func compact(_ n: Int?) -> String {
        guard let n else { return "0" }
        switch n {
        case 1_000_000...: return String(format: "%.1fM", Double(n) / 1_000_000)
        case 1_000...: return String(format: "%.1fK", Double(n) / 1_000)
        default: return "\(n)"
        }
    }

    static func shortID(_ s: String) -> String { String(s.prefix(8)) }
}

// MARK: - Colors

enum Palette {
    static let claude = Color(red: 0.851, green: 0.467, blue: 0.341)   // #D97757
    static let claudeDeep = Color(red: 0.757, green: 0.333, blue: 0.188)

    static func usage(_ pct: Double?) -> Color {
        guard let pct else { return .secondary }
        switch pct {
        case ..<60: return Color(red: 0.20, green: 0.78, blue: 0.45)
        case ..<85: return Color(red: 1.00, green: 0.62, blue: 0.20)
        default: return Color(red: 1.00, green: 0.30, blue: 0.30)
        }
    }

    /// Stable, pleasant hue per profile name.
    static func avatar(_ name: String) -> (Color, Color) {
        var h: UInt64 = 1469598103934665603
        for b in name.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        let hue = Double(h % 360) / 360
        return (Color(hue: hue, saturation: 0.55, brightness: 0.98),
                Color(hue: (hue + 0.08).truncatingRemainder(dividingBy: 1), saturation: 0.75, brightness: 0.78))
    }
}
