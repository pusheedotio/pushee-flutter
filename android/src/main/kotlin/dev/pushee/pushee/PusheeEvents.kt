package dev.pushee.pushee

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel
import org.json.JSONArray
import org.json.JSONObject

/**
 * Hands native events (token, received, opened) to the Dart layer.
 *
 * - Dart listening: delivered at once.
 * - Engine attached, Dart not listening yet: kept in memory and flushed when
 *   Dart listens (a tap that launched the app is not lost).
 * - No engine (FCM started the process for a message): `received` events are
 *   persisted (at most [MAX_PERSISTED]) and handed over at the next engine
 *   start, where Dart drops those that are too old to matter.
 */
internal object PusheeEvents {
    private const val PREFS = "pushee_events"
    private const val KEY = "pending"
    private const val MAX_BUFFERED = 50
    private const val MAX_PERSISTED = 20

    private val main = Handler(Looper.getMainLooper())
    private var sink: EventChannel.EventSink? = null
    private var engineAttached = false
    private val buffer = ArrayList<Map<String, Any?>>()

    fun onEngineAttached(context: Context) = main.post {
        engineAttached = true
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val raw = prefs.getString(KEY, null)
        if (raw != null) {
            prefs.edit().remove(KEY).apply()
            try {
                val array = JSONArray(raw)
                for (i in 0 until array.length()) {
                    buffer.add(PusheeJson.toMap(array.getJSONObject(i)))
                }
            } catch (_: Exception) {
            }
        }
    }

    fun onEngineDetached() = main.post {
        engineAttached = false
        sink = null
    }

    fun listen(eventSink: EventChannel.EventSink) = main.post {
        sink = eventSink
        val pending = ArrayList(buffer)
        buffer.clear()
        pending.forEach { eventSink.success(it) }
    }

    fun cancel() = main.post { sink = null }

    /** Emits [event]; persists it when no engine runs and [persist] is set. */
    fun emit(context: Context, event: Map<String, Any?>, persist: Boolean = false) = main.post {
        val s = sink
        when {
            s != null -> s.success(event)
            engineAttached -> {
                buffer.add(event)
                if (buffer.size > MAX_BUFFERED) buffer.removeAt(0)
            }
            persist -> persistEvent(context, event)
        }
    }

    private fun persistEvent(context: Context, event: Map<String, Any?>) {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val array = try {
            JSONArray(prefs.getString(KEY, "[]"))
        } catch (_: Exception) {
            JSONArray()
        }
        array.put(JSONObject(event))
        while (array.length() > MAX_PERSISTED) array.remove(0)
        prefs.edit().putString(KEY, array.toString()).apply()
    }
}

internal object PusheeJson {
    fun toMap(json: JSONObject): Map<String, Any?> {
        val map = HashMap<String, Any?>()
        val keys = json.keys()
        while (keys.hasNext()) {
            val key = keys.next()
            map[key] = toValue(json.get(key))
        }
        return map
    }

    private fun toValue(value: Any?): Any? = when (value) {
        is JSONObject -> toMap(value)
        is JSONArray -> (0 until value.length()).map { toValue(value.get(it)) }
        JSONObject.NULL -> null
        else -> value
    }
}
