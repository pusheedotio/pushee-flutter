package dev.pushee.pushee

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import androidx.core.app.NotificationManagerCompat
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL

/**
 * Background action buttons. A push action (`pushee_actions`) with a `path`
 * is posted to the endpoint the app set with `Pushee.setActionEndpoint`
 * (secure store `action_endpoint`: `{"base": "https://...", "headers": {...}}`)
 * without opening the app. The push carries only the path; the credential
 * stays on the device and is never sent to another host (no redirects).
 * Success removes the notification; on failure it stays, so the user can
 * retry or open the app.
 */
class PusheeActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val path = intent.getStringExtra(EXTRA_PATH) ?: return
        val notificationId = intent.getIntExtra(PusheeNotificationRenderer.EXTRA_NOTIFICATION_ID, 0)
        val app = context.applicationContext
        val pending = goAsync()
        Thread {
            try {
                if (post(app, path)) {
                    NotificationManagerCompat.from(app).cancel(PusheeNotificationRenderer.TAG, notificationId)
                }
            } finally {
                pending.finish()
            }
        }.start()
    }

    companion object {
        const val EXTRA_PATH = "dev.pushee.action_path"
        private const val ENDPOINT_KEY = "action_endpoint"
        private val PATH = Regex("^/[A-Za-z0-9._~/-]*$")

        /** An absolute path of plain URL characters, no `//` start, no `..`. */
        fun validPath(path: String?): Boolean =
            path != null && PATH.matches(path) && !path.startsWith("//") &&
                path.split("/").none { it == ".." }

        /** Whether background actions can run: the app set an https endpoint. */
        fun endpoint(context: Context): JSONObject? = try {
            PusheeSecureStore(context).read(ENDPOINT_KEY)?.let { JSONObject(it) }
                ?.takeIf { it.optString("base").startsWith("https://") }
        } catch (_: Exception) {
            null
        }

        private fun post(context: Context, path: String): Boolean {
            if (!validPath(path)) return false
            val endpoint = endpoint(context) ?: return false
            var connection: HttpURLConnection? = null
            return try {
                val base = endpoint.getString("base").trimEnd('/')
                connection = (URL(base + path).openConnection() as HttpURLConnection).apply {
                    requestMethod = "POST"
                    instanceFollowRedirects = false
                    connectTimeout = 10_000
                    readTimeout = 20_000
                    doOutput = true
                    setRequestProperty("Accept", "application/json")
                    endpoint.optJSONObject("headers")?.let { headers ->
                        headers.keys().forEach { setRequestProperty(it, headers.getString(it)) }
                    }
                }
                connection.outputStream.close()
                connection.responseCode in 200..299
            } catch (_: Exception) {
                false
            } finally {
                connection?.disconnect()
            }
        }
    }
}
