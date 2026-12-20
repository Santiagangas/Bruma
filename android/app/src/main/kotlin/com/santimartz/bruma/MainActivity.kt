package com.santimartz.bruma

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        MethodChannel(messenger, "bruma/tracker").setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    askNotificationPermission()
                    ExplorationService.start(this, call.argument<Boolean>("live") ?: true)
                    result.success(null)
                }
                "stop" -> {
                    ExplorationService.stop(this)
                    result.success(null)
                }
                "status" -> {
                    // A session Android stopped on its own is picked up again.
                    if (!ExplorationService.running && ExplorationService.wanted(this)) {
                        ExplorationService.start(this, true)
                    }
                    result.success(
                        mapOf(
                            "running" to ExplorationService.wanted(this),
                            "startedAt" to ExplorationService.startedAt(this),
                        )
                    )
                }
                "live" -> {
                    ExplorationService.setLive(call.argument<Boolean>("live") ?: true)
                    result.success(null)
                }
                "take" -> result.success(FixLog.takeAll(this))
                else -> result.notImplemented()
            }
        }

        EventChannel(messenger, "bruma/tracker/events").setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                    FixLog.listener = { events.success(it) }
                }

                override fun onCancel(arguments: Any?) {
                    FixLog.listener = null
                }
            }
        )
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        // The app is closing; the service keeps recording to the file.
        FixLog.listener = null
        super.cleanUpFlutterEngine(flutterEngine)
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
}
