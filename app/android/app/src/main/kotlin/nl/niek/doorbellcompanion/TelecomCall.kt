package nl.niek.doorbellcompanion

import android.content.Context
import android.net.Uri
import android.telecom.DisconnectCause
import android.util.Log
import androidx.core.telecom.CallAttributesCompat
import androidx.core.telecom.CallControlResult
import androidx.core.telecom.CallControlScope
import androidx.core.telecom.CallEndpointCompat
import androidx.core.telecom.CallsManager
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Registers one ring with Android Telecom as a self-managed call, so headsets, cars and watches
 * can control it and Android coordinates it with phone calls. The app still shows the
 * notification and plays the ringtone. If Telecom refuses the call, [isLive] turns false and
 * the app behaves as it would without Telecom.
 */
internal class TelecomCall(
    context: Context,
    name: String,
    private val onSystemAnswer: () -> Unit,
    onSystemEnd: () -> Unit,
) {
    private companion object {
        // Android waits about five seconds for an answer request to complete.
        const val SYSTEM_ANSWER_TIMEOUT_MS = 4_000L
        val scope = MainScope()
    }

    /** The system hung up or declined. The answered call screen replaces the ringing handler. */
    @Volatile var onEnd: () -> Unit = onSystemEnd
    /** Another call took over (true) or gave the audio back (false). */
    @Volatile var onHold: (Boolean) -> Unit = {}

    /** True once the app answered, false if the call ended first. */
    private val answered = CompletableDeferred<Boolean>()
    @Volatile private var control: CallControlScope? = null
    @Volatile private var endCause: Int? = null
    @Volatile private var failed = false
    private var systemAnswer: CompletableDeferred<Unit>? = null

    val isLive get() = !failed && endCause == null

    init {
        val appContext = context.applicationContext
        scope.launch {
            try {
                register(appContext, name)
            } catch (e: Exception) {
                failed = true
                Log.w("DoorbellCompanion", "Telecom call unavailable", e)
            }
        }
    }

    private suspend fun register(context: Context, name: String) {
        val calls = CallsManager(context)
        // A video call starts on the speaker instead of the earpiece.
        calls.registerAppWithTelecom(CallsManager.CAPABILITY_SUPPORTS_VIDEO_CALLING)
        calls.addCall(
            CallAttributesCompat(
                name,
                Uri.fromParts("sip", "doorbell", null),
                CallAttributesCompat.DIRECTION_INCOMING,
                CallAttributesCompat.CALL_TYPE_VIDEO_CALL,
            ),
            onAnswer = { answerFromSystem() },
            onDisconnect = {
                if (isLive) {
                    endCause = DisconnectCause.LOCAL
                    answered.complete(false)
                    onEnd()
                }
            },
            onSetActive = { if (isLive) onHold(false) },
            onSetInactive = { if (isLive) onHold(true) },
        ) {
            control = this
            launch {
                // The ring may have been answered or ended while Telecom was adding it.
                val cause = endCause
                if (cause != null) disconnect(DisconnectCause(cause))
                else if (answered.isCompleted && systemAnswer == null) answer(CallAttributesCompat.CALL_TYPE_VIDEO_CALL)
            }
            launch {
                if (!answered.await()) return@launch
                if (currentCallEndpoint.firstOrNull()?.type != CallEndpointCompat.TYPE_EARPIECE) return@launch
                availableEndpoints.firstOrNull()
                    ?.firstOrNull { it.type == CallEndpointCompat.TYPE_SPEAKER }
                    ?.let { requestEndpointChange(it) }
            }
        }
    }

    /** A headset, car or watch answered. Succeeds only once the app has really answered. */
    private suspend fun answerFromSystem() {
        if (answered.isCompleted) return
        val pending = CompletableDeferred<Unit>()
        systemAnswer = pending
        onSystemAnswer()
        // Android can block the call screen from opening in the background. Failing here
        // leaves the phone ringing, so the user can still answer on it.
        withTimeoutOrNull(SYSTEM_ANSWER_TIMEOUT_MS) { pending.await() }
            ?: throw IllegalStateException("The call screen did not answer")
    }

    /** The app answered the call. */
    fun answer() {
        if (!isLive || answered.isCompleted) return
        answered.complete(true)
        val pending = systemAnswer
        if (pending != null) {
            pending.complete(Unit)
            return
        }
        val active = control ?: return
        active.launch {
            if (active.answer(CallAttributesCompat.CALL_TYPE_VIDEO_CALL) is CallControlResult.Error) {
                Log.w("DoorbellCompanion", "Telecom did not accept the answer")
                end()
            }
        }
    }

    /** Takes the audio back from another call. */
    fun resume(onResumed: () -> Unit) {
        val active = control?.takeIf { isLive } ?: return
        active.launch {
            if (active.setActive() is CallControlResult.Success) onResumed()
        }
    }

    fun end(cause: Int = DisconnectCause.LOCAL) {
        if (!isLive) return
        endCause = cause
        answered.complete(false)
        val active = control ?: return
        active.launch { active.disconnect(DisconnectCause(cause)) }
    }
}
