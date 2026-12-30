import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:pointycastle/export.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../audio/recording_highlights.dart';
import '../ble/transfer_spool.dart';
import '../crypto/device_crypto.dart';
import '../protocol/commands.dart';
import '../protocol/frame.dart';
import '../protocol/models.dart';

/// SoftAP credentials + endpoint returned by the device after 1A05.
class WifiEndpoint {
  WifiEndpoint({
    required this.ssid,
    required this.password,
    required this.ip,
    required this.port,
  });

  final String ssid;
  final String password;
  final String ip;
  final int port;

  String get displayEndpoint => '$ip:$port';

  @override
  String toString() => 'WifiEndpoint($ssid → $displayEndpoint)';
}

enum ExportPhase {
  idle,
  openingSoftAp,
  awaitJoin,
  connectingWs,
  transferring,
  closing,
  done,
  error,
}

class ExportProgress {
  ExportProgress({
    this.phase = ExportPhase.idle,
    this.message = '',
    this.ssid,
    this.password,
    this.endpoint,
    this.currentFileId,
    this.currentFileIndex = 0,
    this.totalFiles = 0,
    this.bytesReceived = 0,
    this.bytesExpected = 0,
    this.savedPaths = const [],
    this.error,
  });

  final ExportPhase phase;
  final String message;
  final String? ssid;
  final String? password;
  final WifiEndpoint? endpoint;
  final int? currentFileId;
  final int currentFileIndex;
  final int totalFiles;
  final int bytesReceived;
  final int bytesExpected;
  final List<String> savedPaths;
  final String? error;

  double get fileFraction {
    if (bytesExpected <= 0) return 0;
    return (bytesReceived / bytesExpected).clamp(0.0, 1.0);
  }

  double get batchFraction {
    if (totalFiles <= 0) return 0;
    final done = currentFileIndex.clamp(0, totalFiles);
    final partial = fileFraction / totalFiles;
    return ((done / totalFiles) + partial).clamp(0.0, 1.0);
  }

