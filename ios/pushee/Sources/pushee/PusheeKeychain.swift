import Foundation
import Security

/// Keychain storage for the device secret, device id, subscriber id and the
/// settings the Notification Service Extension needs
/// (docs/sdk-contract.md, Storage).
///
/// - Accessibility `AfterFirstUnlockThisDeviceOnly`: readable in the
///   background (and by the extension) while the phone is locked after the
///   first unlock; never restored onto another phone from a backup.
/// - Access group: the value of `PusheeKeychainAccessGroup` in Info.plist
///   (for example `$(AppIdentifierPrefix)com.acme.shared`), shared with the
///   extension through the Keychain Sharing capability. Without it, items go
///   to the app's default access group and the extension cannot read them.
///
/// The extension template (ios/NotificationServiceExtension) reads the same
/// service and account names.
enum PusheeKeychain {
    static let service = "dev.pushee.sdk"

    static var accessGroup: String? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "PusheeKeychainAccessGroup") as? String,
              !group.isEmpty, !group.contains("$(") else { return nil }
        return group
    }

    private static func query(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
    }

    /// Updates in place (moving the item into the configured access group if
    /// it lives elsewhere), or adds it. Never deletes first, so an existing
    /// secret is not lost when the add fails.
    static func write(_ key: String, _ value: String) -> Bool {
        var attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        if let group = accessGroup {
            attributes[kSecAttrAccessGroup as String] = group
        }
        var status = SecItemUpdate(query(key) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(key)
            add.merge(attributes) { _, new in new }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        if status == errSecMissingEntitlement, accessGroup != nil {
            // PusheeKeychainAccessGroup is set but the Keychain Sharing
            // capability is missing: keep the app working in the default
            // group (the extension then cannot report `received`). Once the
            // entitlement exists, the next write moves the item.
            attributes.removeValue(forKey: kSecAttrAccessGroup as String)
            status = SecItemUpdate(query(key) as CFDictionary, attributes as CFDictionary)
            if status == errSecItemNotFound {
                var add = query(key)
                add.merge(attributes) { _, new in new }
                status = SecItemAdd(add as CFDictionary, nil)
            }
        }
        return status == errSecSuccess
    }

    /// Searches every access group the app can use, so items written before
    /// an access group was configured are still found.
    static func read(_ key: String) -> String? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(_ key: String) {
        SecItemDelete(query(key) as CFDictionary)
    }
}
