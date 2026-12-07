package dev.pushee.pushee

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.google.firebase.FirebaseApp
import com.google.firebase.messaging.FirebaseMessaging
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import io.flutter.plugin.common.PluginRegistry
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.Executors

/**
 * Android side of the Pushee plugin. The Dart layer owns HTTP; this class
 * owns the FCM token, the permission prompt, Keystore-backed storage and
 * reporting taps from launch intents.
 */
class PusheePlugin :
    FlutterPlugin,
    MethodCallHandler,
    EventChannel.StreamHandler,
    ActivityAware,
    PluginRegistry.NewIntentListener,
    PluginRegistry.RequestPermissionsResultListener {

    private lateinit var context: Context
    private lateinit var methodChannel: MethodChannel
    private lateinit var eventChannel: EventChannel
    private lateinit var store: PusheeSecureStore
    private val io = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var activityBinding: ActivityPluginBinding? = null
    private var pendingPermission: Result? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        store = PusheeSecureStore(context)
        methodChannel = MethodChannel(binding.binaryMessenger, "dev.pushee/pushee")
        methodChannel.setMethodCallHandler(this)
        PusheePresentation.attach(methodChannel)
        eventChannel = EventChannel(binding.binaryMessenger, "dev.pushee/pushee_events")
        eventChannel.setStreamHandler(this)
        PusheeEvents.onEngineAttached(context)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methodChannel.setMethodCallHandler(null)
        PusheePresentation.detach(methodChannel)
        eventChannel.setStreamHandler(null)
        PusheeEvents.onEngineDetached()
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        PusheeEvents.listen(events)
    }

    override fun onCancel(arguments: Any?) {
        PusheeEvents.cancel()
    }

    override fun onMethodCall(call: MethodCall, result: Result) {
        when (call.method) {
            "initialize" -> {
                PusheeNotificationRenderer.ensureChannel(context)
                result.success(platformInfo())
            }
            "getToken" -> withMessaging(result) { messaging ->
                messaging.token.addOnCompleteListener { task ->
                    if (task.isSuccessful) {
                        result.success(task.result)
                    } else {
                        result.error("token_failed", task.exception?.javaClass?.simpleName, null)
                    }
                }
            }
            "rotateToken" -> withMessaging(result) { messaging ->
                // docs/sdk-contract.md, Recovering from 401: the only way out
                // for a token bound to a lost secret is a new token.
                messaging.deleteToken().addOnCompleteListener {
                    messaging.token.addOnCompleteListener { task ->
                        result.success(if (task.isSuccessful) task.result else null)
                    }
                }
            }
            "requestPermission" -> requestPermission(result)
            "notificationsEnabled" -> result.success(notificationsEnabled())
            "secureWrite" -> {
                val key = call.argument<String>("key")
                val value = call.argument<String>("value")
                if (key == null || value == null) {
                    result.error("bad_args", "key and value are required", null)
                    return
                }
                io.execute {
                    val ok = store.write(key, value)
                    main.post { result.success(ok) }
                }
            }
            "secureRead" -> {
                val key = call.argument<String>("key") ?: return result.success(null)
                io.execute {
                    val value = store.read(key)
                    main.post { result.success(value) }
                }
            }
            "secureDelete" -> {
                val key = call.argument<String>("key") ?: return result.success(null)
                io.execute {
                    store.delete(key)
                    main.post { result.success(null) }
                }
            }
            // The Dart layer refuses this on Android already; kept for direct callers.
            "setupDefaultLiveActivities" ->
                result.error("unsupported_platform", "Live Activities are only available on iOS", null)
            "openUrl" -> result.success(openUrl(call.argument<String>("url")))
            // iOS only (the extension's badge count); launchers count by themselves.
            "setBadgeCount" -> result.success(null)
            else -> result.notImplemented()
        }
    }

    /**
     * In-app message buttons (`open_url`, `deep_link`): hands the URL to
     * whatever handles it (browser, another app, or this app's own intent
     * filters). False when nothing does.
     */
    private fun openUrl(url: String?): Boolean {
        if (url.isNullOrEmpty()) return false
        val activity = activityBinding?.activity
        val intent = Intent(Intent.ACTION_VIEW, android.net.Uri.parse(url))
        if (activity == null) intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        return try {
            (activity ?: context).startActivity(intent)
            true
        } catch (e: android.content.ActivityNotFoundException) {
            false
        } catch (e: SecurityException) {
            false
        }
    }

    private fun platformInfo(): Map<String, Any?> {
        val locale = Locale.getDefault()
        return mapOf(
            "platform" to "android",
            "appIdentifier" to context.packageName,
            "timezone" to TimeZone.getDefault().id,
            "language" to locale.toLanguageTag(),
            "country" to locale.country.takeIf { it.length == 2 },
            // Sanitised in Dart; an invalid value is not sent.
            "appVersion" to appVersion(),
            "osVersion" to Build.VERSION.RELEASE,
            "deviceModel" to Build.MODEL,
            "notificationsEnabled" to notificationsEnabled(),
        )
    }

    private fun appVersion(): String? = try {
        @Suppress("DEPRECATION")
        context.packageManager.getPackageInfo(context.packageName, 0).versionName
    } catch (e: Exception) {
        null
    }

    /** docs/sdk-contract.md rule 13: includes the user turning notifications off. */
    private fun notificationsEnabled(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS)
            != PackageManager.PERMISSION_GRANTED
        ) {
            return false
        }
        return NotificationManagerCompat.from(context).areNotificationsEnabled()
    }

    private fun withMessaging(result: Result, block: (FirebaseMessaging) -> Unit) {
        val messaging = try {
            if (FirebaseApp.getApps(context).isEmpty() && FirebaseApp.initializeApp(context) == null) {
                null
            } else {
                FirebaseMessaging.getInstance()
            }
        } catch (_: IllegalStateException) {
            null
        }
        if (messaging == null) {
            result.error(
                "firebase_not_configured",
                "Firebase is not initialised (google-services.json missing or the " +
                    "com.google.gms.google-services Gradle plugin not applied)",
                null,
            )
            return
        }
        block(messaging)
    }

    private fun requestPermission(result: Result) {
        val activity = activityBinding?.activity
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU || activity == null ||
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS)
            == PackageManager.PERMISSION_GRANTED
        ) {
            result.success(notificationsEnabled())
            return
        }
        if (pendingPermission != null) {
            result.error("in_progress", "A permission request is already running", null)
            return
        }
        pendingPermission = result
        ActivityCompat.requestPermissions(
            activity,
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            PERMISSION_REQUEST_CODE,
        )
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != PERMISSION_REQUEST_CODE) return false
        pendingPermission?.success(notificationsEnabled())
        pendingPermission = null
        return true
    }

    // ------------------------------------------------------------ activity

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        binding.addOnNewIntentListener(this)
        binding.addRequestPermissionsResultListener(this)
        handleIntent(binding.activity.intent, binding.activity)
    }

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
        onAttachedToActivity(binding)

    override fun onDetachedFromActivity() {
        activityBinding?.removeOnNewIntentListener(this)
        activityBinding?.removeRequestPermissionsResultListener(this)
        activityBinding = null
        pendingPermission?.success(notificationsEnabled())
        pendingPermission = null
    }

    override fun onNewIntent(intent: Intent): Boolean {
        handleIntent(intent, activityBinding?.activity)
        return false
    }

    /**
     * A tap on a notification launches the app with the FCM `data` as
     * extras: shown by FCM itself (background) or built by
     * [PusheeNotificationRenderer] (foreground, with the tapped action).
     */
    private fun handleIntent(intent: Intent?, activity: Activity?) {
        val extras = intent?.extras ?: return
        if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
        val pusheeId = extras.getString("pushee_id")
        val builtBySdk = extras.getBoolean(PusheeNotificationRenderer.EXTRA_OPENED, false)
        if (pusheeId == null && !builtBySdk) return
        val actionId = extras.getString(PusheeNotificationRenderer.EXTRA_ACTION)
        // The same intent comes back after a configuration change; report a
        // tap once per process.
        val handledKey = (extras.getString("google.message_id") ?: pusheeId ?: "") +
            "|" + extras.getInt(PusheeNotificationRenderer.EXTRA_NOTIFICATION_ID, 0) +
            "|" + (actionId ?: "")
        if (!handled.add(handledKey)) return

        val data = HashMap<String, String>()
        for (key in extras.keySet()) {
            if (key.startsWith("dev.pushee.")) continue
            @Suppress("DEPRECATION")
            val value = extras.get(key)
            if (value is String) data[key] = value
        }
        val payload = HashMap<String, Any?>()
        payload["data"] = data
        extras.getString(PusheeNotificationRenderer.EXTRA_TITLE)?.let { payload["title"] = it }
        extras.getString(PusheeNotificationRenderer.EXTRA_BODY)?.let { payload["body"] = it }

        if (actionId != null && extras.containsKey(PusheeNotificationRenderer.EXTRA_NOTIFICATION_ID)) {
            NotificationManagerCompat.from(activity ?: context).cancel(
                PusheeNotificationRenderer.TAG,
                extras.getInt(PusheeNotificationRenderer.EXTRA_NOTIFICATION_ID),
            )
        }
        PusheeEvents.emit(
            context,
            mapOf("type" to "opened", "payload" to payload, "actionId" to actionId),
        )
    }

    companion object {
        private const val PERMISSION_REQUEST_CODE = 0x5055
        private val handled = HashSet<String>()
    }
}
