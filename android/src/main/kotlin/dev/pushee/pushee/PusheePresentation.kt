package dev.pushee.pushee

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Asks Dart (`shouldPresent`) whether to show a notification the SDK is
 * about to render. Shows on timeout, error, no Dart handler or no engine.
 */
internal object PusheePresentation {
    private const val TIMEOUT_MS = 3000L

    private val main = Handler(Looper.getMainLooper())

    @Volatile
    private var channel: MethodChannel? = null

    fun attach(channel: MethodChannel) {
        this.channel = channel
    }

    fun detach(channel: MethodChannel) {
        if (this.channel === channel) this.channel = null
    }

    /** Blocks the calling (non-main) thread for at most [TIMEOUT_MS]. */
    fun shouldPresent(payload: Map<String, Any?>): Boolean {
        val ch = channel ?: return true
        // The answer is delivered on the main thread; never wait on it there.
        if (Looper.myLooper() == Looper.getMainLooper()) return true
        val answer = AtomicBoolean(true)
        val latch = CountDownLatch(1)
        main.post {
            ch.invokeMethod(
                "shouldPresent",
                mapOf("payload" to payload),
                object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        answer.set(result as? Boolean ?: true)
                        latch.countDown()
                    }

                    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                        latch.countDown()
                    }

                    override fun notImplemented() {
                        latch.countDown()
                    }
                },
            )
        }
        return try {
            if (latch.await(TIMEOUT_MS, TimeUnit.MILLISECONDS)) answer.get() else true
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            true
        }
    }
}
