import Flutter
import Foundation
import UserNotifications

/// The app's `UNUserNotificationCenter` delegate, owned by Pushee.
///
/// Events are buffered until the Dart layer listens, so the tap that
/// launched the app is not lost. Install it as early as possible: call
/// `PusheePlugin.configure()` in `application(_:didFinishLaunchingWithOptions:)`
/// (the plugin also installs it when it registers, which with the UIScene
/// lifecycle can be after a launch tap was delivered).
public final class PusheeNotificationCenter: NSObject, UNUserNotificationCenterDelegate {
    public static let shared = PusheeNotificationCenter()

    /// Hex APNs token, once iOS delivered one.
    var latestToken: String?

    /// The plugin's method channel, used to ask Dart whether to show a
    /// foreground notification (`shouldPresent`).
    var channel: FlutterMethodChannel?

    /// How long `willPresent` waits for Dart before showing the push anyway.
    private let presentationTimeout: TimeInterval = 3

    private var sink: (([String: Any]) -> Void)?
    private var buffer: [[String: Any]] = []
    private let maxBuffered = 50

    public func install() {
        let center = UNUserNotificationCenter.current()
        if center.delegate !== self {
            center.delegate = self
        }
    }

    func attach(_ sink: @escaping ([String: Any]) -> Void) {
        onMain {
            self.sink = sink
            let pending = self.buffer
            self.buffer.removeAll()
            pending.forEach(sink)
        }
    }

    func detach() {
        onMain { self.sink = nil }
    }

    func send(_ event: [String: Any]) {
        onMain {
            if let sink = self.sink {
                sink(event)
            } else {
                self.buffer.append(event)
                if self.buffer.count > self.maxBuffered { self.buffer.removeFirst() }
            }
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    /// Foreground: report `received`, then ask Dart (`shouldPresent`)
    /// whether to show it. Shows on timeout, error, no Dart handler or no
    /// channel.
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let payload = PusheeNotificationCenter.plist(notification.request.content.userInfo)
        send(["type": "received", "payload": payload])
        let show: UNNotificationPresentationOptions = [.banner, .list, .sound]
        onMain {
            guard let channel = self.channel else {
                completionHandler(show)
                return
            }
            var answered = false
            let finish: (Bool) -> Void = { present in
                if answered { return }
                answered = true
                completionHandler(present ? show : [])
            }
            // Replies arrive on the main thread; so does the timeout.
            channel.invokeMethod("shouldPresent", arguments: ["payload": payload]) { result in
                finish((result as? Bool) ?? true)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + self.presentationTimeout) { finish(true) }
        }
    }

    /// A tap on the notification or one of its action buttons.
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let payload = PusheeNotificationCenter.plist(response.notification.request.content.userInfo)
        switch response.actionIdentifier {
        case UNNotificationDismissActionIdentifier:
            break
        case UNNotificationDefaultActionIdentifier:
            send(["type": "opened", "payload": payload])
        default:
            if let request = PusheeActions.request(
                actionId: response.actionIdentifier,
                userInfo: response.notification.request.content.userInfo
            ) {
                PusheeActions.run(request, notification: response.notification) {
                    DispatchQueue.main.async(execute: completionHandler)
                }
                return
            }
            send(["type": "opened", "payload": payload, "actionId": response.actionIdentifier])
        }
        completionHandler()
    }

    // MARK: helpers

    private func onMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    /// Converts `userInfo` into values the Flutter standard codec can carry.
    static func plist(_ value: Any) -> Any {
        switch value {
        case let dict as [AnyHashable: Any]:
            var out: [String: Any] = [:]
            for (key, item) in dict {
                if let key = key as? String { out[key] = plist(item) }
            }
            return out
        case let array as [Any]:
            return array.map(plist)
        case is String, is NSNumber, is NSNull:
            return value
        default:
            return String(describing: value)
        }
    }
}
