import Foundation

/// Detects `apns_environment` (docs/sdk-contract.md rule 9) from the
/// `aps-environment` entitlement in the embedded provisioning profile:
/// `development` means `sandbox`. App Store builds carry no
/// `embedded.mobileprovision` and use `production`; TestFlight and ad-hoc
/// distribution profiles say `production`. Override with
/// `Pushee.init(..., apnsEnvironment:)` if this guess is wrong for a build.
enum PusheeApnsEnvironment {
    static func detect() -> String {
        #if targetEnvironment(simulator)
        return "sandbox"
        #else
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>") else {
            return "production"
        }
        let xml = Data(text[start.lowerBound..<end.upperBound].utf8)
        guard let plist = try? PropertyListSerialization.propertyList(from: xml, format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let environment = entitlements["aps-environment"] as? String else {
            return "production"
        }
        return environment == "development" ? "sandbox" : "production"
        #endif
    }
}
