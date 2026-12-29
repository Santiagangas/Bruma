import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Talks to the native Android service that records exploration sessions
/// (android/.../ExplorationService.kt). It keeps recording with the app
/// closed and hands readings over in batches when the app is not on screen.
class NativeTracker {
  static const _methods = MethodChannel('bruma/tracker');
  static const _events = EventChannel('bruma/tracker/events');

  static bool get supported => !kIsWeb && Platform.isAndroid;

  /// "fixes" when new readings are waiting, "stopped" when the session was
  /// stopped from the notification.
  Stream<String> get events =>
      _events.receiveBroadcastStream().map((e) => '$e');

  /// Starts (or continues) the session. It goes on with the screen off,
  /// with another app on top and after the app is closed, until stopped.
  Future<void> start() => _methods.invokeMethod('start');

  Future<void> stop() => _methods.invokeMethod('stop');

  /// Whether a session is going on, since when, and whether the phone had
  /// stopped the recording (it was started again just now).
  Future<({bool running, DateTime? since, bool restarted})> status() async {
    final m = await _methods.invokeMapMethod<String, Object?>('status') ?? {};
    final at = (m['startedAt'] as num?)?.toInt() ?? 0;
    return (
      running: m['running'] == true,
      since: at > 0 ? DateTime.fromMillisecondsSinceEpoch(at) : null,
      restarted: m['restarted'] == true,
    );
  }

  /// What keeps the session alive on this phone.
  Future<KeepAliveStatus> keepAlive() async {
    final m =
        await _methods.invokeMapMethod<String, Object?>('keepAlive') ?? {};
    return KeepAliveStatus(
      battery: m['battery'] == true,
      background: m['background'] == true,
      notifications: m['notifications'] == true,
      brand: '${m['brand'] ?? ''}',
    );
  }

  /// Opens a phone setting: "battery", "autostart", "notifications" or
  /// "app". Returns false if the phone has no such screen.
  Future<bool> openSetting(String which) async =>
      await _methods.invokeMethod<bool>('openSetting', {'which': which}) ??
      false;

  /// Takes every waiting reading as CSV lines
  /// (lat,lon,accuracy,timeMillis,speed,heading).
  Future<String> take() async =>
      await _methods.invokeMethod<String>('take') ?? '';
}

class KeepAliveStatus {
  const KeepAliveStatus({
    required this.battery,
    required this.background,
    required this.notifications,
    required this.brand,
  });

  /// Left out of battery optimization.
  final bool battery;

  /// Location allowed all the time.
  final bool background;
  final bool notifications;

  /// Phone maker, lower case ("tecno", "xiaomi"…).
  final String brand;

  bool get allSet => battery && background && notifications;
}
