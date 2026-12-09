import Foundation
import UserNotifications

/// Background action buttons. A push action (`pushee.actions`) with a `path`
/// is posted to the endpoint the app set with `Pushee.setActionEndpoint`
/// (Keychain `action_endpoint`: `{"base": "https://...", "headers": {...}}`)
/// without opening the app. The push carries only the path; the credential
/// stays on the device and is never sent to another host (no redirects).
enum PusheeActions {
    static let endpointKey = "action_endpoint"

    /// The request for a tapped action, or nil when it is not a background
    /// action (no path, an invalid path, or no endpoint set).
    static func request(actionId: String, userInfo: [AnyHashable: Any]) -> URLRequest? {
        guard let pushee = userInfo["pushee"] as? [String: Any],
              let actions = pushee["actions"] as? [[String: Any]],
              let path = actions.first(where: { $0["id"] as? String == actionId })?["path"] as? String,
              validPath(path),
              let raw = PusheeKeychain.read(endpointKey),
              let endpoint = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any],
              var base = endpoint["base"] as? String, base.hasPrefix("https://")
        else { return nil }
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base + path) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in endpoint["headers"] as? [String: String] ?? [:] {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    /// An absolute path of plain URL characters, no `//` start, no `..`.
    static func validPath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.hasPrefix("//")
            && !path.split(separator: "/").contains("..")
            && path.range(of: "^[A-Za-z0-9._~/-]+$", options: .regularExpression) != nil
    }

    /// Posts it. On failure the notification is shown again, so the user can
    /// retry or open the app. [done] runs either way.
    static func run(_ request: URLRequest, notification: UNNotification, done: @escaping () -> Void) {
        session.dataTask(with: request) { _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if error == nil && (200..<300).contains(status) {
                done()
                return
            }
            let again = UNNotificationRequest(
                identifier: notification.request.identifier,
                content: notification.request.content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(again) { _ in done() }
        }.resume()
    }

    private static let session = URLSession(
        configuration: .ephemeral,
        delegate: NoRedirects(),
        delegateQueue: nil
    )

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
