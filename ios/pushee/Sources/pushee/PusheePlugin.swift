import Flutter
import UIKit
import UserNotifications

/// iOS side of the Pushee plugin. The Dart layer owns HTTP; this class owns
/// the APNs token, the permission prompt, the notification delegate and the
/// Keychain.
public class PusheePlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "dev.pushee/pushee", binaryMessenger: registrar.messenger())
        let events = FlutterEventChannel(name: "dev.pushee/pushee_events", binaryMessenger: registrar.messenger())
        let instance = PusheePlugin()
        registrar.addMethodCallDelegate(instance, channel: channel)
        registrar.addApplicationDelegate(instance)
        events.setStreamHandler(instance)
        PusheeNotificationCenter.shared.channel = channel
        PusheeNotificationCenter.shared.install()
    }

    /// Installs Pushee's notification delegate. Call it from
    /// `application(_:didFinishLaunchingWithOptions:)` so a tap that launches
    /// the app is not missed.
    @objc public static func configure() {
        PusheeNotificationCenter.shared.install()
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any]
        switch call.method {
        case "initialize":
            PusheeNotificationCenter.shared.install()
            // An APNs token is issued without notification permission, so the
            // device can register (with notifications_enabled false) at once.
            UIApplication.shared.registerForRemoteNotifications()
            notificationsEnabled { enabled in
                result(PusheePlugin.platformInfo(notificationsEnabled: enabled))
            }
        case "getToken":
            result(PusheeNotificationCenter.shared.latestToken)
        case "rotateToken":
            // iOS cannot be forced to issue a new APNs token.
            result(nil)
        case "requestPermission":
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in
                self.notificationsEnabled { enabled in
                    DispatchQueue.main.async {
                        UIApplication.shared.registerForRemoteNotifications()
                        result(enabled)
                    }
                }
            }
        case "notificationsEnabled":
            notificationsEnabled { enabled in DispatchQueue.main.async { result(enabled) } }
        case "secureWrite":
            guard let key = args?["key"] as? String, let value = args?["value"] as? String else {
                result(FlutterError(code: "bad_args", message: "key and value are required", details: nil))
                return
            }
            result(PusheeKeychain.write(key, value))
        case "secureRead":
            guard let key = args?["key"] as? String else { result(nil); return }
            result(PusheeKeychain.read(key))
        case "secureDelete":
            if let key = args?["key"] as? String { PusheeKeychain.delete(key) }
            result(nil)
        case "setupDefaultLiveActivities":
            setupDefaultLiveActivities(result)
        case "openUrl":
            // In-app message buttons (open_url, deep_link): Safari, another
            // app, or this app's own URL scheme / universal links.
            guard let string = args?["url"] as? String, let url = URL(string: string) else {
                result(false)
                return
            }
            DispatchQueue.main.async {
                UIApplication.shared.open(url, options: [:]) { opened in result(opened) }
            }
        case "setBadgeCount":
            let count = max(0, (args?["count"] as? NSNumber)?.intValue ?? 0)
            PusheeBadgeCount.set(count, in: PusheeBadgeCount.store())
            DispatchQueue.main.async {
                if #available(iOS 16.0, *) {
                    UNUserNotificationCenter.current().setBadgeCount(count) { _ in result(nil) }
                } else {
                    UIApplication.shared.applicationIconBadgeNumber = count
                    result(nil)
                }
            }
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    /// A silent push (`aps` holds only `content-available`, no alert) shows
    /// nothing. Pushee's goes to Dart as `received` (with `silent: true`
    /// there); other pushes are left to other plugins. Needs the Background
    /// Modes > Remote notifications capability.
    static func isPusheeSilentPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard userInfo["pushee"] is [String: Any], let aps = userInfo["aps"] as? [String: Any] else {
            return false
        }
        let available = (aps["content-available"] as? NSNumber)?.intValue ?? 0
        return available == 1 && aps["alert"] == nil
    }

    /// iOS 16.1+: observe ActivityKit for `PusheeLiveActivityAttributes` (push-to-start tokens from iOS
    /// 17.2). The tokens reach Dart as events and Dart registers them over HTTP.
    private func setupDefaultLiveActivities(_ result: @escaping FlutterResult) {
        #if canImport(ActivityKit)
        if #available(iOS 16.1, *) {
            Task { @MainActor in
                PusheeLiveActivityObserver.shared.start { event in
                    PusheeNotificationCenter.shared.send(event)
                }
                result(nil)
            }
            return
        }
        #endif
        result(FlutterError(
            code: "unsupported_platform",
            message: "Live Activities need iOS 16.1 or later",
            details: nil
        ))
    }

    /// docs/sdk-contract.md rule 13: true for authorized, provisional and
    /// ephemeral; false for denied and notDetermined.
    private func notificationsEnabled(_ completion: @escaping (Bool) -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                completion(true)
            default:
                completion(false)
            }
        }
    }

    private static func platformInfo(notificationsEnabled: Bool) -> [String: Any] {
        var info: [String: Any] = [
            "platform": "ios",
            "appIdentifier": Bundle.main.bundleIdentifier ?? "",
            "apnsEnvironment": PusheeApnsEnvironment.detect(),
            "timezone": TimeZone.current.identifier,
            "notificationsEnabled": notificationsEnabled,
        ]
        if let language = Locale.preferredLanguages.first { info["language"] = language }
        let region: String?
        if #available(iOS 16, *) {
            region = Locale.current.region?.identifier
        } else {
            region = Locale.current.regionCode
        }
        if let region = region, region.count == 2 { info["country"] = region }
        // Sanitised in Dart; an invalid value is not sent.
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            info["appVersion"] = version
        }
        info["osVersion"] = UIDevice.current.systemVersion
        if let model = deviceModel() { info["deviceModel"] = model }
        return info
    }

    /// The machine identifier, e.g. `iPhone15,2` (the simulator reports the
    /// simulated device's identifier).
    private static func deviceModel() -> String? {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !simulated.isEmpty {
            return simulated
        }
        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafeBytes(of: &systemInfo.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return machine.isEmpty ? nil : machine
    }

    // MARK: FlutterApplicationLifeCycleDelegate

    public func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        PusheeNotificationCenter.shared.latestToken = hex
        PusheeNotificationCenter.shared.send(["type": "token", "token": hex])
    }

    public func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        // The error text says what is missing (e.g. the Push Notifications
        // capability); it never contains a token.
        PusheeNotificationCenter.shared.send(["type": "tokenError", "message": error.localizedDescription])
    }

    public func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) -> Bool {
        guard PusheePlugin.isPusheeSilentPush(userInfo) else { return false }
        PusheeNotificationCenter.shared.send([
            "type": "received",
            "payload": PusheeNotificationCenter.plist(userInfo),
            // Not reported as `received` (as before; the Swift SDK does the same).
            "background": true,
        ])
        // Give Dart a moment to handle the data before iOS suspends the app.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { completionHandler(.newData) }
        return true
    }

    // MARK: FlutterStreamHandler

    public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        PusheeNotificationCenter.shared.attach { events($0) }
        return nil
    }

    public func onCancel(withArguments arguments: Any?) -> FlutterError? {
        PusheeNotificationCenter.shared.detach()
        return nil
    }
}