  ExportProgress copyWith({
    ExportPhase? phase,
    String? message,
    String? ssid,
    String? password,
    WifiEndpoint? endpoint,
    int? currentFileId,
    int? currentFileIndex,
    int? totalFiles,
    int? bytesReceived,
    int? bytesExpected,
    List<String>? savedPaths,
    String? error,
    bool clearError = false,
  }) {
    return ExportProgress(
      phase: phase ?? this.phase,
      message: message ?? this.message,
      ssid: ssid ?? this.ssid,
      password: password ?? this.password,
      endpoint: endpoint ?? this.endpoint,
      currentFileId: currentFileId ?? this.currentFileId,
      currentFileIndex: currentFileIndex ?? this.currentFileIndex,
      totalFiles: totalFiles ?? this.totalFiles,
      bytesReceived: bytesReceived ?? this.bytesReceived,
      bytesExpected: bytesExpected ?? this.bytesExpected,
      savedPaths: savedPaths ?? this.savedPaths,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

/// Wi‑Fi SoftAP + WebSocket fast transfer (PROTOCOL.md §6.4–6.5).
///
/// Flow:
/// 1. BLE `1A05` with phone-chosen SSID/password (`WiFi-{ts}` / `{ts}`)
/// 2. Device replies `1A05` with IP:port over BLE
/// 3. User joins SoftAP (manual on macOS/iOS; Android may auto-join later)
/// 4. WebSocket `ws|wss://ip:port` + UDP keepalive `:32003`
/// 5. For each file: hex text `1A07` request → `1A07` head → `1A08` slices → `1A0A`
/// 6. Text `FINISH` + BLE `1A02` close
class WifiExportService {
  WifiExportService({
    required this.blePackets,
    required this.bleWrite,
    DeviceCrypto? crypto,
  }) : crypto = crypto ?? DeviceCrypto();

  final Stream<DecodedPacket> blePackets;
  final Future<void> Function(List<int> frame) bleWrite;
  final DeviceCrypto crypto;

  /// Soundcore SDK default `wifiConnectionDelayMS` for D3200 SoftAP startup.
  static const softApStartupDelay = Duration(seconds: 10);
  static const webSocketReadyTimeout = Duration(seconds: 6);
  static const webSocketRetryDelay = Duration(milliseconds: 500);
  static const defaultBareAckFallbackTimeout = Duration(seconds: 20);
  static const defaultSoftApIp = '192.168.43.1';
  static const defaultSoftApPort = 443;

  /// Find the local IPv4 address sharing the device SoftAP `/24` subnet so
  /// WebSocket and UDP keepalive sockets can bind directly to the Wi-Fi
  /// interface (preventing iOS from routing no-internet SoftAP traffic over
  /// cellular).
  static Future<InternetAddress?> localSoftApAddress(String deviceIp) async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      final ip = findSoftApLocalIp(
        deviceIp,
        interfaces.expand(
          (interface) => interface.addresses.map((a) => a.address),
        ),
      );
      return ip == null ? null : InternetAddress.tryParse(ip);
    } catch (_) {
      return null;
    }
  }

  /// Detect the device subnet without opening its single embedded WSS listener.
  /// The Soundcore SDK checks the joined Wi-Fi network before connecting; a raw
  /// TCP probe can occupy port 443 while the device waits for a TLS handshake.
  static Future<bool> isOnSoftApNetwork(WifiEndpoint ep) async =>
      await localSoftApAddress(ep.ip) != null;

  @visibleForTesting
  static String? findSoftApLocalIp(String deviceIp, Iterable<String> localIps) {
    final device = InternetAddress.tryParse(deviceIp);
    if (device == null || device.type != InternetAddressType.IPv4) return null;
    final target = device.rawAddress;
    for (final address in localIps) {
      final local = InternetAddress.tryParse(address);
      if (local == null || local.type != InternetAddressType.IPv4) continue;
      final bytes = local.rawAddress;
      if (bytes[0] == target[0] &&
          bytes[1] == target[1] &&
          bytes[2] == target[2] &&
          bytes[3] != target[3]) {
        return address;
      }
    }
    return null;
  }

  @visibleForTesting
  static bool sharesIpv4Subnet(String deviceIp, Iterable<String> localIps) =>
      findSoftApLocalIp(deviceIp, localIps) != null;

  /// Match the exact RFC 6455 handshake emitted by the SDK's OkHttp client
  /// (`okhttp/3.12.13.18` — see decompiled `vv7.d.a()` /
  /// `WiFiWebSocketManager`), byte-for-byte. Two things about `dart:io`'s
  /// [HttpClient] diverge from that on the wire:
  ///  - `HttpHeaders.xxxHeader` constants (and any name set without
  ///    `preserveHeaderCase`) are serialized lowercase (`upgrade:`,
  ///    `sec-websocket-key:`, …). A minimal embedded HTTP/WS parser on the
  ///    recorder doing case-sensitive matching (e.g. `strstr("Upgrade:")`)
  ///    would never recognize the request as an upgrade and reply 400 —
  ///    every header below must be set with its real HTTP casing.
  ///  - Dart's client adds `Cache-Control` and omits `Accept-Encoding`/
  ///    `User-Agent`; OkHttp's `BridgeInterceptor` does the opposite.
  @visibleForTesting
  static Future<WebSocket> connectSdkWebSocket(
    String url,
    HttpClient client,
  ) async {
    final wsUri = Uri.parse(url);
    final httpUri = wsUri.replace(
      scheme: wsUri.scheme == 'wss' ? 'https' : 'http',
    );
    final nonce = Uint8List(16);
    final random = Random.secure();
    for (var i = 0; i < nonce.length; i++) {
      nonce[i] = random.nextInt(256);
    }
    final key = base64Encode(nonce);

    client.autoUncompress = false;
    final request = await client.openUrl('GET', httpUri);
    request.followRedirects = false;
    request.headers
      ..removeAll(HttpHeaders.cacheControlHeader)
      ..set(
        'Host',
        httpUri.hasPort ? '${httpUri.host}:${httpUri.port}' : httpUri.host,
        preserveHeaderCase: true,
      )
      ..set('Upgrade', 'websocket', preserveHeaderCase: true)
      ..set('Connection', 'Upgrade', preserveHeaderCase: true)
      ..set('Sec-WebSocket-Key', key, preserveHeaderCase: true)
      ..set('Sec-WebSocket-Version', '13', preserveHeaderCase: true)
      ..set('Accept-Encoding', 'gzip', preserveHeaderCase: true)
      ..set('User-Agent', 'okhttp/3.12.13.18', preserveHeaderCase: true);

    final response = await request.close();
    if (response.statusCode != HttpStatus.switchingProtocols ||
        response.headers.value(HttpHeaders.upgradeHeader)?.toLowerCase() !=
            'websocket' ||
        !(response.headers[HttpHeaders.connectionHeader] ?? const []).any(
          (value) => value.toLowerCase() == 'upgrade',
        )) {
      final status = response.statusCode;
      await response.drain<void>();
      throw WebSocketException(
        'SDK-compatible WebSocket upgrade failed (HTTP $status)',
        status,
      );
    }

    const guid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
    final digest = SHA1Digest().process(
      Uint8List.fromList(utf8.encode('$key$guid')),
    );
    final expectedAccept = base64Encode(digest);
    if (response.headers.value('Sec-WebSocket-Accept') != expectedAccept) {
      await response.drain<void>();
      throw const WebSocketException('Invalid Sec-WebSocket-Accept response');
    }

    final socket = await response.detachSocket();
    return WebSocket.fromUpgradedSocket(
      socket,
      serverSide: false,
      compression: CompressionOptions.compressionOff,
    );
  }

  final _progressController = StreamController<ExportProgress>.broadcast();
  Stream<ExportProgress> get progress => _progressController.stream;

  ExportProgress _progress = ExportProgress();
  ExportProgress get current => _progress;

  Completer<WifiEndpoint>? _wifiConfigCompleter;
  StreamSubscription<DecodedPacket>? _bleSub;
  WebSocketChannel? _ws;
  HttpClient? _wsClient;
  StreamSubscription? _wsSub;
  bool _wsClosed = false;
  RawDatagramSocket? _udp;
  Timer? _udpTimer;
  final _rxBuffer = <int>[];
  Completer<void>? _fileDone;
  Completer<FileHeadInfo>? _fileHead;
  TransferSpool? _spool;
  int _sliceBytes = 0;
  int _expectedSize = 0;
  int? _headSize;
  int? _headErrorCode;
  bool _headReceived = false;
  bool _decryptFailed = false;
  bool _cancelled = false;
  Completer<void> _cancelSignal = Completer<void>();
  String? _activeFileId;
  int? _requestedFileId;
  int? _mismatchedHeadId;
  bool _decryptEnabled = false;
  int _decryptedChunks = 0;

  void _emit(ExportProgress p) {
    _progress = p;
    if (!_progressController.isClosed) _progressController.add(p);
  }

  void _log(String m) => debugPrint('[WiFiExport] $m');

  /// Generate Feishu-style credentials: SSID `WiFi-{ms}`, password `{ms}`.
  static ({String ssid, String password}) generateCredentials() {
    final ms = DateTime.now().millisecondsSinceEpoch;
    return (ssid: 'WiFi-$ms', password: '$ms');
  }

  /// Parse device 1A05 success payload (full frame offsets 9..14).
  static WifiEndpoint? parseWifiConfigPacket(
    DecodedPacket p, {
    required String ssid,
    required String password,
  }) {
    if (p.cmdType != RxCmd.transportType || p.cmdId != RxCmd.wifiConfigId) {
      return null;
    }
    if (!p.isSuccess) return null;
    // Prefer absolute offsets on full frame (WifiMessageDispatch).
    final data = p.raw;
    if (data.length < 15) return null;
    final ip =
        '${data[12] & 0xFF}.${data[11] & 0xFF}.${data[10] & 0xFF}.${data[9] & 0xFF}';
    final port = (data[13] & 0xFF) | ((data[14] & 0xFF) << 8);
    if (port <= 0 || port > 65535) return null;
    return WifiEndpoint(ssid: ssid, password: password, ip: ip, port: port);
  }

  /// Step 1–2: open SoftAP over BLE and wait for IP:port.
  ///
  /// The recorder sometimes replies to `1A/05` with a bare 10-byte success ACK
  /// first (or only sends that bare ACK if the SoftAP is already up from an
  /// earlier unfinished attempt). Wait up to [bareAckFallbackTimeout] for a
  /// packet carrying the address; if none arrives after a bare ACK, fall back
  /// to the recorder's standard `192.168.43.1:443` endpoint.
  Future<WifiEndpoint> openSoftAp({
    String? ssid,
    String? password,
    Duration timeout = const Duration(seconds: 45),
    Duration bareAckFallbackTimeout = defaultBareAckFallbackTimeout,
    Duration startupDelay = softApStartupDelay,
    Future<void> Function()? onConfigured,
  }) async {
    _cancelled = false;
    _cancelSignal = Completer<void>();
    final creds = generateCredentials();
    final s = ssid ?? creds.ssid;
    final pw = password ?? creds.password;

    _emit(
      ExportProgress(
        phase: ExportPhase.openingSoftAp,
        message: '正在开启设备 SoftAP…',
        ssid: s,
        password: pw,
      ),
    );

    await _bleSub?.cancel();
    _wifiConfigCompleter = Completer<WifiEndpoint>();
    Timer? bareAckFallbackTimer;
    _bleSub = blePackets.listen((pkt) {
      if (pkt.cmdType != RxCmd.transportType ||
          pkt.cmdId != RxCmd.wifiConfigId) {
        return;
      }
      final ep = parseWifiConfigPacket(pkt, ssid: s, password: pw);
      if (ep != null && !(_wifiConfigCompleter?.isCompleted ?? true)) {
        bareAckFallbackTimer?.cancel();
        _log('SoftAP ready: $ep');
        _wifiConfigCompleter!.complete(ep);
      } else if (pkt.isSuccess) {
        // Bare 1A/05 success ACK without IP/port: keep waiting for the address
        // frame, then fall back to 192.168.43.1:443 if the hotspot is already up.
        _log(
          '1A/05 bare ACK without address (${pkt.raw.length}B); '
          'waiting up to ${bareAckFallbackTimeout.inSeconds}s for endpoint',
        );
        bareAckFallbackTimer ??= Timer(bareAckFallbackTimeout, () {
          if (!(_wifiConfigCompleter?.isCompleted ?? true)) {
            final fallback = WifiEndpoint(
              ssid: s,
              password: pw,
              ip: defaultSoftApIp,
              port: defaultSoftApPort,
            );
            _log('1A/05 address did not follow bare ACK — using $fallback');
            _wifiConfigCompleter!.complete(fallback);
          }
        });
      } else {
        bareAckFallbackTimer?.cancel();
        if (!(_wifiConfigCompleter?.isCompleted ?? true)) {
          _wifiConfigCompleter!.completeError(
            StateError('设备拒绝 Wi‑Fi 配置（flag=${pkt.successFlag}）'),
          );
        }
      }
    });

    final frame = DeviceCommands.sendWifiConfig(ssid: s, password: pw);
    await bleWrite(frame);
    _log('Sent 1A05 SSID=$s');

    try {
      final ep = await _wifiConfigCompleter!.future.timeout(timeout);
      bareAckFallbackTimer?.cancel();
      _emit(
        _progress.copyWith(
          phase: ExportPhase.awaitJoin,
          message: '设备热点启动中…',
          endpoint: ep,
          ssid: s,
          password: pw,
        ),
      );
      await _bleSub?.cancel();
      _bleSub = null;
      await onConfigured?.call();
      await Future.any<void>([
        Future<void>.delayed(startupDelay),
        _cancelSignal.future,
      ]);
      if (_cancelled) throw StateError('已取消 Wi-Fi 导出');
      _emit(_progress.copyWith(message: '设备热点已就绪，请加入「$s」'));
      return ep;
    } on TimeoutException {
      bareAckFallbackTimer?.cancel();
      _emit(
        _progress.copyWith(
          phase: ExportPhase.error,
          error: '等待 SoftAP IP（1A05）超时。请保持 BLE 连接。',
          message: 'SoftAP 超时',
        ),
      );
      rethrow;
    } finally {
      bareAckFallbackTimer?.cancel();
    }
  }

  /// Step 4–6: after user joined SoftAP, pull [files] over WebSocket.
  Future<List<String>> transferFiles({
    required WifiEndpoint endpoint,
    required List<OfflineFileEntry> files,
    bool useSsl = true,
  }) async {
    if (files.isEmpty) return const [];
    if (_cancelled) throw StateError('已取消 Wi-Fi 导出');
    final saved = <String>[];

    _emit(
      _progress.copyWith(
        phase: ExportPhase.connectingWs,
        message: '正在连接 WebSocket ${endpoint.displayEndpoint}…',
        endpoint: endpoint,
        totalFiles: files.length,
        currentFileIndex: 0,
        clearError: true,
      ),
    );

    try {
      final localAddr = await localSoftApAddress(endpoint.ip);
      await _connectWs(endpoint, useSsl: useSsl, localAddress: localAddr);
      _startUdpKeepalive(endpoint.ip, localAddress: localAddr);

      final outDir = await _exportDir();
      _log('Export dir: ${outDir.path}');

      final failedIds = <int>[];
      Object? lastFileError;

      for (var i = 0; i < files.length; i++) {
        if (_cancelled || _wsClosed) break;
        final f = files[i];
        _emit(
          _progress.copyWith(
            phase: ExportPhase.transferring,
            message: '正在传输 ${f.title}…',
            currentFileId: f.fileId,
            currentFileIndex: i,
            totalFiles: files.length,
            bytesReceived: 0,
            bytesExpected: f.payloadBytes,
          ),
        );
        try {
          final path = await _transferOne(f, outDir);
          if (path != null) {
            saved.add(path);
            _emit(
              _progress.copyWith(
                savedPaths: List.unmodifiable(saved),
                message: '已保存 ${p.basename(path)}',
                currentFileIndex: i + 1,
                bytesReceived: f.payloadBytes,
              ),
            );
          }
        } catch (fileError) {
          if (_cancelled) break;
          failedIds.add(f.fileId);
          lastFileError = fileError;
          _log('Wi-Fi file ${f.fileId} failed: $fileError');
          if (_wsClosed) break;
          // Continue transferring remaining files in the batch when the
          // WebSocket link is still healthy.
        }
      }

      if (_cancelled) return saved;
      if (saved.isEmpty && lastFileError != null) {
        throw lastFileError;
      }

      // Close transfer session
      try {
        _ws?.sink.add('FINISH');
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 200));
      try {
        _ws?.sink.add(_buildTransferCompleteHex());
      } catch (_) {}

      final partialError = failedIds.isEmpty
          ? null
          : '有 ${failedIds.length} 个文件未完成（已保留断点），请稍后重试';
      _emit(
        _progress.copyWith(
          phase: ExportPhase.done,
          message: saved.isEmpty
              ? '未保存任何文件'
              : failedIds.isEmpty
              ? '已导出 ${saved.length} 个文件'
              : '已导出 ${saved.length} 个文件（${failedIds.length} 个未完成）',
          currentFileIndex: files.length,
          savedPaths: List.unmodifiable(saved),
          error: partialError,
        ),
      );
      return saved;
    } catch (e) {
      if (_cancelled) {
        _emit(
          _progress.copyWith(
            phase: ExportPhase.idle,
            message: '已取消导出',
            clearError: true,
          ),
        );
        return saved;
      }
      _emit(
        _progress.copyWith(
          phase: ExportPhase.error,
          message: '导出失败',
          error: '$e',
          savedPaths: List.unmodifiable(saved),
        ),
      );
      rethrow;
    } finally {
      await _teardownLink(closeDeviceWifi: true);
    }
  }

