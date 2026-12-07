// Pushee Notification Service Extension for Flutter apps.
//
// Copy this file into your Notification Service Extension target (Xcode:
// File > New > Target > Notification Service Extension, then replace the
// generated NotificationService.swift with this file). It has no
// dependencies besides the iOS SDK.
//
// It does the jobs docs/sdk-contract.md gives the extension:
//   1. downloads `pushee.image` and attaches it,
//   2. registers a UNNotificationCategory for `pushee.actions` (the payload
//      has no aps.category) and sets the content's categoryIdentifier,
//   3. reports `received` (the only place it can be reported for a push that
//      arrives while the app is not in the foreground),
//   4. applies `pushee.badge_increment` to the badge count it shares with the
//      app (never below 0) and sets the content's badge; `aps.badge` (badge
//      set / clear) is recorded as the new count.
//
// Requirements (see the README, "Rich push on iOS"):
//   - The app and the extension share a Keychain access group (Keychain
//     Sharing capability on both targets), and both Info.plists contain
//     `PusheeKeychainAccessGroup` = that group, e.g.
//     `$(AppIdentifierPrefix)com.acme.shared`. The Flutter plugin stores the
//     app key, subscriber id and device secret there.
//   - The extension's deployment target is iOS 15 or later.
//   - Badge increments: the app and the extension share an App Group (App
//     Groups capability on both targets), and both Info.plists contain
//     `PusheeAppGroup` = that group, e.g. `group.com.acme.app`. Without it the
//     extension counts on its own and `Pushee.setBadgeCount` cannot reset it.

import Foundation
import Security
import UserNotifications

class NotificationService: UNNotificationServiceExtension {
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var content: UNMutableNotificationContent?

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        self.contentHandler = contentHandler
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
            contentHandler(request.content)
            return
        }
        self.content = content
        let pushee = content.userInfo["pushee"] as? [String: Any] ?? [:]
        let group = DispatchGroup()

        // Badge option `increment`: only the extension knows the running count.
        if let badge = PusheeExtension.applyBadge(userInfo: content.userInfo) {
            content.badge = NSNumber(value: badge)
        }

        if let actions = pushee["actions"] as? [[String: Any]], !actions.isEmpty {
            group.enter()
            PusheeExtension.registerCategory(for: actions) { identifier in
                DispatchQueue.main.async {
                    if let identifier = identifier { content.categoryIdentifier = identifier }
                    group.leave()
                }
            }
        }

        if let image = pushee["image"] as? String, let url = URL(string: image), url.scheme == "https" {
            group.enter()
            PusheeExtension.downloadAttachment(url) { attachment in
                DispatchQueue.main.async {
                    if let attachment = attachment { content.attachments = [attachment] }
                    group.leave()
                }
            }
        }

        if let id = pushee["id"] as? String {
            group.enter()
            PusheeExtension.reportReceived(notificationId: id) { group.leave() }
        }

        group.notify(queue: .main) { [weak self] in self?.deliver() }
    }

    override func serviceExtensionTimeWillExpire() {
        deliver()
    }

    private func deliver() {
        guard let handler = contentHandler, let content = content else { return }
        contentHandler = nil
        handler(content)
    }
}

enum PusheeExtension {
    /// Must match the Flutter plugin's PusheeKeychain.
    static let keychainService = "dev.pushee.sdk"
    static let categoryPrefix = "pushee:"
    static let maxCategories = 32
    /// Same key and JSON encoding as the plugin (and the Swift SDK).
    static let badgeKey = "pushee.badgeCount"

    /// Applies the push's badge to the count shared with the app (App Group
    /// `PusheeAppGroup`) and returns the badge to show; nil when the push
    /// says nothing about the badge.
    static func applyBadge(userInfo: [AnyHashable: Any]) -> Int? {
        var defaults = UserDefaults.standard
        if let group = Bundle.main.object(forInfoDictionaryKey: "PusheeAppGroup") as? String,
           !group.isEmpty, let suite = UserDefaults(suiteName: group) {
            defaults = suite
        }
        var current = defaults.integer(forKey: badgeKey)
        if let data = defaults.data(forKey: badgeKey),
           let value = try? JSONDecoder().decode(Int.self, from: data) {
            current = value
        }
        guard let badge = badgeCount(current: current, userInfo: userInfo) else { return nil }
        defaults.set(try? JSONEncoder().encode(badge), forKey: badgeKey)
        return badge
    }

