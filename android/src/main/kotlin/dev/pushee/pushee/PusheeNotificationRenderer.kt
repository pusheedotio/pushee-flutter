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
import androidx.core.graphics.drawable.toBitmap
import com.google.firebase.messaging.RemoteMessage
import org.json.JSONArray
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL

/**
 * Builds and shows a notification for an FCM message that reached
 * onMessageReceived (the app is in the foreground, or the push is
 * data-only; in the background FCM shows a `notification` block itself,
 * without action buttons).
 * Title, body, image (BigPictureStyle) and up to 3 action buttons from
 * `pushee_actions`, large icon (`pushee_large_icon`), group
 * (`pushee_group`) and a group summary (`pushee_group_summary`) once the
 * group has more than one notification (docs/sdk-contract.md, Android
 * payload and push options). Silent pushes (`pushee_silent`) show nothing.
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
    private val DRAWABLE_NAME = Regex("^[A-Za-z0-9_]+$")

    /** Where `pushee_large_icon` points: an app drawable or an https image. */
    sealed interface LargeIcon {
        data class Drawable(val name: String) : LargeIcon
        data class Remote(val url: String) : LargeIcon
    }

    /** `pushee_silent: "true"`: a data-only push that must not show anything. */
    fun isSilent(data: Map<String, String>): Boolean = data["pushee_silent"] == "true"

    /** A drawable resource name or an https URL; anything else is ignored. */
    fun largeIconSource(value: String?): LargeIcon? {
        val v = value?.trim()
        if (v.isNullOrEmpty()) return null
        if (v.startsWith("https://")) return LargeIcon.Remote(v)
        return if (DRAWABLE_NAME.matches(v)) LargeIcon.Drawable(v) else null
    }

    /** Stable per group, so a newer summary replaces the older one. */
    fun groupSummaryId(group: String): Int = ("pushee_group:$group").hashCode()

    /** A summary is posted once a group has more than one notification. */
    fun needsGroupSummary(activeInGroup: Int): Boolean = activeInGroup > 1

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
        if (isSilent(data)) return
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

        val smallIcon = meta?.getInt(META_ICON, 0)?.takeIf { it != 0 } ?: R.drawable.pushee_ic_notification
        val color = meta?.getInt(META_COLOR, 0)?.takeIf { it != 0 }?.let { ContextCompat.getColor(context, it) }
        val group = data["pushee_group"]?.takeIf { it.isNotBlank() }
        val builder = NotificationCompat.Builder(context, channelId)
            .setSmallIcon(smallIcon)
            .setContentTitle(title)
            .setContentText(body)
            .setAutoCancel(true)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setContentIntent(launchIntent(context, data, title, body, notificationId, null, 0))

        color?.let { builder.setColor(it) }
        group?.let { builder.setGroup(it) }

        val imageUrl = data["pushee_image"] ?: notification?.imageUrl?.toString()
        val image = imageUrl?.let { downloadImage(it) }
        val largeIcon = loadLargeIcon(context, largeIconSource(data["pushee_large_icon"]))
        (largeIcon ?: image)?.let { builder.setLargeIcon(it) }
        if (image != null) {
            builder.setStyle(
                NotificationCompat.BigPictureStyle()
                    .bigPicture(image)
                    .bigLargeIcon(null as Bitmap?)
                    .setSummaryText(body),
            )
        } else if (body != null) {
            builder.setStyle(NotificationCompat.BigTextStyle().bigText(body))
        }

        // A button with a `path` posts in the background (PusheeActionReceiver) once the device is
        // unlocked: Android 12+ (setAuthenticationRequired) with an endpoint set; otherwise it
        // opens the app like any other.
        val background = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            PusheeActionReceiver.endpoint(context) != null
        parseActions(data["pushee_actions"]).forEachIndexed { index, action ->
            val slot = index + 1
            val path = action.path?.takeIf { background && PusheeActionReceiver.validPath(it) }
            builder.addAction(
                if (path == null) {
                    NotificationCompat.Action(
                        0,
                        action.title,
                        launchIntent(context, data, title, body, notificationId, action.id, slot),
                    )
                } else {
                    NotificationCompat.Action.Builder(
                        0,
                        action.title,
                        actionIntent(context, path, notificationId, slot),
                    ).setAuthenticationRequired(true).build()
                },
            )
        }

        NotificationManagerCompat.from(context).notify(TAG, notificationId, builder.build())
        if (group != null) {
            postGroupSummary(context, channelId, smallIcon, color, group, data["pushee_group_summary"])
        }
    }

    private fun loadLargeIcon(context: Context, source: LargeIcon?): Bitmap? = when (source) {
        null -> null
        is LargeIcon.Remote -> downloadImage(source.url)
        is LargeIcon.Drawable -> try {
            val id = context.resources.getIdentifier(source.name, "drawable", context.packageName)
            if (id == 0) null else ContextCompat.getDrawable(context, id)?.toBitmap()
        } catch (_: Exception) {
            null
        }
    }

    /**
     * Posts (or replaces) the group's summary once more than one of the
     * SDK's notifications of [group] is showing.
     */
    private fun postGroupSummary(
        context: Context,
        channelId: String,
        smallIcon: Int,
        color: Int?,
        group: String,
        summary: String?,
    ) {
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        val active = try {
            manager.activeNotifications.count {
                it.tag == TAG && it.notification.group == group &&
                    (it.notification.flags and android.app.Notification.FLAG_GROUP_SUMMARY) == 0
            }
        } catch (_: Exception) {
            return
        }
        if (!needsGroupSummary(active)) return
        val style = NotificationCompat.InboxStyle()
        summary?.takeIf { it.isNotBlank() }?.let { style.setSummaryText(it) }
        val builder = NotificationCompat.Builder(context, channelId)
            .setSmallIcon(smallIcon)
            .setGroup(group)
            .setGroupSummary(true)
            .setGroupAlertBehavior(NotificationCompat.GROUP_ALERT_CHILDREN)
            .setAutoCancel(true)
            .setStyle(style)
        summary?.takeIf { it.isNotBlank() }?.let { builder.setContentText(it) }
        color?.let { builder.setColor(it) }
        NotificationManagerCompat.from(context).notify(TAG, groupSummaryId(group), builder.build())
    }

    data class Action(val id: String, val title: String, val path: String?)

    fun parseActions(json: String?): List<Action> {
        if (json.isNullOrEmpty()) return emptyList()
        return try {
            val array = JSONArray(json)
            (0 until minOf(array.length(), MAX_ACTIONS)).mapNotNull { i ->
                val item = array.optJSONObject(i) ?: return@mapNotNull null
                val id = item.optString("id")
                val title = item.optString("title")
                val path = item.optString("path").takeIf { it.isNotEmpty() }
                if (id.isEmpty() || title.isEmpty()) null else Action(id, title, path)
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
            ?: Intent().setPackage(context.packageName)).apply {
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

    private fun actionIntent(context: Context, path: String, notificationId: Int, slot: Int): PendingIntent {
        val intent = Intent(context, PusheeActionReceiver::class.java).apply {
            putExtra(PusheeActionReceiver.EXTRA_PATH, path)
            putExtra(EXTRA_NOTIFICATION_ID, notificationId)
        }
        return PendingIntent.getBroadcast(
            context,
            notificationId * 31 + slot,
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
