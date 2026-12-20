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

  /// Starts (or continues) the session. [live] delivers readings at once,
  /// for when the map is on screen.
  Future<void> start({required bool live}) =>
      _methods.invokeMethod('start', {'live': live});

  Future<void> stop() => _methods.invokeMethod('stop');

  Future<void> setLive(bool live) =>
      _methods.invokeMethod('live', {'live': live});

  /// Whether a session is going on, and since when.
  Future<({bool running, DateTime? since})> status() async {
    final m = await _methods.invokeMapMethod<String, Object?>('status') ?? {};
    final at = (m['startedAt'] as num?)?.toInt() ?? 0;
    return (
      running: m['running'] == true,
      since: at > 0 ? DateTime.fromMillisecondsSinceEpoch(at) : null,
    );
  }

  /// Takes every waiting reading as CSV lines
  /// (lat,lon,accuracy,timeMillis,speed,heading).
  Future<String> take() async =>
      await _methods.invokeMethod<String>('take') ?? '';
}
