import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late _Ble ble;
  late RecorderController controller;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('ble-download-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => directory.path,
        );
    ble = _Ble();
    controller =
        RecorderController(
            loadPersistedState: false,
            ble: ble,
            wifiSoftApStartupDelay: Duration.zero,
          )
          ..connected = true
          ..phase = AppPhase.ready
          ..streamQuietWindow = const Duration(milliseconds: 40)
          ..streamQuietPollInterval = const Duration(milliseconds: 10);
    final hsOk = await controller.establishEncryptSession(
      mtuWaitTimeout: Duration.zero,
    );
    expect(hsOk, isTrue);
  });

  tearDown(() async {
    controller.autoRealtime = false;
    ble.finish();
    await _until(
      () =>
          !controller.autoTransferActive &&
          controller.downloadingFileId == null,
    );
    await Future<void>.delayed(const Duration(milliseconds: 250));
    controller.dispose();
    await Future<void>.delayed(Duration.zero);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    await directory.delete(recursive: true);
  });

  Future<Directory> tombstone101() async {
    final exports = await Directory(
      '${directory.path}/AnkerRecorder/exports',
    ).create(recursive: true);
    await File('${exports.path}/101.wav').writeAsBytes(List.filled(200, 0));
    await controller.listFiles();
    ble.filePage([101]);
    await _until(() => controller.localPathFor(101) != null);
    final result = await controller.deleteLocalExports([
      '${exports.path}/101.wav',
    ]);
    expect(result.failed, isEmpty);
    expect(controller.localPathFor(101), isNull);
    expect(controller.locallyDeletedFileIds, contains(101));
    return exports;
  }

  Future<void> startBacklog() async {
    final exports = await Directory(
      '${directory.path}/AnkerRecorder/exports',
    ).create(recursive: true);
    await File('${exports.path}/101.wav').writeAsBytes(List.filled(200, 0));
    await controller.listFiles();
    ble.filePage([103, 102, 101]);
    await _until(() => ble.downloads.isNotEmpty);
    expect(ble.downloads.first, 103);
  }

  test(
    'auto transfer counts completed device recordings, not batch attempts',
    () async {
      await startBacklog();
      expect(controller.statusMessage, startsWith('自动传输 1/3'));
      ble.finish();
      await _until(() => ble.downloads.length == 2);
      expect(controller.statusMessage, startsWith('自动传输 2/3'));
    },
  );

  test('manual download takes priority over a running BLE backlog', () async {
    await startBacklog();
    final requested = controller.files.singleWhere((f) => f.fileId == 102);
    final work = controller.downloadFileOverBle(requested);
    expect(controller.downloadingFileId, 102);
    await _until(() => ble.downloads.contains(102));
    ble.finish();
    await work;
    expect(controller.localPathFor(102), isNotNull);
    expect(controller.downloadingFileId, isNull);
    await _until(() => ble.downloads.length == 3);
    expect(ble.downloads, [103, 102, 103]);
  });

  test(
    'failed automatic downloads do not increment the completed count',
    () async {
      ble.failDownloads.add(103);
      await startBacklog();
      await _until(() => ble.downloads.length == 2);
      expect(controller.statusMessage, startsWith('自动传输 1/3'));
      expect(controller.localPathFor(103), isNull);
    },
  );

  test(
    'manual request during backlog preparation reserves the BLE puller',
    () async {
      Future<void>? manual;
      void request() {
        if (!controller.autoTransferActive || manual != null) return;
        controller.removeListener(request);
        manual = controller.downloadFileOverBle(
          controller.files.singleWhere((file) => file.fileId == 102),
        );
      }

      controller.addListener(request);
      await controller.listFiles();
      ble.filePage([103, 102]);
      await _until(() => ble.downloads.isNotEmpty);
      expect(ble.downloads, [102]);
      expect(controller.downloadingFileId, 102);
      ble.finish();
      await manual;
      await _until(() => ble.downloads.length == 2);
      expect(ble.downloads, [102, 103]);
    },
  );

  test('a truncated local export is downloaded again', () async {
    final exports = await Directory(
      '${directory.path}/AnkerRecorder/exports',
    ).create(recursive: true);
    // One 20 ms frame on disk; the device lists 8 frames (160 ms).
    await File('${exports.path}/101.opus').writeAsBytes(List.filled(160, 0));
    await controller.listFiles();
    ble.filePage([101], listSize: 160);
    await _until(() => ble.downloads.isNotEmpty);
    expect(ble.downloads, [101]);
  });

  test('a complete local export is not downloaded again', () async {
    final exports = await Directory(
      '${directory.path}/AnkerRecorder/exports',
    ).create(recursive: true);
    await File('${exports.path}/101.opus').writeAsBytes(List.filled(1280, 0));
    await controller.listFiles();
    ble.filePage([101], listSize: 160);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(ble.downloads, isEmpty);
  });

  test('locally deleted recordings are not auto-transferred again', () async {
    await tombstone101();
    await controller.listFiles();
    ble.filePage([101]);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(ble.downloads, isEmpty);
    expect(controller.localPathFor(101), isNull);
  });

  test('manual download clears the local deletion tombstone', () async {
    await tombstone101();
    final file = controller.files.singleWhere((f) => f.fileId == 101);
    final work = controller.downloadFileOverBle(file);
    await _until(() => ble.downloads.contains(101));
    ble.finish();
    await work;
    expect(controller.localPathFor(101), isNotNull);
    expect(controller.locallyDeletedFileIds, isNot(contains(101)));
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(ble.downloads, [101]);
  });

  test('device delete yields auto-transfer and removes the row', () async {
    await startBacklog();
    expect(controller.autoTransferActive, isTrue);
    await controller.deleteFile(103);
    expect(ble.deletes, [103]);
    expect(controller.files.map((f) => f.fileId), isNot(contains(103)));
    expect(controller.autoTransferActive, isFalse);
  });

  test('refused file list reports an error and keeps the known list', () async {
    controller.autoRealtime = false;
    await controller.listFiles();
    ble.filePage([103, 102]);
    await _until(() => controller.files.length == 2);

    await controller.listFiles();
    ble.refuseFileList();
    await _until(() => controller.errorMessage != null);

    expect(controller.files.map((f) => f.fileId), [103, 102]);
  });

  test('Wi-Fi export preempts a running BLE auto-transfer backlog', () async {
    await startBacklog();
    expect(controller.autoTransferActive, isTrue);
    expect(controller.canStartWifiExport, isTrue);

    final ep = await controller.beginWifiExport();
    expect(ep, isNotNull);
    expect(ep!.ip, '192.168.4.1');
    expect(ep.port, 443);
    expect(controller.autoTransferActive, isFalse);
    expect(controller.phase, AppPhase.busy);
    expect(controller.needsWifiJoin, isTrue);
    expect(ble.wifiConfigRequests, 1);

    await controller.cancelWifiExport();
  });

  test('Wi-Fi export preempts an active manual BLE download', () async {
    controller.autoRealtime = false;
    await controller.listFiles();
    ble.filePage([103, 102]);
    await _until(() => controller.files.length == 2);

    final target = controller.files.singleWhere((f) => f.fileId == 102);
    final manualDownload = controller.downloadFileOverBle(target);
    await _until(() => ble.downloads.contains(102));
    expect(controller.downloadingFileId, 102);
    expect(controller.canStartWifiExport, isTrue);

    final ep = await controller.beginWifiExport(files: [target]);
    await manualDownload;
    expect(ep, isNotNull);
    expect(controller.downloadingFileId, isNull);
    expect(controller.phase, AppPhase.busy);
    expect(controller.needsWifiJoin, isTrue);
    expect(ble.wifiConfigRequests, 1);

    await controller.cancelWifiExport();
  });
}

