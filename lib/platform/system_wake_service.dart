import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Listens for native macOS `NSWorkspace.didWakeNotification` wake events so
/// the controller can proactively probe stale CoreBluetooth links.
class SystemWakeService {
  SystemWakeService._();

  static final SystemWakeService instance = SystemWakeService._();

  static const _channel = MethodChannel('com.anker.anker_recorder/system_wake');

  Future<void> Function()? _onWake;
  bool _initialized = false;

  Future<void> initialize({required Future<void> Function() onWake}) async {
    _onWake = onWake;
    if (!Platform.isMacOS || _initialized) return;
    _initialized = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'didWake') {
        final handler = _onWake;
        if (handler != null) {
          unawaited(handler());
        }
      }
    });
    debugPrint('[SystemWake] Registered macOS wake listener');
  }

  @visibleForTesting
  void resetForTesting() {
    _onWake = null;
    _initialized = false;
    _channel.setMethodCallHandler(null);
  }
}
