package nl.niek.doorbellcompanion

import android.os.SystemClock
import android.util.Log
import android.view.Choreographer
import android.view.View
import android.view.ViewGroup
import org.webrtc.SurfaceViewRenderer
import org.webrtc.VideoFrame
import org.webrtc.VideoSink
import org.webrtc.VideoTrack
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.ceil
import kotlin.math.max

/** A second sink only while filling the screen. Playback never waits for the detector. */
internal class MotionSink(
    private val track: VideoTrack,
    private val video: SurfaceViewRenderer,
    private val extraRotation: Int,
) : VideoSink, Choreographer.FrameCallback {
    companion object {
        init { System.loadLibrary("motion") }
    }

    private external fun stateSize(): Int
    private external fun step(state: FloatArray, x: Float, y: Float, seconds: Float): Boolean
    private external fun sample(
        state: ByteBuffer, y: ByteBuffer, stride: Int, width: Int, height: Int,
        rotation: Int, ms: Long, focus: FloatArray,
    )

    private val tracker = ByteBuffer.allocateDirect(stateSize())
    private val focus = floatArrayOf(0.5f, 0.5f)
    private val busy = AtomicBoolean()
    private var nextSample = 0L
    private var closed = false
    private val viewport = video.parent as View
    private var aspect = 0f
    private var x = 0.5f
    private var y = 0.5f
    private val clock = Choreographer.getInstance()
    private val pan = FloatArray(4) // x, y and their velocities
    private var targetX = 0f
    private var targetY = 0f
    private var lastFrame = 0L
    private val resize = View.OnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> position(false) }

    init {
        viewport.addOnLayoutChangeListener(resize)
        track.addSink(this)
    }

    fun close() {
        closed = true
        track.removeSink(this)
        viewport.removeOnLayoutChangeListener(resize)
        clock.removeFrameCallback(this)
        video.translationX = 0f
        video.translationY = 0f
        video.layoutParams = video.layoutParams.apply {
            width = ViewGroup.LayoutParams.WRAP_CONTENT
            height = ViewGroup.LayoutParams.WRAP_CONTENT
        }
    }

    override fun onFrame(frame: VideoFrame) {
        val now = SystemClock.elapsedRealtime()
        if (now < nextSample || !busy.compareAndSet(false, true)) return
        nextSample = now + 190
        frame.retain()
        HomeAssistantAuth.ioExecutor.execute {
            try {
                val buffer = frame.buffer
                // Detect in the upright picture that the user sees.
                val rotation = (frame.rotation + extraRotation) % 360
                // Scale textures before GPU readback. CPU-backed frames already have a Y plane.
                val small = if (buffer is VideoFrame.TextureBuffer) {
                    val rotated = rotation % 180 != 0
                    buffer.cropAndScale(0, 0, buffer.width, buffer.height,
                        if (rotated) 120 else 160, if (rotated) 160 else 120)
                } else null
                val pixels = try { (small ?: buffer).toI420() } finally { small?.release() }
                    ?: return@execute
                try {
                    sample(tracker, pixels.dataY, pixels.strideY, pixels.width, pixels.height,
                        rotation, now, focus)
                } finally {
                    pixels.release()
                }
                val ratio = if (rotation % 180 == 0) buffer.width.toFloat() / buffer.height
                    else buffer.height.toFloat() / buffer.width
                val fx = focus[0]
                val fy = focus[1]
                video.post {
                    if (closed || (aspect == ratio && x == fx && y == fy)) return@post
                    val animate = aspect == ratio
                    aspect = ratio
                    x = fx
                    y = fy
                    position(animate)
                }
            } catch (error: RuntimeException) {
                // A texture can become unavailable as a call disconnects.
                Log.w("DoorbellCompanion", "Skipping motion sample: ${error.javaClass.simpleName}")
            } finally {
                frame.release()
                busy.set(false)
            }
        }
    }

    // Give the centered surface the full scaled frame. Only translate the overflow.
    private fun position(animate: Boolean) {
        val w = viewport.width
        val h = viewport.height
        if (aspect <= 0 || w == 0 || h == 0) return
        val width = max(w, ceil(h * aspect).toInt())
        val height = max(h, ceil(w / aspect).toInt())
        if (video.layoutParams.width != width || video.layoutParams.height != height) {
            video.layoutParams = video.layoutParams.apply {
                this.width = width
                this.height = height
            }
        }
        val dx = (width - w) / 2f
        val dy = (height - h) / 2f
        targetX = (0.5f - x).coerceIn(-dx / width, dx / width)
        targetY = (0.5f - y).coerceIn(-dy / height, dy / height)
        if (!animate) {
            clock.removeFrameCallback(this)
            lastFrame = 0L
            pan[0] = targetX
            pan[1] = targetY
            pan[2] = 0f
            pan[3] = 0f
            video.translationX = targetX * width
            video.translationY = targetY * height
        } else if (lastFrame == 0L && (targetX != pan[0] || targetY != pan[1])) {
            lastFrame = System.nanoTime()
            clock.postFrameCallback(this)
        }
    }

    override fun doFrame(frameTimeNanos: Long) {
        if (closed) return
        val seconds = (frameTimeNanos - lastFrame).coerceAtLeast(0L) / 1e9f
        val moving = step(pan, targetX, targetY, seconds)
        video.translationX = pan[0] * video.width
        video.translationY = pan[1] * video.height
        lastFrame = if (moving) frameTimeNanos else 0L
        if (moving) clock.postFrameCallback(this)
    }
}
