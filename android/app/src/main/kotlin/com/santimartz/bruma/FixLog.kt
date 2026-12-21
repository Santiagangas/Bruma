package com.santimartz.bruma

import android.content.Context
import android.content.Intent
import android.location.Location
import java.io.File
import java.io.RandomAccessFile

/**
 * GPS readings waiting for the Flutter side, kept in a file so nothing is
 * lost if the app is closed or Android stops the process.
 *
 * The recording service runs in its own process (":tracker"), so the file
 * is guarded with a file lock, which works across processes, and the app
 * is told about new readings with a broadcast only this app can receive.
 *
 * One line per reading: lat,lon,accuracy,timeMillis,speed,heading
 * (speed and heading are -1 when unknown).
 */
object FixLog {
    private const val FILE = "pending_fixes.csv"
    private const val LOCK = "pending_fixes.lock"

    /** Broadcast sent by the service: extra "event" is "fixes" or "stopped". */
    const val ACTION_EVENT = "com.santimartz.bruma.TRACKER_EVENT"

    private inline fun <T> locked(context: Context, block: () -> T): T {
        RandomAccessFile(File(context.filesDir, LOCK), "rw").use { raf ->
            raf.channel.lock().use { return block() }
        }
    }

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
        locked(context) { File(context.filesDir, FILE).appendText(text) }
    }

    /** Returns every waiting reading and clears the file. */
    fun takeAll(context: Context): String = locked(context) {
        val file = File(context.filesDir, FILE)
        if (!file.exists()) return@locked ""
        val text = file.readText()
        file.delete()
        text
    }

    fun notify(context: Context, event: String) {
        context.sendBroadcast(
            Intent(ACTION_EVENT)
                .setPackage(context.packageName)
                .putExtra("event", event)
        )
    }
}

/**
 * Whether a session is going on, kept in a file: shared preferences are
 * cached per process and would not see what the other process wrote.
 */
object Session {
    private const val FILE = "session_active"

    private fun file(context: Context) = File(context.filesDir, FILE)

    fun active(context: Context) = file(context).exists()

    fun startedAt(context: Context): Long =
        try {
            file(context).readText().trim().toLong()
        } catch (e: Exception) {
            0L
        }

    fun begin(context: Context) {
        if (!active(context)) file(context).writeText("${System.currentTimeMillis()}")
    }

    fun end(context: Context) {
        file(context).delete()
    }
}
