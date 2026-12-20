package com.santimartz.bruma

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.Looper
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
 * screen off and even after the app is closed from the recent apps list.
 *
 * Readings go to [FixLog]. While the app is on screen they are delivered
 * right away; otherwise Android collects them and hands them over in
 * batches, letting the processor sleep in between.
 */
class ExplorationService : Service() {

    companion object {
        private const val TAG = "BrumaTracker"
        private const val ACTION_START = "com.santimartz.bruma.START"
        private const val ACTION_STOP = "com.santimartz.bruma.STOP"
        private const val EXTRA_LIVE = "live"
        private const val CHANNEL = "exploration"
        private const val NOTIFICATION_ID = 7
        private const val PREFS = "bruma_tracker"

        /** One reading every 5 s or 10 m, as in the Flutter-side settings. */
        private const val INTERVAL_MS = 5_000L
        private const val MIN_DISTANCE_M = 10f

        /** In the background, readings are handed over at most this late. */
        private const val BATCH_MS = 90_000L

        @Volatile
        private var instance: ExplorationService? = null

        val running: Boolean get() = instance != null

        fun start(context: Context, live: Boolean) {
            val intent = Intent(context, ExplorationService::class.java)
                .setAction(ACTION_START)
                .putExtra(EXTRA_LIVE, live)
            ContextCompat.startForegroundService(context, intent)
        }

        fun stop(context: Context) {
            val service = instance
            if (service != null) {
                service.finish()
            } else {
                prefs(context).edit().putBoolean("active", false).apply()
            }
        }

        fun setLive(live: Boolean) {
            instance?.applyLive(live)
        }

        /** True if a session was started and not stopped (even if Android
         *  has stopped the service for now). */
        fun wanted(context: Context) = prefs(context).getBoolean("active", false)

        fun startedAt(context: Context) = prefs(context).getLong("startedAt", 0L)

        private fun prefs(context: Context) =
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    }

    private lateinit var client: FusedLocationProviderClient
    private var live = true
    private var requesting = false

    private val callback = object : LocationCallback() {
        override fun onLocationResult(result: LocationResult) {
            FixLog.append(this@ExplorationService, result.locations)
            FixLog.notify("fixes")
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
        // A null intent means Android restarted us after stopping the
        // process: carry on only if the session was never stopped.
        if (intent == null && !wanted(this)) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (!showNotification()) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (instance == null) {
            instance = this
            val p = prefs(this)
            if (!p.getBoolean("active", false)) {
                p.edit()
                    .putBoolean("active", true)
                    .putLong("startedAt", System.currentTimeMillis())
                    .apply()
            }
        }
        // After a restart nobody is watching the screen: batch.
        live = intent?.getBooleanExtra(EXTRA_LIVE, true) ?: false
        requestUpdates()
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

    fun applyLive(value: Boolean) {
        if (live == value && requesting) return
        live = value
        requestUpdates()
    }

    private fun requestUpdates() {
        val request = LocationRequest.Builder(Priority.PRIORITY_HIGH_ACCURACY, INTERVAL_MS)
            .setMinUpdateDistanceMeters(MIN_DISTANCE_M)
            .setMinUpdateIntervalMillis(2_000L)
            .setMaxUpdateDelayMillis(if (live) 0L else BATCH_MS)
            .build()
        try {
            client.removeLocationUpdates(callback)
            client.requestLocationUpdates(request, callback, Looper.getMainLooper())
            requesting = true
        } catch (e: SecurityException) {
            Log.w(TAG, "Sin permiso de ubicación", e)
            finish()
        }
    }

    /** Ends the session for good (the user stopped it). */
    fun finish() {
        prefs(this).edit().putBoolean("active", false).apply()
        client.removeLocationUpdates(callback)
        requesting = false
        instance = null
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf()
        FixLog.notify("stopped")
    }

    override fun onDestroy() {
        client.removeLocationUpdates(callback)
        if (instance === this) instance = null
        super.onDestroy()
    }
}
