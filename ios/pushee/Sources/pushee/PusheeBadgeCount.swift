import Foundation

/// The badge count shared with the Notification Service Extension through the
/// App Group named by `PusheeAppGroup` in the app's Info.plist (the extension
/// uses the same key in its own Info.plist). A push with the badge option
/// `increment` carries `pushee.badge_increment`; the extension adds it to this
/// count (never below 0). `Pushee.setBadgeCount` resets it.
///
/// Same key and encoding (JSON) as the Swift SDK: `pushee.badgeCount`.
enum PusheeBadgeCount {
    static let storageKey = "pushee.badgeCount"
    static let appGroupInfoKey = "PusheeAppGroup"

    /// The App Group suite when configured, else the app's own defaults (then
    /// the extension cannot see what the app stored).
    static func store(bundle: Bundle = .main) -> UserDefaults {
        if let group = bundle.object(forInfoDictionaryKey: appGroupInfoKey) as? String,
           !group.isEmpty, let suite = UserDefaults(suiteName: group) {
            return suite
        }
        return .standard
    }

    static func current(in defaults: UserDefaults) -> Int {
        if let data = defaults.data(forKey: storageKey),
           let value = try? JSONDecoder().decode(Int.self, from: data) {
            return value
        }
        return defaults.integer(forKey: storageKey)
    }

    static func set(_ count: Int, in defaults: UserDefaults) {
        let value = max(0, count)
        defaults.set(try? JSONEncoder().encode(value), forKey: storageKey)
    }
}
