import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';

import '../protocol/commands.dart';
import '../protocol/frame.dart';
import '../protocol/models.dart';
import 'advertisement.dart';
import 'uuids.dart';

/// BLE scan / connect / notify pipeline for D3200.
///
/// Discovery matches Feishu: passive BLE advertisement scan (no classic pairing).
/// Connection is a direct GATT connect to WRITE/NOTIFY characteristics.
class BleService {
  final _rxBuffer = <int>[];
  final _packetController = StreamController<DecodedPacket>.broadcast();
  final _scanController = StreamController<List<ScannedDevice>>.broadcast();
  final _connectionController = StreamController<bool>.broadcast();
  final _logController = StreamController<String>.broadcast();

  StreamSubscription<List<ScanResult>>? _scanSub;
  StreamSubscription<List<int>>? _notifySub;
  StreamSubscription<BluetoothConnectionState>? _connSub;

  BluetoothDevice? _device;
  BluetoothCharacteristic? _writeChar;

  /// True only after write/notify characteristics are ready.
  bool _fullyReady = false;

  /// True while [connect] is in progress (suppresses spurious disconnect UI).
  bool _connecting = false;

  /// On iOS, background BLE scans MUST filter by service UUID (`withServices: []`
  /// delivers zero advertisements in the background).
  bool backgroundScan = false;

  /// True while `BleFilePull` or `RealtimeBleStream` is actively consuming slices.
  bool hasActiveTransferConsumer = false;

  /// Timestamp of the last stray `1A/08` / `1A/12` slice received with no active
  /// consumer (recorder still draining a cancelled transfer).
  DateTime? lastStraySliceAt;
  int straySliceCount = 0;

  /// Raw ads seen this scan (for diagnostics).
  int adsSeen = 0;

  final Map<String, ScannedDevice> _found = {};
  final Set<String> _loggedIds = {};

  Stream<DecodedPacket> get packets => _packetController.stream;
  Stream<List<ScannedDevice>> get scanResults => _scanController.stream;
  Stream<bool> get connectionState => _connectionController.stream;
  Stream<String> get logs => _logController.stream;

  bool get isConnected => _device != null && _writeChar != null && _fullyReady;
  bool get isConnecting => _connecting;
  BluetoothDevice? get device => _device;

  /// Current maximum ATT write payload in bytes (`mtu - 3`), or null when offline.
  int? get currentWriteLimit {
    final d = _device;
    if (d == null || !isConnected) return null;
    final mtu = d.mtuNow;
    return max(20, mtu - 3);
  }

  /// True when the link is still at the default 20-byte write limit (common on
  /// iOS CoreBluetooth state-restored links before MTU negotiation finishes).
  bool get isLowMtu {
    final limit = currentWriteLimit;
    return limit != null && limit <= 20;
  }

  /// Whether a failed `2E/01` ECDH handshake should drop and re-establish the
  /// BLE connection instead of retrying on a stale/low-MTU link.
  bool get shouldDropOnHandshakeFailure =>
      isLowMtu || (Platform.isIOS && _device != null);

  /// Elapsed time since the last unconsumed `1A/08` / `1A/12` slice, or null.
  Duration? straySliceAge({DateTime? now}) {
    final last = lastStraySliceAt;
    if (last == null) return null;
    return (now ?? DateTime.now()).difference(last);
  }