    /// `pushee.badge_increment` added to [current] (never below 0), else
    /// `aps.badge` (never below 0), else nil.
    static func badgeCount(current: Int, userInfo: [AnyHashable: Any]) -> Int? {
        let pushee = userInfo["pushee"] as? [String: Any]
        if let increment = integer(pushee?["badge_increment"]) {
            let (sum, overflow) = current.addingReportingOverflow(increment)
            return overflow ? (increment > 0 ? Int.max : 0) : max(0, sum)
        }
        let aps = userInfo["aps"] as? [String: Any]
        if let badge = integer(aps?["badge"]) { return max(0, badge) }
        return nil
    }

    private static func integer(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    /// One category per distinct set of action ids, e.g. `pushee:track|dismiss`.
    /// Actions open the app (`.foreground`) so the tap reaches the Dart layer.
    static func registerCategory(for raw: [[String: Any]], completion: @escaping (String?) -> Void) {
        let actions: [UNNotificationAction] = raw.prefix(3).compactMap { item in
            guard let id = item["id"] as? String, let title = item["title"] as? String,
                  !id.isEmpty, !title.isEmpty else { return nil }
            return UNNotificationAction(identifier: id, title: title, options: [.foreground])
        }
        guard !actions.isEmpty else { completion(nil); return }
        let identifier = categoryPrefix + actions.map(\.identifier).joined(separator: "|")
        let category = UNNotificationCategory(identifier: identifier, actions: actions,
                                              intentIdentifiers: [], options: [])
        let center = UNUserNotificationCenter.current()
        center.getNotificationCategories { existing in
            var categories = existing.filter { $0.identifier != identifier }
            let ours = categories.filter { $0.identifier.hasPrefix(categoryPrefix) }
            if ours.count >= maxCategories, let oldest = ours.first {
                categories.remove(oldest)
            }
            categories.insert(category)
            center.setNotificationCategories(categories)
            completion(identifier)
        }
    }

    static func downloadAttachment(_ url: URL, completion: @escaping (UNNotificationAttachment?) -> Void) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        URLSession(configuration: config).downloadTask(with: url) { location, response, _ in
            guard let location = location,
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                completion(nil)
                return
            }
            let ext: String
            switch http.mimeType {
            case "image/png": ext = "png"
            case "image/gif": ext = "gif"
            case "image/webp": ext = "webp"
            case "image/heic": ext = "heic"
            default: ext = url.pathExtension.isEmpty ? "jpg" : url.pathExtension
            }
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
            do {
                try FileManager.default.moveItem(at: location, to: file)
                completion(try UNNotificationAttachment(identifier: "pushee-image", url: file))
            } catch {
                completion(nil)
            }
        }.resume()
    }

    /// `POST /api/v1/sdk/events` with `type: received`, short timeout. Never
    /// logs the secret, the app key or the token.
    static func reportReceived(notificationId: String, completion: @escaping () -> Void) {
        // Pushee.setConsentGiven(false): the app sends nothing, so neither
        // does the extension.
        guard keychain("consent_given") != "false",
              let appKey = keychain("app_key"),
              let subscriber = keychain("subscriber_id"),
              let secret = keychain("device_secret"),
              let url = URL(string: "https://pushee.io/api/v1/sdk/events") else {
            completion()
            return
        }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(appKey, forHTTPHeaderField: "X-Pushee-App-Key")
        request.setValue(secret, forHTTPHeaderField: "X-Pushee-Device-Secret")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "subscriber": subscriber,
            "notification": notificationId,
            "type": "received",
        ])
        URLSession(configuration: .ephemeral).dataTask(with: request) { _, _, _ in
            // 204 or a failure: events may be lost (docs/sdk-contract.md rule 15).
            completion()
        }.resume()
    }

    /// Reads an item the Flutter plugin wrote, in any access group this
    /// extension can use.
    static func keychain(_ key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
