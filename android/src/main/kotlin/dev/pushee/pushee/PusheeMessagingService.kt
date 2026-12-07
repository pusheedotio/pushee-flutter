package dev.pushee.pushee

import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage

/**
 * Pushee's FCM entry point, declared in the plugin manifest.
 *
 * - onNewToken: hands the new token to Dart, which registers it with the
 *   stored device_id and secret (token rotation keeps the subscriber). When no
 *   engine runs, Dart reads the current token at the next launch instead.
 * - onMessageReceived (foreground, unverified on a device): asks Dart
 *   whether to show it ([PusheePresentation], 3 s, shows by default), shows
 *   the notification itself, with image and action buttons, and reports
 *   `received` (also when hidden). In the background FCM shows the
 *   `notification` block itself and this is not called (Firebase docs).
 * - A silent push (data-only, `pushee_silent: "true"`) always reaches
 *   onMessageReceived, also in the background: nothing is shown, the data
 *   goes to Dart as `received` (persisted when no engine runs).
 */
class PusheeMessagingService : FirebaseMessagingService() {
    override fun onNewToken(token: String) {
        PusheeEvents.emit(applicationContext, mapOf("type" to "token", "token" to token))
    }

    override fun onMessageReceived(message: RemoteMessage) {
        val data = message.data
        val notification = message.notification
        if (notification == null && data["pushee_id"] == null) return

        val payload = HashMap<String, Any?>()
        payload["data"] = HashMap(data)
        notification?.title?.let { payload["title"] = it }
        notification?.body?.let { payload["body"] = it }
        notification?.imageUrl?.let { payload["image"] = it.toString() }

        // onMessageReceived runs on a background thread, so waiting is fine.
        if (!PusheeNotificationRenderer.isSilent(data) && PusheePresentation.shouldPresent(payload)) {
            PusheeNotificationRenderer.show(applicationContext, message)
        }
        PusheeEvents.emit(
            applicationContext,
            mapOf(
                "type" to "received",
                "payload" to payload,
                "at" to System.currentTimeMillis(),
            ),
            persist = true,
        )
    }
}
