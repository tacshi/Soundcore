import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:provider/provider.dart';

import 'state/recorder_controller.dart';
import 'platform/recording_shortcut_service.dart';
import 'platform/system_wake_service.dart';
import 'theme/app_theme.dart';
import 'ui/shell.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (defaultTargetPlatform == TargetPlatform.iOS ||
      defaultTargetPlatform == TargetPlatform.macOS) {
    try {
      // Must be set before RecorderController creates BleService. This lets
      // Core Bluetooth restore active connections after background eviction.
      await FlutterBluePlus.setOptions(restoreState: true);
    } catch (error) {
      debugPrint('[BLE] State restoration setup failed: $error');
    }
  }
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.dark,
      statusBarBrightness: Brightness.light,
      systemNavigationBarColor: AppColors.bg,
      systemNavigationBarIconBrightness: Brightness.dark,
    ),
  );
  final controller = RecorderController();
  runApp(SoundcoreManagerApp(controller: controller));
  unawaited(
    RecordingShortcutService.instance.initialize(
      onStartRecording: controller.requestRecordingFromShortcut,
    ),
  );
  unawaited(
    SystemWakeService.instance.initialize(onWake: controller.probeAfterWake),
  );
}

class SoundcoreManagerApp extends StatefulWidget {
  const SoundcoreManagerApp({super.key, this.controller});

  final RecorderController? controller;

  @override
  State<SoundcoreManagerApp> createState() => _SoundcoreManagerAppState();
}

class _SoundcoreManagerAppState extends State<SoundcoreManagerApp>
    with WidgetsBindingObserver {
  RecorderController? _ownedController;
  bool _wasInBackground = false;

  RecorderController get _controller =>
      widget.controller ?? (_ownedController ??= RecorderController());

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ownedController?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final inBackground =
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached;
    if (inBackground) {
      _wasInBackground = true;
    }
    _controller.setAppInBackground(inBackground);
    // On macOS, `resumed` fires on every window focus switch; macOS sleep/wake
    // recovery is handled exclusively by `SystemWakeService` (`NSWorkspace.didWakeNotification`).
    if (state == AppLifecycleState.resumed) {
      final wasInBackground = _wasInBackground;
      _wasInBackground = false;
      if (wasInBackground && defaultTargetPlatform != TargetPlatform.macOS) {
        unawaited(_controller.probeAfterWake(settleDelay: Duration.zero));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = MaterialApp(
      title: '安克录音豆',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light,
      home: const AppShell(),
    );
    return ChangeNotifierProvider.value(value: _controller, child: app);
  }
}
