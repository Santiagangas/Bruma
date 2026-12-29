package com.santimartz.bruma

import android.Manifest
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {

    private var receiver: BroadcastReceiver? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        migrateOldSession()

        MethodChannel(messenger, "bruma/tracker").setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    askNotificationPermission()
                    ExplorationService.start(this)
                    result.success(null)
                }
                "stop" -> {
                    ExplorationService.stop(this)
                    result.success(null)
                }
                "status" -> {
                    // A session the phone stopped is picked up again.
                    var restarted = false
                    if (Session.active(this) && !ExplorationService.running(this)) {
                        ExplorationService.start(this)
                        restarted = true
                    }
                    result.success(
                        mapOf(
                            "running" to Session.active(this),
                            "startedAt" to Session.startedAt(this),
                            "restarted" to restarted,
                        )
                    )
                }
                // Readings are always live now; kept for older callers.
                "live" -> result.success(null)
                "take" -> result.success(FixLog.takeAll(this))
                "keepAlive" -> result.success(keepAliveStatus())
                "openSetting" -> {
                    result.success(openSetting(call.argument<String>("which") ?: ""))
                }
                else -> result.notImplemented()
            }
        }

        EventChannel(messenger, "bruma/tracker/events").setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                    unregister()
                    val r = object : BroadcastReceiver() {
                        override fun onReceive(context: Context, intent: Intent) {
                            events.success(intent.getStringExtra("event") ?: "fixes")
                        }
                    }
                    ContextCompat.registerReceiver(
                        this@MainActivity, r, IntentFilter(FixLog.ACTION_EVENT),
                        ContextCompat.RECEIVER_NOT_EXPORTED
                    )
                    receiver = r
                }

                override fun onCancel(arguments: Any?) = unregister()
            }
        )
    }

    private fun unregister() {
        receiver?.let {
            try {
                unregisterReceiver(it)
            } catch (_: Exception) {
            }
        }
        receiver = null
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        // The app is closing; the service keeps recording to the file.
        unregister()
        super.cleanUpFlutterEngine(flutterEngine)
    }

    /** Sessions started by the previous version were kept in preferences. */
    private fun migrateOldSession() {
        val prefs = getSharedPreferences("bruma_tracker", Context.MODE_PRIVATE)
        if (prefs.getBoolean("active", false)) {
            if (!Session.active(this)) Session.begin(this)
            prefs.edit().putBoolean("active", false).apply()
        }
    }

    /** Android 13+ hides the session notification (and its Stop button)
     *  without this permission. */
    private fun askNotificationPermission() {
        if (Build.VERSION.SDK_INT >= 33 &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            ActivityCompat.requestPermissions(
                this, arrayOf(Manifest.permission.POST_NOTIFICATIONS), 41
            )
        }
    }

    private fun keepAliveStatus(): Map<String, Any> {
        val power = getSystemService(PowerManager::class.java)
        val background = Build.VERSION.SDK_INT < 29 ||
            ContextCompat.checkSelfPermission(
                this, Manifest.permission.ACCESS_BACKGROUND_LOCATION
            ) == PackageManager.PERMISSION_GRANTED
        val notifications = Build.VERSION.SDK_INT < 33 ||
            ContextCompat.checkSelfPermission(
                this, Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED
        return mapOf(
            "battery" to power.isIgnoringBatteryOptimizations(packageName),
            "background" to background,
            "notifications" to notifications,
            "brand" to Build.MANUFACTURER.lowercase(),
        )
    }

    /** Opens one of the phone settings that keep Bruma alive. Returns
     *  false if nothing could be opened. */
    private fun openSetting(which: String): Boolean {
        val app = Uri.parse("package:$packageName")
        val candidates: List<Intent> = when (which) {
            "battery" -> listOf(
                Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).setData(app),
                Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS),
            )
            // Phone makers' own "auto start" managers. OPPO's newer
            // versions and Samsung keep these settings in the app's own
            // page, the last fallback.
            "autostart" -> listOf(
                component("com.transsion.phonemaster",
                    "com.cyin.himgr.autostart.AutoStartActivity"),
                component("com.transsion.phonemaster",
                    "com.cyin.himgr.applicationmanager.view.activities.AppManagerActivity"),
                component("com.miui.securitycenter",
                    "com.miui.permcenter.autostart.AutoStartManagementActivity"),
                component("com.huawei.systemmanager",
                    "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity"),
                component("com.coloros.safecenter",
                    "com.coloros.safecenter.permission.startup.StartupAppListActivity"),
                component("com.vivo.permissionmanager",
                    "com.vivo.permissionmanager.activity.BgStartUpManagerActivity"),
                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).setData(app),
            )
            // Where Google keeps the Timeline and its export.
            "location" -> listOf(
                Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS),
                Intent(Settings.ACTION_SETTINGS),
            )
            "notifications" -> listOf(
                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                    .putExtra(Settings.EXTRA_APP_PACKAGE, packageName),
                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).setData(app),
            )
            else -> listOf(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).setData(app))
        }
        for (intent in candidates) {
            try {
                startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                return true
            } catch (e: Exception) {
                Log.d("BrumaTracker", "No disponible: $intent")
            }
        }
        return false
    }

    private fun component(pkg: String, cls: String) =
        Intent().setComponent(ComponentName(pkg, cls))
}
