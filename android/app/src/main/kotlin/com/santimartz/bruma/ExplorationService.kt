package com.santimartz.bruma

import android.app.ActivityManager
import android.app.AlarmManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import com.google.android.gms.location.FusedLocationProviderClient
import com.google.android.gms.location.LocationCallback
import com.google.android.gms.location.LocationRequest
import com.google.android.gms.location.LocationResult
import com.google.android.gms.location.LocationServices
import com.google.android.gms.location.Priority

/**
 * Records the exploration session on its own, so it keeps going with the
 * screen off, with another app on top, and after the app is closed or
 * cleared from the recent apps list.
 *
 * It runs in its own small process (":tracker" in the manifest): when
 * Android or a memory cleaner closes the app, the heavy app process goes
 * and this one stays. Readings go to [FixLog] and the app is told about
 * them right away.
 *
 * If the phone still stops it, a [Watchdog] alarm starts it again, and
 * the gap is filled in when readings resume.
 */
class ExplorationService : Service() {

    companion object {
        private const val TAG = "BrumaTracker"
        const val ACTION_START = "com.santimartz.bruma.START"
        const val ACTION_STOP = "com.santimartz.bruma.STOP"
        private const val CHANNEL = "exploration"
        private const val NOTIFICATION_ID = 7

        /** One reading every 4 s or 8 m. */
        private const val INTERVAL_MS = 4_000L
        private const val MIN_DISTANCE_M = 8f

        /** The CPU is kept awake for the session, renewed with every
         *  reading so a forgotten session cannot hold it forever. */
        private const val WAKE_MS = 30 * 60_000L

        fun start(context: Context) {
            val intent = Intent(context, ExplorationService::class.java)
                .setAction(ACTION_START)
            ContextCompat.startForegroundService(context, intent)
        }

        /** Asks the running service to stop (it lives in another process). */
        fun stop(context: Context) {
            Session.end(context)
            Watchdog.cancel(context)
            if (running(context)) {
                try {
                    context.startService(
                        Intent(context, ExplorationService::class.java).setAction(ACTION_STOP)
                    )
                } catch (e: Exception) {
                    Log.w(TAG, "No se pudo detener el servicio", e)
                }
            }
        }

        /** Whether the service is alive right now (in any process). */
        @Suppress("DEPRECATION")
        fun running(context: Context): Boolean {
            val am = context.getSystemService(ActivityManager::class.java)
            return am.getRunningServices(Int.MAX_VALUE).any {
                it.service.className == ExplorationService::class.java.name &&
                    it.service.packageName == context.packageName
            }
        }
    }

    private lateinit var client: FusedLocationProviderClient
    private var started = false
    private var wakeLock: PowerManager.WakeLock? = null

    private val callback = object : LocationCallback() {
        override fun onLocationResult(result: LocationResult) {
            holdWake()
            try {
                FixLog.append(this@ExplorationService, result.locations)
            } catch (e: Exception) {
                Log.w(TAG, "No se pudo guardar la posición", e)
            }
            FixLog.notify(this@ExplorationService, "fixes")
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        client = LocationServices.getFusedLocationProviderClient(this)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            finish()
            return START_NOT_STICKY
        }
        // Started again by Android or by the watchdog: carry on only if the
        // session was never stopped.
        if (intent?.action != ACTION_START && !Session.active(this)) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (!showNotification()) {
            // Not allowed to run right now; the watchdog tries again.
            Watchdog.schedule(this)
            stopSelf()
            return START_NOT_STICKY
        }
        Session.begin(this)
        Watchdog.schedule(this)
        holdWake()
        if (!started) {
            started = true
            requestUpdates()
        }
        return START_STICKY
    }