Future<void> _until(bool Function() ready) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (!ready() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(
    ready(),
    isTrue,
    reason: 'BLE operation did not reach the expected state',
  );
}

class _Ble extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final downloads = <int>[];
  final deletes = <int>[];
  final failDownloads = <int>{};
  int wifiConfigRequests = 0;

  final _devKeyPair = DeviceCrypto.generateKeyPair();
  final _nonce = Uint8List.fromList(List.generate(16, (i) => i + 1));
  final _sessionNonce = Uint8List.fromList(List.generate(16, (i) => 50 + i));
  final _fileKey = Uint8List.fromList(
    List.generate(32, (i) => (3 * i + 7) & 0xFF),
  );
  Uint8List? _sessionKey;

  // The list reports 20 units per frame; finish() sends one 160-byte frame.
  void filePage(List<int> ids, {int listSize = 20}) {
    final data = ByteData(2 + ids.length * 12)
      ..setUint16(0, ids.length, Endian.little);
    for (var i = 0; i < ids.length; i++) {
      data.setUint32(2 + i * 12, ids[i], Endian.little);
      data.setUint32(6 + i * 12, ids[i] + 1, Endian.little);
      data.setUint32(10 + i * 12, listSize, Endian.little);
    }
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1B,
        cmdId: 0x0E,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

  // Firmware 03.56 refusal: success status byte, lone FF payload.
  void refuseFileList() => _packets.add(
    DecodedPacket(
      raw: Uint8List(0),
      statusByte: 1,
      cmdType: 0x1B,
      cmdId: 0x0E,
      payload: Uint8List.fromList(const [0xFF]),
    ),
  );

  Uint8List _buildHead(int fileId) {
    final plain = Uint8List.fromList([
      ...utf8.encode(DeviceCrypto.fileKeyMagic),
      ..._fileKey,
    ]);
    final enc = DeviceCrypto.aesCtrDecrypt(
      data: plain,
      key: _sessionKey!,
      iv: _sessionNonce,
    )!;
    final raw = Uint8List(97);
    raw.setRange(9, 13, u32Le(fileId));
    raw.setRange(13, 17, u32Le(166));
    raw.setRange(17, 33, _nonce);
    raw.setRange(33, 79, enc);
    raw.setRange(79, 95, _sessionNonce);
    return raw;
  }

  void finish() {
    final plain = Uint8List(160)
      ..fillRange(1, 160, 0x55)
      ..[0] = 0xBC;
    final enc = AesCtrStreamDecrypt(
      fileKey: _fileKey,
      nonce: _nonce,
    ).decryptChunk(plain, 0)!;
    final raw = Uint8List(175)..setRange(14, 174, enc);
    _emit(0x08, raw);
    _emit(0x0A, Uint8List(10));
  }

  void _emit(int id, Uint8List raw) => _packets.add(
    DecodedPacket(
      raw: raw,
      statusByte: 1,
      cmdType: 0x1A,
      cmdId: id,
      payload: Uint8List(0),
    ),
  );

  @override
  Stream<DecodedPacket> get packets => _packets.stream;
  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();
  @override
  Stream<bool> get connectionState => const Stream.empty();
  @override
  Stream<String> get logs => const Stream.empty();
  @override
  bool get isConnected => true;
  @override
  Future<void> writeCommand(List<int> frame) async {
    if (frame[5] == 0x2E && frame[6] == 0x01) {
      final appPub = Uint8List.fromList(frame.sublist(9, 9 + 65));
      final shared = DeviceCrypto.computeSharedSecret(
        _devKeyPair.privateKey,
        appPub,
      )!;
      _sessionKey = DeviceCrypto.deriveBindingKey(shared);
      final payload = [..._devKeyPair.publicKey, ...shared];
      final total = 10 + payload.length;
      final body = <int>[
        0x09,
        0xFF,
        0x00,
        0x00,
        0x01,
        0x2E,
        0x01,
        total & 0xFF,
        (total >> 8) & 0xFF,
        ...payload,
      ];
      final raw = Uint8List.fromList([...body, ProtocolFrame.checksum(body)]);
      scheduleMicrotask(() => _packets.add(DecodedPacket.fromBytes(raw)));
    } else if (frame[5] == 0x1A && frame[6] == 0x10) {
      // Delete payload is a bare u32 file id right after the 9-byte header.
      final id = readU32Le(Uint8List.fromList(frame), 9);
      deletes.add(id);
      _packets.add(
        DecodedPacket(
          raw: Uint8List(0),
          statusByte: 1,
          cmdType: 0x1A,
          cmdId: 0x10,
          payload: Uint8List.fromList(const [1]),
        ),
      );
    } else if (frame[5] == 0x1A && frame[6] == 0x07) {
      final id = readU32Le(Uint8List.fromList(frame), 13);
      downloads.add(id);
      if (failDownloads.contains(id)) throw StateError('BLE request failed');
      _emit(0x07, _buildHead(id));
    } else if (frame[5] == 0x1A && frame[6] == 0x05) {
      wifiConfigRequests++;
      // Reverse-ordered IPv4 bytes at raw[9..12] (192.168.4.1) + LE port 443.
      final raw = Uint8List(16)
        ..[4] = 1
        ..[5] = 0x1A
        ..[6] = 0x05
        ..[9] = 1
        ..[10] = 4
        ..[11] = 168
        ..[12] = 192
        ..[13] = 443 & 0xFF
        ..[14] = (443 >> 8) & 0xFF;
      _packets.add(
        DecodedPacket(
          raw: raw,
          statusByte: 1,
          cmdType: 0x1A,
          cmdId: 0x05,
          payload: raw.sublist(9, 15),
        ),
      );
    }
  }

  @override
  Future<void> dispose() => _packets.close();
}