  Future<void> cancel() async {
    _cancelled = true;
    if (!_cancelSignal.isCompleted) _cancelSignal.complete();
    if (!(_wifiConfigCompleter?.isCompleted ?? true)) {
      _wifiConfigCompleter!.completeError(StateError('cancelled'));
    }
    if (!(_fileDone?.isCompleted ?? true)) {
      _fileDone!.complete();
    }
    _emit(_progress.copyWith(phase: ExportPhase.idle, message: '已取消导出'));
    // UI cancellation must not wait for a pending TLS handshake, WebSocket
    // close frame, or BLE write after the Wi-Fi handoff dropped GATT.
    unawaited(
      _teardownLink(closeDeviceWifi: true).catchError((Object e) {
        _log('cancel cleanup: $e');
      }),
    );
  }

  Future<void> closeSoftApOnly() async {
    try {
      await bleWrite(DeviceCommands.closeWifiMode());
    } catch (e) {
      _log('closeWifiMode failed: $e');
    }
  }

  Future<Directory> _exportDir() async {
    Directory base;
    try {
      base = await getApplicationDocumentsDirectory();
    } catch (_) {
      base = Directory.systemTemp;
    }
    final dir = Directory(p.join(base.path, 'AnkerRecorder', 'exports'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// Configure [client] to bypass proxies and, when [localAddress] is known,
  /// pin TCP/TLS connections to the local SoftAP Wi-Fi interface so iOS/mobile
  /// stacks never route no-internet SoftAP traffic over cellular.
  @visibleForTesting
  static void configureSoftApHttpClient(
    HttpClient client, {
    InternetAddress? localAddress,
  }) {
    client.findProxy = (_) => 'DIRECT';
    client.badCertificateCallback = (cert, host, port) => true;
    client.connectionTimeout = const Duration(seconds: 12);
    if (localAddress != null) {
      client.connectionFactory =
          (Uri uri, String? proxyHost, int? proxyPort) async {
            final port = uri.hasPort
                ? uri.port
                : (uri.isScheme('https') ? 443 : 80);
            final rawTask = await Socket.startConnect(
              uri.host,
              port,
              sourceAddress: localAddress,
            );
            if (!uri.isScheme('https')) return rawTask;
            final secureFuture = rawTask.socket.then(
              (tcp) => SecureSocket.secure(
                tcp,
                host: uri.host,
                onBadCertificate: (_) => true,
              ),
            );
            return ConnectionTask.fromSocket<Socket>(
              secureFuture,
              rawTask.cancel,
            );
          };
    }
  }

  Future<void> _connectWs(
    WifiEndpoint ep, {
    required bool useSsl,
    InternetAddress? localAddress,
  }) async {
    // Match the Soundcore SDK: retry the configured protocol three times, two
    // seconds apart. Port 443 is WSS; falling back to plain WS only adds long
    // waits and predictable connection resets.
    final schemes = [useSsl ? 'wss' : 'ws'];
    Object? lastErr;
    for (final scheme in schemes) {
      for (var attempt = 1; attempt <= 3; attempt++) {
        if (_cancelled) throw StateError('cancelled');
        final url = '$scheme://${ep.ip}:${ep.port}';
        _log(
          'WS connect $url attempt $attempt/3'
          '${localAddress != null ? " via ${localAddress.address}" : ""}',
        );
        _emit(
          _progress.copyWith(
            phase: ExportPhase.connectingWs,
            message: '正在连接 WebSocket ${ep.displayEndpoint}…（$attempt/3）',
          ),
        );
        WebSocketChannel? candidate;
        HttpClient? client;
        try {
          client = HttpClient();
          configureSoftApHttpClient(client, localAddress: localAddress);
          _wsClient = client;
          final socket = connectSdkWebSocket(url, client);
          candidate = IOWebSocketChannel(socket);
          _ws = candidate;
          await Future.any<void>([
            candidate.ready.timeout(webSocketReadyTimeout),
            _cancelSignal.future,
          ]);
          if (_cancelled) throw StateError('cancelled');
          _rxBuffer.clear();
          _wsClosed = false;
          _wsSub = candidate.stream.listen(
            _onWsData,
            onError: (e) {
              _log('WS error: $e');
              _wsClosed = true;
            },
            onDone: () {
              _log('WS closed');
              _wsClosed = true;
            },
            cancelOnError: false,
          );
          _log('WS connected via $url');
          return;
        } catch (e) {
          lastErr = e;
          _log('WS $url attempt $attempt failed: $e');
          try {
            await candidate?.sink.close().timeout(const Duration(seconds: 1));
          } catch (_) {}
          client?.close(force: true);
          if (identical(_wsClient, client)) _wsClient = null;
          if (identical(_ws, candidate)) _ws = null;
          if (_cancelled) throw StateError('cancelled');
          if (attempt < 3) {
            await Future.any<void>([
              Future<void>.delayed(webSocketRetryDelay),
              _cancelSignal.future,
            ]);
            if (_cancelled) throw StateError('cancelled');
          }
        }
      }
    }
    throw StateError('WebSocket connect failed: $lastErr');
  }

  void _startUdpKeepalive(String ip, {InternetAddress? localAddress}) {
    () async {
      try {
        _udp = await RawDatagramSocket.bind(
          localAddress ?? InternetAddress.anyIPv4,
          0,
        );
        final addr = InternetAddress(ip);
        final payload = utf8.encode('soundcore-keep-alive-unicast');
        void ping() {
          try {
            _udp?.send(payload, addr, 32003);
          } catch (e) {
            _log('UDP ping fail: $e');
          }
        }

        ping();
        _udpTimer = Timer.periodic(const Duration(seconds: 2), (_) => ping());
      } catch (e) {
        _log('UDP keepalive unavailable: $e');
      }
    }();
  }

  void _onWsData(dynamic data) {
    if (data is String) {
      final t = data.trim();
      if (t.toUpperCase() == 'ACK' ||
          t.toUpperCase() == 'OK' ||
          t.toUpperCase() == 'PONG') {
        return;
      }
      // Some stacks may echo hex text; ignore short control strings.
      if (t.length < 20 && !t.startsWith('09')) {
        _log('WS text: $t');
        return;
      }
      // Hex-encoded binary frame as text
      try {
        final bytes = _hexToBytes(t);
        if (bytes != null) _ingestBytes(bytes);
      } catch (e) {
        _log('WS text parse: $e');
      }
      return;
    }
    if (data is List<int>) {
      _ingestBytes(data);
    } else if (data is Uint8List) {
      _ingestBytes(data);
    }
  }

  void _ingestBytes(List<int> chunk) {
    _rxBuffer.addAll(chunk);
    final packets = ProtocolFrame.processBuffer(_rxBuffer);
    for (final pkt in packets) {
      _handleTransportPacket(pkt);
    }
  }

  void _handleTransportPacket(DecodedPacket pkt) {
    if (pkt.cmdType != RxCmd.transportType &&
        pkt.cmdType != RxCmd.transportTypeAlt) {
      return;
    }

    if (_mismatchedHeadId != null ||
        _decryptFailed ||
        (_headErrorCode != null && _headErrorCode != 0)) {
      return;
    }

    if (pkt.cmdId == RxCmd.fileHeadId) {
      final head = FileHeadInfo.parse(pkt);
      _log('File head: $head');
      final requested = _requestedFileId;
      if (requested != null &&
          head.errorCode != -1 &&
          head.fileId != requested) {
        // Another file's head (seen while a recording is active): do not take
        // its key or slices for the requested file.
        _mismatchedHeadId = head.fileId;
        _log('File head id ${head.fileId} does not match $requested');
        if (!(_fileHead?.isCompleted ?? true)) {
          _fileHead!.complete(head);
        }
        return;
      }
      if (head.errorCode > 0 && head.errorCode != 0xFF) {
        // Non-zero device error (e.g. err=1 not found, err=4 busy): do not
        // install a decryptor or accept stray slices for this attempt.
        _headErrorCode = head.errorCode;
        _log('File head error=${head.errorCode} for $requested');
        if (!(_fileHead?.isCompleted ?? true)) {
          _fileHead!.complete(head);
        }
        return;
      }
      _setupDecryptor(head, pkt.raw);
      if (!(_fileHead?.isCompleted ?? true)) {
        _fileHead!.complete(head);
      }
      if (!_decryptFailed && head.fileSize > 0) {
        _headSize = head.fileSize;
        _expectedSize = OfflineFileEntry.payloadBytesForHeadSize(head.fileSize);
        _emit(_progress.copyWith(bytesExpected: _expectedSize));
      }
      return;
    }

    if (pkt.cmdId == RxCmd.fileSliceId || pkt.cmdId == RxCmd.fileSliceMarkId) {
      // Never store slices before a valid matching head has unlocked the file
      // decryption key (prevents leftover or undecryptable ciphertext from
      // corrupting the spool).
      if (!_headReceived || !_decryptEnabled) return;
      _writeSlices(pkt.raw);
      return;
    }

    if (pkt.cmdId == RxCmd.fileDoneId) {
      if (!_headReceived) return;
      if (pkt.payload.length >= 9 && _requestedFileId != null) {
        final doneId = readU32Le(pkt.payload, 5);
        if (doneId != 0 && doneId != _requestedFileId) return;
      }
      _log('File done signal');
      if (!(_fileDone?.isCompleted ?? true)) {
        _fileDone!.complete();
      }
    }
  }

  void _setupDecryptor(FileHeadInfo head, Uint8List raw) {
    final secret = AudioFileSecretKey.parseFrame(raw);
    if (secret == null) {
      _log('File head too short for keys (${raw.length}B) — rejecting');
      _decryptEnabled = false;
      _decryptFailed = true;
      return;
    }
    final id = '${secret.fileId}';
    _activeFileId = id;
    crypto.clearFile(id);
    final ok = crypto.initFileDecrypt(
      fileId: id,
      encryptedFileKey: secret.encryptedFileKey,
      sessionNonce: secret.sessionNonce,
      nonce: secret.nonce,
    );
    _decryptEnabled = ok;
    if (!ok) {
      _decryptFailed = true;
      _log('Decrypt init failed (session=${crypto.hasSession}) — rejecting');
    } else {
      _headReceived = true;
      _log('Decrypt ready for file $id');
    }
  }

  void _writeSlices(Uint8List frame) {
    final spool = _spool;
    final fileId = _activeFileId;
    if (spool == null || !_headReceived || !_decryptEnabled || fileId == null) {
      return;
    }
    for (final slice in parseAudioSlices(frame)) {
      final plain = crypto.decryptChunk(
        fileId: fileId,
        sequence: slice.seq,
        data: slice.data,
      );
      if (plain == null) continue;
      _decryptedChunks++;
      spool.put(slice.seq, plain, flags: slice.flags);
      _sliceBytes = spool.count * OfflineFileEntry.payloadBytesPerFrame;
      _emit(
        _progress.copyWith(
          bytesReceived: _sliceBytes,
          bytesExpected: _expectedSize > 0
              ? _expectedSize
              : _progress.bytesExpected,
        ),
      );
    }
  }

  Future<String?> _transferOne(OfflineFileEntry file, Directory outDir) async {
    final baseName = '${file.fileId}';
    final path = p.join(outDir.path, '$baseName.opus');
    final spool = await TransferSpool.open(path, keepExisting: true);
    _spool = spool;
    _sliceBytes = spool.count * OfflineFileEntry.payloadBytesPerFrame;
    _expectedSize = file.payloadBytes;
    _headSize = null;
    _headErrorCode = null;
    _headReceived = false;
    _decryptFailed = false;
    _requestedFileId = file.fileId;
    _mismatchedHeadId = null;
    _fileHead = Completer<FileHeadInfo>();
    _fileDone = Completer<void>();
    _activeFileId = '${file.fileId}';
    _decryptEnabled = false;
    _decryptedChunks = 0;

    try {
      // Match Feishu WiFiWebSocketManager.buildFileHeaderRequestCommand:
      // fixed 18-byte frame hex (no trailing checksum byte; last payload = 0x1B).
      final reqHex = _buildFileHeaderRequestHex(
        fileId: file.fileId,
        transferredSize: 0,
      );
      _ws?.sink.add(reqHex);
      _log('Requested file ${file.fileId}');

      // Wait for header before accepting slices.
      try {
        final head = await _fileHead!.future.timeout(
          const Duration(seconds: 20),
        );
        _throwIfMismatchedHead(file.fileId);
        if (head.errorCode > 0 && head.errorCode != 0xFF) {
          if (head.errorCode == 1) {
            throw StateError('设备上找不到文件 ${file.fileId}');
          }
          throw StateError(
            '设备拒绝通过 Wi‑Fi 传输文件 ${file.fileId}（err=${head.errorCode}）',
          );
        }
        if (_decryptFailed) {
          throw StateError('无法解密文件 ${file.fileId} 的密钥，请重新连接设备后重试');
        }
        if (head.fileSize > 0) {
          _headSize = head.fileSize;
          _expectedSize = OfflineFileEntry.payloadBytesForHeadSize(
            head.fileSize,
          );
        }
      } on TimeoutException {
        throw StateError('等待文件 ${file.fileId} 的加密头（1A/07）超时');
      }

      // Wait for completion: either 1A0A or enough bytes
      final deadline = DateTime.now().add(
        Duration(seconds: 30 + (_expectedSize ~/ 8000).clamp(10, 600)),
      );
      while (!_cancelled && DateTime.now().isBefore(deadline)) {
        if (_mismatchedHeadId != null) break;
        if (_decryptFailed) break;
        if (_headErrorCode != null && _headErrorCode != 0) break;
        if (_fileDone?.isCompleted == true) break;
        if (_expectedSize > 0 && _sliceBytes >= _expectedSize) break;
        if (_wsClosed) break;
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
      _throwIfMismatchedHead(file.fileId);
      if (_headErrorCode != null && _headErrorCode != 0) {
        throw StateError(
          '设备拒绝通过 Wi‑Fi 传输文件 ${file.fileId}（err=$_headErrorCode）',
        );
      }
      if (_decryptFailed) {
        throw StateError('无法解密文件 ${file.fileId} 的密钥，请重新连接设备后重试');
      }

      if (_cancelled) {
        await spool.close();
        _spool = null;
        return null;
      }

      if (spool.count == 0) {
        await spool.close();
        _spool = null;
        throw StateError(
          '未收到文件 ${file.fileId} 的数据。'
          '请确认已加入 SoftAP ${_progress.ssid ?? ""}。',
        );
      }

      final verdict = spool.evaluate(
        listFrames: file.frameCount,
        headSize: _headSize,
        gotDone: _fileDone?.isCompleted == true,
        decrypted: _decryptEnabled && _decryptedChunks > 0,
      );
      if (verdict.kind == TransferVerdictKind.rejected) {
        await spool.remove();
        _spool = null;
        throw StateError(verdict.reason);
      }
      if (!verdict.isUsable) {
        // Keep the .part spool on disk so a later BLE/Wi-Fi retry can resume
        // instead of saving a silently truncated recording as complete.
        await spool.close();
        _spool = null;
        throw StateError(verdict.reason);
      }

      final finalized = await spool.finalizeToOpus(
        path,
        firstSeq: verdict.firstSeq,
        expectedFrames: verdict.expectedFrames,
      );
      _spool = null;

      await saveRecordingHighlights(
        path,
        file.fileId,
        finalized.highlightOffsetsMs,
      );

      _log(
        'Saved decrypted $_decryptedChunks chunks '
        '(filled=${finalized.filled}, marks=${finalized.highlightOffsetsMs.length}) → $path',
      );
      if (_activeFileId != null) crypto.clearFile(_activeFileId!);
      return path;
    } catch (e) {
      if (_decryptFailed && spool.count == 0) {
        await _spool?.remove();
      } else {
        await _spool?.close();
      }
      _spool = null;
      if (_activeFileId != null) crypto.clearFile(_activeFileId!);
      rethrow;
    } finally {
      _requestedFileId = null;
    }
  }

  void _throwIfMismatchedHead(int requestedId) {
    final headId = _mismatchedHeadId;
    if (headId == null) return;
    throw StateError(
      '设备返回了其他文件 ($headId) 的数据，而不是 $requestedId。'
      '请在录音结束后重试。',
    );
  }

  /// Feishu hex text for file header request (18 bytes, no separate checksum).
  static String _buildFileHeaderRequestHex({
    required int fileId,
    required int transferredSize,
  }) {
    final bytes = <int>[
      0x08,
      0xEE,
      0x00,
      0x00,
      0x00,
      0x1A,
      0x07,
      0x12,
      0x00,
      ...u32Le(transferredSize),
      ...u32Le(fileId),
      0x1B,
    ];
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// Feishu transfer-complete (1A0A) as hex text.
  static String _buildTransferCompleteHex() {
    final body = <int>[
      0x08,
      0xEE,
      0x00,
      0x00,
      0x00,
      0x1A,
      0x0A,
      0x0B,
      0x00,
      0x01,
    ];
    var sum = 0;
    for (final b in body) {
      sum = (sum + b) & 0xFF;
    }
    body.add(sum);
    return body.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static Uint8List? _hexToBytes(String hex) {
    final cleaned = hex.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
    if (cleaned.length < 20 || cleaned.length.isOdd) return null;
    final out = Uint8List(cleaned.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(cleaned.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  Future<void> _teardownLink({required bool closeDeviceWifi}) async {
    _udpTimer?.cancel();
    _udpTimer = null;
    try {
      _udp?.close();
    } catch (_) {}
    _udp = null;

    final wsSub = _wsSub;
    _wsSub = null;
    final ws = _ws;
    _ws = null;
    final wsClient = _wsClient;
    _wsClient = null;
    // Force-closing the client interrupts a pending DNS/TCP/TLS handshake.
    wsClient?.close(force: true);
    try {
      await wsSub?.cancel().timeout(const Duration(seconds: 1));
    } catch (_) {}
    try {
      await ws?.sink.close().timeout(const Duration(seconds: 1));
    } catch (_) {}

    if (closeDeviceWifi) {
      try {
        await bleWrite(
          DeviceCommands.closeWifiMode(),
        ).timeout(const Duration(seconds: 1));
      } catch (e) {
        _log('closeWifiMode: $e');
      }
    }

    await _bleSub?.cancel();
    _bleSub = null;
  }

  Future<void> dispose() async {
    await cancel();
    await _progressController.close();
  }
}

class FileHeadInfo {
  FileHeadInfo({
    required this.fileId,
    required this.fileSize,
    this.errorCode = 0,
    this.hasKeys = false,
  });

  final int fileId;
  final int fileSize;
  final int errorCode;
  final bool hasKeys;

  /// From full frame: timestamp @9, size @13, error @95 when long enough.
  factory FileHeadInfo.parse(DecodedPacket p) {
    final raw = p.raw;
    if (raw.length < 17) {
      return FileHeadInfo(fileId: 0, fileSize: 0, errorCode: -1);
    }
    final fileId = readU32Le(raw, 9);
    final fileSize = readU32Le(raw, 13);
    var err = 0;
    if (raw.length > 95) {
      err = raw[95] & 0xFF;
    }
    return FileHeadInfo(
      fileId: fileId,
      fileSize: fileSize,
      errorCode: err,
      hasKeys: raw.length >= 97,
    );
  }

  @override
  String toString() =>
      'FileHeadInfo(id=$fileId, size=$fileSize, err=$errorCode, keys=$hasKeys)';
}