    private fun showNotification(): Boolean {
        val manager = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL, "Exploración", NotificationManager.IMPORTANCE_LOW)
                    .apply { setShowBadge(false) }
            )
        }
        val open = packageManager.getLaunchIntentForPackage(packageName)?.let {
            PendingIntent.getActivity(this, 0, it, PendingIntent.FLAG_IMMUTABLE)
        }
        val stop = PendingIntent.getService(
            this, 1,
            Intent(this, ExplorationService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val notification = NotificationCompat.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_bruma)
            .setContentTitle("Bruma está explorando")
            .setContentText("Despejando la niebla a tu paso")
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setContentIntent(open)
            .addAction(0, "Detener", stop)
            .build()
        return try {
            ServiceCompat.startForeground(
                this, NOTIFICATION_ID, notification,
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q)
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION else 0
            )
            true
        } catch (e: Exception) {
            // No location permission, or not allowed to start from here.
            Log.w(TAG, "No se pudo iniciar la exploración", e)
            false
        }
    }

    /** Keeps the processor running for the session. Some phones (Tecno,
     *  Xiaomi, Samsung…) otherwise put the app to sleep a few minutes after
     *  another app comes to the front or the screen goes off. */
    private fun holdWake() {
        val lock = wakeLock ?: getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Bruma::exploration")
            .apply { setReferenceCounted(false) }
            .also { wakeLock = it }
        lock.acquire(WAKE_MS)
    }

    private fun releaseWake() {
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
    }

    /** Readings are always delivered at once (no batching): batched
     *  requests are the first thing some phones drop in the background. */
    private fun requestUpdates() {
        val request = LocationRequest.Builder(Priority.PRIORITY_HIGH_ACCURACY, INTERVAL_MS)
            .setMinUpdateDistanceMeters(MIN_DISTANCE_M)
            .setMinUpdateIntervalMillis(2_000L)
            .setMaxUpdateDelayMillis(0L)
            .setWaitForAccurateLocation(false)
            .build()
        try {
            client.removeLocationUpdates(callback)
            client.requestLocationUpdates(request, callback, Looper.getMainLooper())
        } catch (e: SecurityException) {
            Log.w(TAG, "Sin permiso de ubicación", e)
            finish()
        }
    }

    /** Closed or cleared from the recent apps list: the session goes on.
     *  Some phones stop the service with the task anyway; the watchdog
     *  brings it back. */
    override fun onTaskRemoved(rootIntent: Intent?) {
        if (Session.active(this)) Watchdog.schedule(this, soon = true)
        super.onTaskRemoved(rootIntent)
    }

    /** Ends the session for good (the user stopped it). */
    private fun finish() {
        Session.end(this)
        Watchdog.cancel(this)
        client.removeLocationUpdates(callback)
        releaseWake()
        started = false
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf()
        FixLog.notify(this, "stopped")
    }

    override fun onDestroy() {
        client.removeLocationUpdates(callback)
        releaseWake()
        // Stopped by the system while the session goes on: come back.
        if (Session.active(this)) Watchdog.schedule(this, soon = true)
        super.onDestroy()
    }
}

/**
 * Checks every few minutes, while a session goes on, that the service is
 * still recording, and starts it again if the phone stopped it.
 */
class Watchdog : BroadcastReceiver() {

    companion object {
        private const val EVERY_MS = 3 * 60_000L
        private const val SOON_MS = 5_000L

        private fun pending(context: Context) = PendingIntent.getBroadcast(
            context, 2, Intent(context, Watchdog::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        fun schedule(context: Context, soon: Boolean = false) {
            val am = context.getSystemService(AlarmManager::class.java)
            val at = SystemClock.elapsedRealtime() + if (soon) SOON_MS else EVERY_MS
            try {
                if (Build.VERSION.SDK_INT >= 31 && !am.canScheduleExactAlarms()) {
                    am.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, at, pending(context))
                } else {
                    am.setExactAndAllowWhileIdle(
                        AlarmManager.ELAPSED_REALTIME_WAKEUP, at, pending(context)
                    )
                }
            } catch (e: Exception) {
                Log.w("BrumaTracker", "No se pudo programar la vigilancia", e)
            }
        }

        fun cancel(context: Context) {
            context.getSystemService(AlarmManager::class.java).cancel(pending(context))
        }
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (!Session.active(context)) return
        if (ExplorationService.running(context)) {
            schedule(context)
            return
        }
        try {
            ContextCompat.startForegroundService(
                context, Intent(context, ExplorationService::class.java)
            )
        } catch (e: Exception) {
            // Not allowed from the background on this phone: next time.
            Log.w("BrumaTracker", "No se pudo reanudar la exploración", e)
            schedule(context)
        }
    }
}
