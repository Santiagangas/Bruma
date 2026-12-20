package com.santimartz.bruma

import android.content.Context
import android.location.Location
import android.os.Handler
import android.os.Looper
import java.io.File

/**
 * GPS readings waiting for the Flutter side, kept in a file so nothing is
 * lost if the app is closed or Android stops the process.
 *
 * One line per reading: lat,lon,accuracy,timeMillis,speed,heading
 * (speed and heading are -1 when unknown).
 */
object FixLog {
    private const val FILE = "pending_fixes.csv"

    /** Set while the Flutter side is listening; told about new readings. */
    @Volatile
    var listener: ((String) -> Unit)? = null

    private val main = Handler(Looper.getMainLooper())

    @Synchronized
    fun append(context: Context, locations: List<Location>) {
        if (locations.isEmpty()) return
        val text = buildString {
            for (l in locations) {
                append(l.latitude).append(',')
                append(l.longitude).append(',')
                append(if (l.hasAccuracy()) l.accuracy.toDouble() else 999.0).append(',')
                append(l.time).append(',')
                append(if (l.hasSpeed()) l.speed.toDouble() else -1.0).append(',')
                append(if (l.hasBearing()) l.bearing.toDouble() else -1.0).append('\n')
            }
        }
        File(context.filesDir, FILE).appendText(text)
    }

    /** Returns every waiting reading and clears the file. */
    @Synchronized
    fun takeAll(context: Context): String {
        val file = File(context.filesDir, FILE)
        if (!file.exists()) return ""
        val text = file.readText()
        file.delete()
        return text
    }

    fun notify(event: String) {
        main.post { listener?.invoke(event) }
    }
}