  /// Wait briefly for CoreBluetooth MTU negotiation to exceed the 20-byte
  /// default before sending the 75-byte `2E/01` ECDH handshake.
  Future<int?> waitForUsableMtu({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    if (!isConnected) return null;
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final limit = currentWriteLimit;
      if (limit == null || limit > 20 || !DateTime.now().isBefore(deadline)) {
        return limit;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  void _log(String msg) {
    debugPrint('[BLE] $msg');
    if (!_logController.isClosed) _logController.add(msg);
  }

  void _emitConnection(bool up) {
    if (!_connectionController.isClosed) {
      _connectionController.add(up);
    }
  }

  Future<bool> ensurePermissions() async {
    if (Platform.isMacOS) {
      // macOS uses entitlements + system prompt on first CBCentral use.
      return true;
    }
    if (Platform.isAndroid) {
      final statuses = await [
        Permission.bluetoothScan,
        Permission.bluetoothConnect,
        Permission.locationWhenInUse,
      ].request();
      return statuses.values.every((s) => s.isGranted || s.isLimited);
    }
    if (Platform.isIOS) {
      final s = await Permission.bluetooth.request();
      return s.isGranted || s.isLimited || s.isRestricted;
    }
    return true;
  }

  /// Wait until CoreBluetooth / the adapter leaves the transient `unknown`
  /// state. macOS often reports `unknown` for a few hundred ms even when
  /// Control Center already shows Bluetooth On — treating that as "off"
  /// was a false negative.
  Future<BluetoothAdapterState> _waitForStableAdapterState({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    // Kick the platform channel so macOS creates CBCentralManager.
    final stream = FlutterBluePlus.adapterState;

    try {
      return await stream
          .where(
            (s) =>
                s != BluetoothAdapterState.unknown &&
                s != BluetoothAdapterState.turningOn &&
                s != BluetoothAdapterState.turningOff,
          )
          .first
          .timeout(timeout);
    } on TimeoutException {
      final now = FlutterBluePlus.adapterStateNow;
      _log('Adapter state still unsettled after ${timeout.inSeconds}s → $now');
      return now;
    }
  }

  /// Ensures we can scan/connect. Throws a human-readable [Exception] on hard fail.
  Future<void> ensureBluetoothReady() async {
    if (!await FlutterBluePlus.isSupported) {
      throw Exception('此设备不支持蓝牙低功耗（BLE）。');
    }

    var state = await _waitForStableAdapterState();
    _log('Adapter state: $state');

    if (state == BluetoothAdapterState.on) return;

    if (state == BluetoothAdapterState.unauthorized) {
      throw Exception(
        Platform.isMacOS
            ? '安克录音豆未获得蓝牙权限。\n'
                  '系统设置 → 隐私与安全性 → 蓝牙 → 启用本应用后重试。'
            : '蓝牙权限被拒绝。请允许安克录音豆使用蓝牙后重试。',
      );
    }

    if (state == BluetoothAdapterState.unavailable) {
      throw Exception('此设备上蓝牙不可用。');
    }

    if (state == BluetoothAdapterState.off) {
      // Android can request turn-on; macOS must be toggled in Control Center.
      if (Platform.isAndroid) {
        try {
          _log('Requesting Bluetooth turnOn…');
          await FlutterBluePlus.turnOn(timeout: 20);
          state = await _waitForStableAdapterState(
            timeout: const Duration(seconds: 15),
          );
          if (state == BluetoothAdapterState.on) return;
        } catch (e) {
          _log('turnOn failed: $e');
        }
      }
      throw Exception(
        '应用检测到蓝牙似乎已关闭。\n'
        '请在控制中心确认蓝牙已开启，然后重新扫描。\n'
        '若仍卡住：完全退出应用后重开（macOS 权限提示）。',
      );
    }

    // Still unknown after wait — on macOS try scanning anyway (CB may work).
    if (state == BluetoothAdapterState.unknown &&
        (Platform.isMacOS || Platform.isIOS)) {
      _log('Proceeding with uncertain adapter state on Apple platform');
      return;
    }

    throw Exception('蓝牙未就绪（状态：$state）。');
  }

  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    await ensurePermissions();
    await ensureBluetoothReady();

    _found.clear();
    _loggedIds.clear();
    adsSeen = 0;
    _scanController.add([]);
    await _stopScanAndWait();

    _scanSub = FlutterBluePlus.scanResults.listen((results) {
      for (final r in results) {
        adsSeen++;
        final id = r.device.remoteId.str;

        // Log each unique peripheral once (helps debug empty D3200 filter).
        if (_loggedIds.add(id)) {
          _log('ADV ${AdvertisementParser.debugSummary(r)}');
        }

        final parsed = AdvertisementParser.tryParse(r);
        if (parsed != null) {
          // CoreBluetooth may surface the same physical peripheral under more
          // than one transient identifier. The D3200 advertisement includes
          // its stable MAC, so use that as the scan-list identity when present.
          final mac = parsed.macAddress
              ?.replaceAll(':', '')
              .trim()
              .toUpperCase();
          final scanKey = mac != null && mac.isNotEmpty
              ? 'mac:$mac'
              : 'id:${parsed.id}';
          _found[scanKey] = parsed;
          _log(
            'MATCH ${parsed.displayName} mac=${parsed.macAddress} '
            'uuid=${parsed.serviceUuid} rssi=${parsed.rssi}',
          );
        }
      }
      final list = _found.values.toList()
        ..sort((a, b) {
          final sa = a.isD3200 ? 0 : (a.looksLikeSoundcore ? 1 : 2);
          final sb = b.isD3200 ? 0 : (b.looksLikeSoundcore ? 1 : 2);
          if (sa != sb) return sa - sb;
          return b.rssi.compareTo(a.rssi);
        });
      _scanController.add(list);
    });

    // IMPORTANT: on macOS (and foreground iOS), `withServices: [D3200]` can
    // miss advertisements whose service UUID is only in the scan response, so
    // foreground scans stay open and filter in software. On iOS in the
    // background, CoreBluetooth requires an explicit service UUID filter or it
    // delivers zero advertisements.
    final filterServices = Platform.isIOS && backgroundScan
        ? <Guid>[AnkerUuids.d3200Service]
        : const <Guid>[];
    _log(
      filterServices.isEmpty
          ? 'Open BLE scan (software filter for ${AnkerUuids.d3200Service.str128}, '
                'soundcore devices only)…'
          : 'Background BLE scan (service filter ${AnkerUuids.d3200Service.str128})…',
    );
    await FlutterBluePlus.startScan(
      withServices: filterServices,
      timeout: timeout,
      androidUsesFineLocation: true,
      // continuousDuplicates helps catch intermittent ads on Apple platforms
      continuousUpdates: true,
    );
  }

  Future<void> stopScan() async {
    await _stopScanAndWait();
  }

  /// Whether iOS/macOS already has the persisted recorder connected.
  ///
  /// With CoreBluetooth state restoration enabled, a peripheral can be
  /// restored before Dart creates this service. The recorder then stops
  /// advertising, so a scan cannot rediscover it; the saved remote id must be
  /// adopted directly instead.
  Future<bool> isD3200ConnectedToSystem(String remoteId) async {
    if (!Platform.isIOS && !Platform.isMacOS) return false;

    try {
      await ensureBluetoothReady();
      final normalizedId = remoteId.toLowerCase();
      final appConnected = FlutterBluePlus.connectedDevices.any(
        (device) => device.remoteId.str.toLowerCase() == normalizedId,
      );
      if (appConnected) {
        _log('Restored app connection for $remoteId');
        return true;
      }

      final systemDevices = await FlutterBluePlus.systemDevices([
        AnkerUuids.d3200Service,
      ]);
      final systemConnected = systemDevices.any(
        (device) => device.remoteId.str.toLowerCase() == normalizedId,
      );
      if (systemConnected) {
        _log('Found system-connected D3200 $remoteId');
      }
      return systemConnected;
    } catch (error) {
      _log('System-connected D3200 lookup failed: $error');
      return false;
    }
  }

  /// Stop scan and wait until the central reports not scanning.
  /// Concurrent scan + connect is a common cause of flaky first GATT connect.
  Future<void> _stopScanAndWait() async {
    final wasScanning = FlutterBluePlus.isScanningNow || _scanSub != null;
    try {
      await FlutterBluePlus.stopScan();
    } catch (_) {}
    await _scanSub?.cancel();
    _scanSub = null;

    if (!wasScanning) return;

    // Wait for platform scan to fully stop (macOS/iOS especially).
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (FlutterBluePlus.isScanningNow && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    // Extra settle so CoreBluetooth releases the radio for connect.
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }

  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {
    if (_connecting) {
      _log('Connect already in progress — ignoring concurrent request');
      // Wait for the in-flight connect to finish rather than racing.
      final deadline = DateTime.now().add(const Duration(seconds: 45));
      while (_connecting && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      if (isConnected && _device?.remoteId.str == remoteId) return;
      if (_connecting) {
        throw StateError('连接进行中，请稍候');
      }
      // If previous failed, fall through to a fresh attempt.
    }

    _connecting = true;
    try {
      // Stop scanning first — concurrent scan often breaks GATT on macOS/iOS.
      await _stopScanAndWait();

      // Tear down any previous session without broadcasting false disconnect
      // storms if we were never fully ready.
      await _cleanupSession(emitDisconnect: _fullyReady);
      await Future<void>.delayed(const Duration(milliseconds: 300));

      final device = BluetoothDevice.fromId(remoteId);
      _device = device;

      Object? lastError;
      const maxAttempts = 4;
      for (var attempt = 1; attempt <= maxAttempts; attempt++) {
        try {
          await _connectOnce(
            device,
            attempt: attempt,
            maxAttempts: maxAttempts,
          );
          _fullyReady = true;
          _emitConnection(true);
          return;
        } catch (e) {
          lastError = e;
          _log('Connect attempt $attempt/$maxAttempts failed: $e');
          _writeChar = null;
          _fullyReady = false;
          try {
            await device.disconnect();
          } catch (_) {}
          await _connSub?.cancel();
          _connSub = null;
          await _notifySub?.cancel();
          _notifySub = null;
          if (attempt < maxAttempts) {
            // Longer backoff: radio / peripheral often needs 1–2s after a fail.
            final delayMs = 600 * attempt;
            _log('Retrying in ${delayMs}ms…');
            await Future<void>.delayed(Duration(milliseconds: delayMs));
          }
        }
      }

      _device = null;
      _fullyReady = false;
      _emitConnection(false);
      throw StateError(_friendlyConnectError(lastError));
    } finally {
      _connecting = false;
    }
  }

  Future<void> _connectOnce(
    BluetoothDevice device, {
    required int attempt,
    required int maxAttempts,
  }) async {
    _log(
      'GATT connect to ${device.remoteId.str} '
      '(attempt $attempt/$maxAttempts, no classic pairing)…',
    );

    // Wire connection listener BEFORE connect so we never miss the event.
    await _connSub?.cancel();
    final linkUp = Completer<void>();
    _connSub = device.connectionState.listen((s) {
      final up = s == BluetoothConnectionState.connected;
      _log('connectionState → $s');
      if (up && !linkUp.isCompleted) {
        linkUp.complete();
      }
      // Only broadcast *true* after GATT is fully ready (_fullyReady).
      // Emitting false while connected-but-not-ready was resetting UI phase
      // mid-connect and allowing multi-tap races.
      if (!up) {
        _writeChar = null;
        if (_fullyReady) {
          _fullyReady = false;
          _emitConnection(false);
        }
      }
    });

    // Already linked from a previous partial attempt?
    if (device.isConnected) {
      _log('Device already reports connected — discovering services');
      if (!linkUp.isCompleted) linkUp.complete();
    } else {
      try {
        // Direct BLE connect — equivalent to Feishu "dock" one-tap connect.
        await device.connect(
          license: License.nonprofit,
          autoConnect: false,
          mtu: null,
          timeout: const Duration(seconds: 25),
        );
      } catch (e) {
        // FBP may throw if already connecting/connected — recover if link is up.
        final msg = e.toString().toLowerCase();
        if (device.isConnected ||
            msg.contains('already_connected') ||
            msg.contains('already connected')) {
          _log('connect() reported already connected: $e');
          if (!linkUp.isCompleted) linkUp.complete();
        } else {
          rethrow;
        }
      }
    }

    // Wait until CoreBluetooth reports connected (connect() can return early).
    if (device.isConnected) {
      if (!linkUp.isCompleted) linkUp.complete();
    } else {
      await linkUp.future.timeout(
        const Duration(seconds: 18),
        onTimeout: () {
          throw TimeoutException('Timed out waiting for GATT connected state');
        },
      );
    }

    // Give the link a moment to stabilize before service discovery.
    // Fixes PlatformException(discoverServices, device is disconnected, …).
    await Future<void>.delayed(
      Duration(milliseconds: Platform.isMacOS || Platform.isIOS ? 500 : 350),
    );
    if (!device.isConnected) {
      throw StateError('Device dropped right after connect');
    }

    if (Platform.isAndroid) {
      try {
        await device.requestMtu(247);
      } catch (_) {}
    }

    final services = await _discoverServicesWithRetry(device);

    for (final s in services) {
      _log('  service ${s.uuid}');
    }

    BluetoothCharacteristic? write;
    BluetoothCharacteristic? notify;

    // Prefer characteristics under the D3200 service when present.
    final preferred = <BluetoothService>[
      ...services.where((s) => AnkerUuids.isD3200Service(s.uuid)),
      ...services,
    ];

    for (final svc in preferred) {
      for (final c in svc.characteristics) {
        if (write == null &&
            AnkerUuids.isWrite(c.uuid) &&
            (c.properties.write || c.properties.writeWithoutResponse)) {
          write = c;
        }
        if (notify == null &&
            AnkerUuids.isRead(c.uuid) &&
            (c.properties.notify ||
                c.properties.indicate ||
                c.properties.read)) {
          notify = c;
        }
      }
    }

    if (write == null || notify == null) {
      for (final svc in services) {
        for (final c in svc.characteristics) {
          write ??= (c.properties.write || c.properties.writeWithoutResponse)
              ? c
              : null;
          notify ??= (c.properties.notify || c.properties.indicate) ? c : null;
        }
      }
    }

    if (write == null) {
      throw StateError('Write characteristic not found (expected …7777…)');
    }
    if (notify == null) {
      throw StateError('Notify characteristic not found (expected …8888…)');
    }

    _writeChar = write;
    _rxBuffer.clear();
    lastStraySliceAt = null;
    straySliceCount = 0;

    // Enable notify with a short retry — occasional macOS flake.
    Object? notifyErr;
    for (var i = 0; i < 3; i++) {
      try {
        await notify.setNotifyValue(true);
        notifyErr = null;
        break;
      } catch (e) {
        notifyErr = e;
        _log('setNotifyValue failed ($e), retry ${i + 1}/3');
        await Future<void>.delayed(Duration(milliseconds: 200 * (i + 1)));
        if (!device.isConnected) {
          throw StateError('Device disconnected while enabling notify');
        }
      }
    }
    if (notifyErr != null) throw notifyErr;

    await _notifySub?.cancel();
    _notifySub = notify.onValueReceived.listen(_onBytes);
    device.cancelWhenDisconnected(_notifySub!);

    _log(
      'Connected. write=${write.uuid} notify=${notify.uuid} '
      'services=${services.length}',
    );
  }

  Future<List<BluetoothService>> _discoverServicesWithRetry(
    BluetoothDevice device,
  ) async {
    Object? lastError;
    for (var i = 0; i < 4; i++) {
      if (!device.isConnected) {
        throw StateError('Device disconnected during service discovery');
      }
      try {
        _log('Discovering services (try ${i + 1}/4)…');
        final services = await device.discoverServices();
        if (services.isNotEmpty) return services;
        lastError = StateError('discoverServices returned empty list');
        _log('Empty services list — retrying…');
      } catch (e) {
        lastError = e;
        _log('discoverServices failed ($e)');
      }
      // Increasing settle: 400 → 700 → 1000 ms
      await Future<void>.delayed(Duration(milliseconds: 400 + i * 300));
    }
    throw lastError ?? StateError('Service discovery failed');
  }

  static String _friendlyConnectError(Object? e) {
    final s = e?.toString() ?? 'unknown error';
    if (s.contains('discoverServices') && s.contains('disconnected')) {
      return '建立 GATT 时连接中断。\n'
          '请将录音豆靠近电脑并保持唤醒，然后重试。\n'
          '提示：先关闭占用设备的其他应用（如飞书）再试。';
    }
    if (s.contains('Timeout') || s.contains('timeout')) {
      return '连接超时。请靠近设备后重试。';
    }
    return s
        .replaceFirst(RegExp(r'^PlatformException\([^,]*,\s*'), '')
        .replaceFirst(RegExp(r',.*\)$'), '')
        .replaceFirst(
          RegExp(r'^(Exception|StateError|TimeoutException):\s*'),
          '',
        );
  }

  void _onBytes(List<int> data) {
    if (data.isEmpty) return;
    _rxBuffer.addAll(data);
    final packets = ProtocolFrame.processBuffer(_rxBuffer);
    for (final p in packets) {
      if (!hasActiveTransferConsumer &&
          (p.cmdType == RxCmd.transportType ||
              p.cmdType == RxCmd.transportTypeAlt) &&
          (p.cmdId == RxCmd.fileSliceId || p.cmdId == RxCmd.fileSliceMarkId)) {
        lastStraySliceAt = DateTime.now();
        straySliceCount++;
      }
      _log('RX $p  ${p.raw.toHex()}');
      _packetController.add(p);
    }
  }

  Future<void> writeCommand(List<int> frame) async {
    final c = _writeChar;
    if (c == null || !_fullyReady) throw StateError('未连接');
    _log('TX ${frame.toHex()}');
    final withoutResp = c.properties.writeWithoutResponse;
    final limit = currentWriteLimit;
    if (withoutResp && limit != null && frame.length > limit) {
      for (var start = 0; start < frame.length; start += limit) {
        final end = min(start + limit, frame.length);
        await c.write(frame.sublist(start, end), withoutResponse: true);
      }
      return;
    }
    await c.write(frame, withoutResponse: withoutResp);
  }

  Future<void> _cleanupSession({required bool emitDisconnect}) async {
    await _notifySub?.cancel();
    _notifySub = null;
    await _connSub?.cancel();
    _connSub = null;
    try {
      await _device?.disconnect();
    } catch (_) {}
    _device = null;
    _writeChar = null;
    _rxBuffer.clear();
    lastStraySliceAt = null;
    straySliceCount = 0;
    final wasReady = _fullyReady;
    _fullyReady = false;
    if (emitDisconnect && wasReady) {
      _emitConnection(false);
    }
  }

  /// Tear down a stale/broken BLE connection without triggering normal
  /// disconnect storms (caller immediately handles reconnect).
  Future<void> dropConnection() async {
    await _cleanupSession(emitDisconnect: false);
  }

  Future<void> disconnect() async {
    await _cleanupSession(emitDisconnect: true);
    // Always notify UI we are down (even if never fully ready).
    if (!_fullyReady) {
      _emitConnection(false);
    }
  }

  Future<void> dispose() async {
    await disconnect();
    await stopScan();
    await _packetController.close();
    await _scanController.close();
    await _connectionController.close();
    await _logController.close();
  }
}
