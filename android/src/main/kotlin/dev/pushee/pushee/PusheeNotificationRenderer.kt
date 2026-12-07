package dev.pushee.pushee

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.google.firebase.messaging.RemoteMessage
import org.json.JSONArray
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL

/**
 * Builds and shows a notification for an FCM message that reached
 * onMessageReceived (the app is in the foreground; in the background FCM
 * shows the `notification` block itself, without action buttons).
 * Title, body, image (BigPictureStyle) and up to 3 action buttons from
 * `pushee_actions` (docs/sdk-contract.md, Android payload).
 */
internal object PusheeNotificationRenderer {
    const val CHANNEL_ID = "pushee_default"
    const val TAG = "pushee"

    // Intent extras on the launch intent of a notification the SDK built.
    const val EXTRA_OPENED = "dev.pushee.opened"
    const val EXTRA_ACTION = "dev.pushee.action"
    const val EXTRA_TITLE = "dev.pushee.title"
    const val EXTRA_BODY = "dev.pushee.body"
    const val EXTRA_NOTIFICATION_ID = "dev.pushee.notification_id"

    private const val META_CHANNEL = "com.google.firebase.messaging.default_notification_channel_id"
    private const val META_ICON = "com.google.firebase.messaging.default_notification_icon"
    private const val META_COLOR = "com.google.firebase.messaging.default_notification_color"
    private const val MAX_IMAGE_BYTES = 5 * 1024 * 1024
    private const val MAX_ACTIONS = 3

    fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            context.getString(R.string.pushee_default_channel_name),
            NotificationManager.IMPORTANCE_HIGH,
        )
        manager.createNotificationChannel(channel)
    }

    /** Runs on the FirebaseMessagingService worker thread (may block for the image). */
    fun show(context: Context, message: RemoteMessage) {
        val data = message.data
        val notification = message.notification
        val title = notification?.title ?: data["title"]
        val body = notification?.body ?: data["body"]
        if (title == null && body == null) return

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS)
            != PackageManager.PERMISSION_GRANTED
        ) {
            return
        }

        ensureChannel(context)
        val meta = appMetaData(context)
        // The push's own channel (`android_channel_id`) when the app created it,
        // else the manifest default, else Pushee's.
        val channelId = notification?.channelId?.takeIf { it.isNotEmpty() && channelExists(context, it) }
            ?: meta?.getString(META_CHANNEL)?.takeIf { channelExists(context, it) }
            ?: CHANNEL_ID
        val notificationId = (message.collapseKey ?: data["pushee_id"] ?: message.messageId
            ?: System.nanoTime().toString()).hashCode()

        val builder = NotificationCompat.Builder(context, channelId)
            .setSmallIcon(meta?.getInt(META_ICON, 0)?.takeIf { it != 0 } ?: R.drawable.pushee_ic_notification)
            .setContentTitle(title)
            .setContentText(body)
            .setAutoCancel(true)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setContentIntent(launchIntent(context, data, title, body, notificationId, null, 0))

        meta?.getInt(META_COLOR, 0)?.takeIf { it != 0 }?.let {
            builder.setColor(ContextCompat.getColor(context, it))
        }

        val imageUrl = data["pushee_image"] ?: notification?.imageUrl?.toString()
        val image = imageUrl?.let { downloadImage(it) }
        if (image != null) {
            builder.setLargeIcon(image)
            builder.setStyle(
                NotificationCompat.BigPictureStyle()
                    .bigPicture(image)
                    .bigLargeIcon(null as Bitmap?)
                    .setSummaryText(body),
            )
        } else if (body != null) {
            builder.setStyle(NotificationCompat.BigTextStyle().bigText(body))
        }

        parseActions(data["pushee_actions"]).forEachIndexed { index, (id, actionTitle) ->
            builder.addAction(
                0,
                actionTitle,
                launchIntent(context, data, title, body, notificationId, id, index + 1),
            )
        }

        NotificationManagerCompat.from(context).notify(TAG, notificationId, builder.build())
    }

    fun parseActions(json: String?): List<Pair<String, String>> {
        if (json.isNullOrEmpty()) return emptyList()
        return try {
            val array = JSONArray(json)
            (0 until minOf(array.length(), MAX_ACTIONS)).mapNotNull { i ->
                val item = array.optJSONObject(i) ?: return@mapNotNull null
                val id = item.optString("id")
                val title = item.optString("title")
                if (id.isEmpty() || title.isEmpty()) null else id to title
            }
        } catch (_: Exception) {
            emptyList()
        }
    }

    private fun launchIntent(
        context: Context,
        data: Map<String, String>,
        title: String?,
        body: String?,
        notificationId: Int,
        actionId: String?,
        slot: Int,
    ): PendingIntent {
        val intent = (context.packageManager.getLaunchIntentForPackage(context.packageName)
            ?: Intent()).apply {
            setPackage(context.packageName)
            addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            data.forEach { (k, v) -> putExtra(k, v) }
            putExtra(EXTRA_OPENED, true)
            putExtra(EXTRA_NOTIFICATION_ID, notificationId)
            title?.let { putExtra(EXTRA_TITLE, it) }
            body?.let { putExtra(EXTRA_BODY, it) }
            actionId?.let { putExtra(EXTRA_ACTION, it) }
        }
        // Distinct request codes so the body tap and each button keep their extras.
        val requestCode = notificationId * 31 + slot
        return PendingIntent.getActivity(
            context,
            requestCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    private fun downloadImage(url: String): Bitmap? {
        if (!url.startsWith("https://")) return null
        var connection: HttpURLConnection? = null
        return try {
            connection = (URL(url).openConnection() as HttpURLConnection).apply {
                connectTimeout = 5_000
                readTimeout = 10_000
                instanceFollowRedirects = true
            }
            if (connection.responseCode !in 200..299) return null
            val out = ByteArrayOutputStream()
            connection.inputStream.use { input ->
                val buffer = ByteArray(16 * 1024)
                var total = 0
                while (true) {
                    val n = input.read(buffer)
                    if (n < 0) break
                    total += n
                    if (total > MAX_IMAGE_BYTES) return null
                    out.write(buffer, 0, n)
                }
            }
            val bytes = out.toByteArray()
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
        } catch (_: Exception) {
            null
        } finally {
            connection?.disconnect()
        }
    }

    private fun appMetaData(context: Context) = try {
        context.packageManager
            .getApplicationInfo(context.packageName, PackageManager.GET_META_DATA)
            .metaData
    } catch (_: Exception) {
        null
    }

    private fun channelExists(context: Context, id: String): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return true
        val manager = context.getSystemService(NotificationManager::class.java) ?: return false
        return manager.getNotificationChannel(id) != null
    }
}
