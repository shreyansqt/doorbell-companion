package nl.niek.doorbellcompanion

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Matrix

/** Degrees the app turns the camera picture clockwise, for a camera mounted on its side. */
internal object CameraRotation {
    private const val KEY = "cameraRotation"

    fun get(context: Context) = HomeAssistantAuth.prefs(context).getInt(KEY, 90)

    fun set(context: Context, degrees: Int) {
        if (degrees in listOf(0, 90, 180, 270)) HomeAssistantAuth.prefs(context).edit().putInt(KEY, degrees).apply()
    }

    fun rotate(context: Context, bitmap: Bitmap): Bitmap {
        val degrees = get(context)
        if (degrees == 0) return bitmap
        val matrix = Matrix().apply { postRotate(degrees.toFloat()) }
        return Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, matrix, true)
    }
}
