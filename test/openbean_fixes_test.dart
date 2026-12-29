import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppLifecycleState;

import 'package:anker_recorder/audio/ogg_opus.dart';
import 'package:anker_recorder/audio/recording_highlights.dart';
import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/ble/transfer_spool.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/main.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

Uint8List _rxBytes(
  int cmdType,
  int cmdId, {
  int status = 0x01,
  List<int> payload = const [],
}) {
  final total = 10 + payload.length;
  final body = <int>[
    0x09,
    0xFF,
    0x00,
    0x00,
    status & 0xFF,
    cmdType & 0xFF,
    cmdId & 0xFF,
    total & 0xFF,
    (total >> 8) & 0xFF,
    ...payload,
  ];
  return Uint8List.fromList([...body, ProtocolFrame.checksum(body)]);
}

DecodedPacket _rx(
  int cmdType,
  int cmdId, {
  int status = 0x01,
  List<int> payload = const [],
}) => DecodedPacket.fromBytes(
  _rxBytes(cmdType, cmdId, status: status, payload: payload),
);

Uint8List _headFrame({
  required int fileId,
  required int headSize,
  int errorCode = 0,
  Uint8List? nonce,
  Uint8List? encryptedFileKey,
  Uint8List? sessionNonce,
}) {
  final raw = Uint8List(97);
  raw[0] = 0x09;
  raw[1] = 0xFF;
  raw[4] = 0x01;
  raw[5] = 0x1A;
  raw[6] = 0x07;
  raw[7] = 97;
  raw[8] = 0;
  raw.setRange(9, 13, u32Le(fileId));
  raw.setRange(13, 17, u32Le(headSize));
  if (nonce != null) raw.setRange(17, 33, nonce);
  if (encryptedFileKey != null) raw.setRange(33, 79, encryptedFileKey);
  if (sessionNonce != null) raw.setRange(79, 95, sessionNonce);
  raw[95] = errorCode & 0xFF;
  raw[96] = ProtocolFrame.checksum(raw.sublist(0, 96));
  return raw;
}

Uint8List _sliceFrame(
  int seq, {
  int flags = 0,
  int fillByte = 0xBC,
  Uint8List? payload160,
}) {
  final data = payload160 ?? (Uint8List(160)..fillRange(0, 160, fillByte));
  final payload = <int>[...u32Le(seq), flags & 0xFF, ...data, 0x00];
  return _rxBytes(RxCmd.transportType, RxCmd.fileSliceId, payload: payload);
}

/// Simulated D3200 recorder with real AES-256-CTR file key wrapping & slice crypto.
class _Dev {
  _Dev(this.sessionKey);

  final Uint8List sessionKey;
  final nonce = Uint8List.fromList(List.generate(16, (i) => i + 1));
  final sessionNonce = Uint8List.fromList(List.generate(16, (i) => 100 + i));
  final fileKey = Uint8List.fromList(List.generate(32, (i) => (7 * i) & 0xFF));

  Uint8List head(int fileId, int frames, {int err = 0}) {
    final plain = Uint8List.fromList([
      ...utf8.encode(DeviceCrypto.fileKeyMagic),
      ...fileKey,
    ]);
    final enc = DeviceCrypto.aesCtrDecrypt(
      data: plain,
      key: sessionKey,
      iv: sessionNonce,
    )!;
    return _headFrame(
      fileId: fileId,
      headSize: frames * 166,
      nonce: nonce,
      encryptedFileKey: enc,
      sessionNonce: sessionNonce,
      errorCode: err,
    );
  }

  /// Ciphertext for audio frame [seq] whose plaintext is TOC 0xBC + [fill].
  Uint8List slice(int seq, {int flags = 0, int fill = 0x55, Uint8List? key}) {
    final plain = Uint8List(160)
      ..fillRange(1, 160, fill)
      ..[0] = 0xBC;
    final enc = AesCtrStreamDecrypt(
      fileKey: key ?? fileKey,
      nonce: nonce,
    ).decryptChunk(plain, seq)!;
    return _sliceFrame(seq, flags: flags, payload160: enc);
  }
}

int _badFrames(Uint8List bytes, {int fill = 0x55}) {
  var bad = 0;
  for (var o = 0; o + 160 <= bytes.length; o += 160) {
    if (bytes[o] != 0xBC || bytes[o + 1] != fill || bytes[o + 159] != fill) {
      bad++;
    }
  }
  return bad;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final sessionKey = Uint8List.fromList(List.generate(32, (i) => 200 - i));
  final otherKey = Uint8List.fromList(
    List.generate(32, (i) => (3 * i + 1) & 0xFF),
  );

  group('Protocol framing & models', () {
    test('processBuffer resyncs by 1 byte on bad checksum and trims noise', () {
      final valid = _rxBytes(0x01, 0x01, payload: const [0x42]);
      final falseHeader = <int>[
        0x09, 0xFF, 0x00, 0x00, 0x01, 0x99, 0x99, 0x10, 0x00, 0xAA,
        0xBB, 0xCC, 0xDD, 0xEE, 0x11, 0x00, // bad checksum
      ];
      final combined = <int>[...falseHeader.sublist(0, 10), ...valid];
      final out = ProtocolFrame.processBuffer(combined);
      expect(out, hasLength(1));
      expect(out.first.cmdType, 0x01);
      expect(out.first.cmdId, 0x01);
      expect(out.first.payload, [0x42]);

      final splitBuf = <int>[1, 2, 3, 4, 5, 6, 7, 8, 9, 0x09, 0xFF, 0x00];
      expect(ProtocolFrame.processBuffer(splitBuf), isEmpty);
      expect(splitBuf, [0x09, 0xFF, 0x00]);
      splitBuf.addAll(valid.sublist(3));
      final splitOut = ProtocolFrame.processBuffer(splitBuf);
      expect(splitOut, hasLength(1));
      expect(splitOut.first.payload, [0x42]);
    });

    test('DecodedPacket detects 0xFE unbound refusal alongside 0xFF', () {
      final unbound = _rx(0x1B, 0x0E, payload: const [0xFE]);
      expect(unbound.isUnbound, isTrue);
      expect(unbound.isUnauthorized, isFalse);
      expect(unbound.isRejected, isTrue);
      expect(unbound.isSuccess, isFalse);
    });

    test(
      'DeviceInfoModel parses deviceColor and gates case charging on mic',
      () {
        expect(DeviceColor.fromRaw(0), DeviceColor.black);
        expect(DeviceColor.fromRaw(0x30), DeviceColor.black);
        expect(DeviceColor.fromRaw(0x31), DeviceColor.black);
        expect(DeviceColor.fromRaw(1), DeviceColor.white);
        expect(DeviceColor.fromRaw(2), DeviceColor.white);
        expect(DeviceColor.fromRaw(0x32), DeviceColor.white);
        expect(DeviceColor.fromRaw(0x99), DeviceColor.other);

        final outOfCase = DeviceInfoModel(charging: false, boxCharging: true);
        expect(outOfCase.isCaseActivelyCharging, isFalse);

        final dockedCharging = DeviceInfoModel(
          charging: true,
          boxCharging: true,
        );
        expect(dockedCharging.isCaseActivelyCharging, isTrue);

        final payload = <int>[
          1, // connectStatus
          8, // mic battery bucket -> 90%
          0, // micCharging = false (out of case)
          ...ascii.encode('04.82'),
          ...ascii.encode('007f1d04cca30000'),
          ...u32Le(60000000),
          ...u32Le(50000000),
          1, // boxCharging = true (stale while bean out of case)
          ...ascii.encode('1.2.1'),
          9, // boxBattery -> 100%
          0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, // boxMac
          0x32, // deviceColor = ASCII '2' (Pearl White)
          1, 2, 1, 1, // auto-off + lights
          0, // recording
          ...ascii.encode('03.06'),
        ];
        final raw = _rxBytes(0x01, 0x01, payload: payload);
        final parsed = DeviceInfoModel.parsePacket(raw);
        expect(parsed.deviceColor, DeviceColor.white);
        expect(parsed.boxCharging, isTrue);
        expect(parsed.isCaseActivelyCharging, isFalse);
      },
    );

    test(
      'SliceFlags.isMark and parseAudioSlices handle multi-slice frames',
      () {
        expect(SliceFlags.isMark(0x00), isFalse);
        expect(SliceFlags.isMark(0x01), isTrue);
        expect(SliceFlags.isMark(0x02), isFalse);
        expect(SliceFlags.isMark(0x03), isTrue);
        expect(SliceFlags.isMark(0x04), isFalse);
        expect(SliceFlags.isMark(0x05), isTrue);

        final multiPayload = <int>[
          ...u32Le(10),
          0x03,
          ...List.filled(160, 0xAA),
          0x00,
          ...u32Le(11),
          0x04,
          ...List.filled(160, 0xBB),
          0x00,
        ];
        final frame = _rxBytes(
          RxCmd.transportType,
          RxCmd.fileSliceId,
          payload: multiPayload,
        );
        final parsed = parseAudioSlices(frame);
        expect(parsed, hasLength(2));
        expect(parsed[0].seq, 10);
        expect(parsed[0].isMark, isTrue);
        expect(parsed[0].data[0], 0xAA);
        expect(parsed[1].seq, 11);
        expect(parsed[1].isMark, isFalse);
        expect(parsed[1].data[0], 0xBB);
      },
    );

    test('OggOpus writes 312 pre-skip in OpusHead', () {
      final frame = Uint8List(160)..[0] = 0xBC;
      final ogg = OggOpus.muxRawFrames(frame);
      final opusHead = ogg.sublist(28, 28 + 19);
      expect(ascii.decode(opusHead.sublist(0, 8)), 'OpusHead');
      expect(readU16Le(opusHead, 10), 312);
    });

    test('DeviceCommands.stopRecord encodes 18/82 payload 00', () {
      final frame = DeviceCommands.stopRecord();
      expect(frame[5], 0x18);
      expect(frame[6], 0x82);
      expect(frame[9], 0x00);
      expect(ProtocolFrame.verifyChecksum(frame), isTrue);
    });
  });

  group('Firmware 03.68 listing, auth refusal, binding, stop, and delete', () {
    test(
      'empty 1B/0E falls back to paginated 1A/0E for rest of session',
      () async {
        final ble = _StubBle();
        final controller =
            RecorderController(loadPersistedState: false, ble: ble)
              ..connected = true
              ..autoRealtime = false
              ..phase = AppPhase.ready;
        addTearDown(() async {
          controller.dispose();
          await ble.close();
        });

        final refresh = controller.refreshDeviceFiles();
        await Future<void>.delayed(Duration.zero);
        expect(ble.cmds, ['1B/0E']);

        ble.emit(_rx(0x1B, 0x0E, payload: const []));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(ble.cmds, ['1B/0E', '1A/0E']);

        ble.emit(_fileList1A(List.generate(10, (i) => 2000 + i)));
        await Future<void>.delayed(const Duration(milliseconds: 90));
        expect(ble.cmds, ['1B/0E', '1A/0E', '1A/0E']);

        ble.emit(_fileList1A([2010, 2011]));
        await refresh.timeout(const Duration(seconds: 1));
        expect(controller.files, hasLength(12));

        ble.cmds.clear();
        await controller.listFiles();
        expect(ble.cmds, ['1A/0E']);
      },
    );

    test(
      'S6: two overlapping 1B/0E requests on 03.68 still load all 25 files',
      () async {
        final ble = _StubBle();
        final controller =
            RecorderController(loadPersistedState: false, ble: ble)
              ..connected = true
              ..autoRealtime = false
              ..phase = AppPhase.ready;
        addTearDown(() async {
          controller.dispose();
          await ble.close();
        });

        ble.onWrite = (cmd, f) {
          if (cmd == '1B/0E') {
            Future<void>.delayed(
              const Duration(milliseconds: 25),
              () => ble.emit(_rx(0x1B, 0x0E)),
            );
          } else if (cmd == '1A/0E') {
            final page = f[9] | (f[10] << 8);
            final ids = [
              for (var i = page * 10 + 1; i <= 25 && i <= page * 10 + 10; i++)
                i,
            ];
            Future<void>.delayed(
              const Duration(milliseconds: 40),
              () => ble.emit(_fileList1A(ids)),
            );
          }
        };

        await controller.listFiles();
        await Future<void>.delayed(const Duration(milliseconds: 5));
        // Second overlapping 1B/0E whose empty reply arrives mid-pagination.
        await ble.writeCommand(DeviceCommands.listFilesWithEndTime());

        await _until(() => controller.files.length == 25);
        expect(controller.files, hasLength(25));
      },
    );

    test('0xFE unbound refusal preserves list and sets noBindingKey', () async {
      final ble = _StubBle();
      final controller = RecorderController(loadPersistedState: false, ble: ble)
        ..connected = true
        ..autoRealtime = false
        ..phase = AppPhase.ready
        ..files = [OfflineFileEntry(fileId: 500, sizeBytes: 100)];
      addTearDown(() async {
        controller.dispose();
        await ble.close();
      });

      await controller.listFiles();
      ble.emit(_rx(0x1B, 0x0E, payload: const [0xFE]));
      await Future<void>.delayed(Duration.zero);

      expect(controller.authState, DeviceAuthState.noBindingKey);
      expect(controller.errorMessage, contains('0xFE'));
      expect(controller.files.map((f) => f.fileId), [500]);
    });

    test('0B/88 with mismatched ECDH shared secret is rejected', () async {
      final ble = _StubBle();
      final controller = RecorderController(loadPersistedState: false, ble: ble)
        ..connected = true
        ..phase = AppPhase.ready;
      addTearDown(() async {
        controller.dispose();
        await ble.close();
      });

      final devPair = DeviceCrypto.generateKeyPair();
      final bogusShared = Uint8List.fromList(List.filled(32, 0xAA));
      ble.onWrite = (cmd, frame) {
        if (cmd == '0B/87') {
          scheduleMicrotask(() {
            ble.emit(_rx(0x0B, 0x87, payload: const [0x00]));
            ble.emit(
              _rx(
                0x0B,
                0x88,
                payload: [
                  0x01,
                  0x41,
                  ...devPair.publicKey,
                  0x20,
                  ...bogusShared,
                ],
              ),
            );
          });
        }
      };

      final ok = await controller.bindDeviceWithKey(
        timeout: const Duration(seconds: 2),
      );
      expect(ok, isFalse);
      expect(controller.hasAuthCredentials, isFalse);
      expect(controller.errorMessage, contains('不匹配'));
    });

    test(
      'stopRecord sends pause (02) then stop (00) and transitions when confirmed',
      () async {
        final ble = _StubBle();
        final controller =
            RecorderController(loadPersistedState: false, ble: ble)
              ..connected = true
              ..autoRealtime = false
              ..recording = true
              ..phase = AppPhase.ready;
        addTearDown(() async {
          controller.dispose();
          await ble.close();
        });

        ble.onWrite = (cmd, frame) {
          if (cmd == '18/82' && frame[9] == 0x02) {
            scheduleMicrotask(
              () => ble.emit(_rx(0x18, 0x82, payload: const [0x02])),
            );
          } else if (cmd == '18/82' && frame[9] == 0x00) {
            scheduleMicrotask(() {
              ble.emit(_rx(0x18, 0x82, payload: const [0x00]));
              ble.emit(
                _rx(
                  0x1A,
                  0x0A,
                  payload: [0x00, 0x30, 0x1B, 0x00, 0x00, ...u32Le(1799000123)],
                ),
              );
            });
          }
        };

        await controller.stopRecord();
        expect(controller.recording, isFalse);
        expect(controller.errorMessage, isNull);
        expect(
          ble.frames
              .where((f) => f[5] == 0x18 && f[6] == 0x82)
              .map((f) => f[9])
              .toList(),
          [0x02, 0x00],
        );
        expect(ble.cmds, contains('1B/0E'));
      },
    );

    test(
      'S5: stopRecord with silent recorder does not claim stopped',
      () async {
        final ble = _StubBle();
        final controller =
            RecorderController(loadPersistedState: false, ble: ble)
              ..connected = true
              ..autoRealtime = false
              ..recording = true
              ..phase = AppPhase.ready;
        addTearDown(() async {
          controller.dispose();
          await ble.close();
        });

        await controller.stopRecord(
          pauseAckTimeout: const Duration(milliseconds: 25),
          stopAckTimeout: const Duration(milliseconds: 25),
          fileDoneTimeout: const Duration(milliseconds: 25),
        );
        expect(controller.recording, isTrue);
        expect(controller.errorMessage, isNotNull);
        expect(controller.errorMessage, contains('未响应'));
      },
    );

    test(
      'deleteFile refuses while recording and waits for 1A/10 ACK',
      () async {
        final ble = _StubBle();
        final controller =
            RecorderController(loadPersistedState: false, ble: ble)
              ..connected = true
              ..autoRealtime = false
              ..recording = true
              ..phase = AppPhase.ready
              ..files = [OfflineFileEntry(fileId: 777, sizeBytes: 100)];
        addTearDown(() async {
          controller.dispose();
          await ble.close();
        });

        await controller.deleteFile(777);
        expect(ble.cmds, isEmpty);
        expect(controller.files.map((f) => f.fileId), [777]);
        expect(controller.errorMessage, contains('正在录音'));

        controller.recording = false;
        ble.onWrite = (cmd, frame) {
          if (cmd == '1A/10') {
            scheduleMicrotask(() => ble.emit(_rx(0x1A, 0x10, status: 0x00)));
          }
        };
        await controller.deleteFile(777);
        expect(ble.cmds, ['1A/10']);
        expect(controller.files.map((f) => f.fileId), [777]);
        expect(controller.errorMessage, contains('未确认删除'));
      },
    );

    test(
      'R7: overlapping deleteFile calls serialize without mixing ACKs',
      () async {
        final ble = _StubBle();
        final controller =
            RecorderController(loadPersistedState: false, ble: ble)
              ..connected = true
              ..autoRealtime = false
              ..phase = AppPhase.ready
              ..deleteAckTimeout = const Duration(milliseconds: 300)
              ..files = [
                OfflineFileEntry(fileId: 1, sizeBytes: 100),
                OfflineFileEntry(fileId: 2, sizeBytes: 100),
              ];
        addTearDown(() async {
          controller.dispose();
          await ble.close();
        });

        ble.onWrite = (cmd, f) {
          if (cmd == '1A/10') {
            Future<void>.delayed(
              const Duration(milliseconds: 35),
              () => ble.emit(_rx(0x1A, 0x10, payload: const [1])),
            );
          }
        };

        final first = controller.deleteFile(1);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        final second = controller.deleteFile(2);
        await Future.wait([first, second]);

        expect(ble.cmds.where((c) => c == '1A/10').length, 2);
        expect(controller.files, isEmpty);
        expect(controller.errorMessage, isNull);
      },
    );
  });

  group('TransferSpool, strict decryption, BLE resume, & errorCode', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('openbean-fixes-');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => tempDir.path,
          );
    });

    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            null,
          );
      await tempDir.delete(recursive: true);
    });

    test(
      'encrypted BLE pull deduplicates, sorts out-of-order, fills gap, and preserves marks',
      () async {
        final dev = _Dev(sessionKey);
        final packets = StreamController<DecodedPacket>.broadcast();
        addTearDown(packets.close);
        final file = OfflineFileEntry(fileId: 8801, sizeBytes: 5 * 20);
        final pull = BleFilePull(
          packets: packets.stream,
          write: (_) async {
            packets.add(DecodedPacket.fromBytes(dev.head(file.fileId, 5)));
            packets.add(DecodedPacket.fromBytes(dev.slice(1)));
            packets.add(DecodedPacket.fromBytes(dev.slice(0, flags: 0x03)));
            packets.add(DecodedPacket.fromBytes(dev.slice(1))); // dup
            packets.add(DecodedPacket.fromBytes(dev.slice(4, flags: 0x05)));
            packets.add(DecodedPacket.fromBytes(dev.slice(3)));
            packets.add(_rx(0x1A, 0x0A));
          },
          crypto: DeviceCrypto()..sessionKey = sessionKey,
        );

        final path = await pull.pullFile(file);
        final bytes = await File(path).readAsBytes();
        expect(bytes.length, 5 * 160);
        // Gap at seq 2 was filled with a 160-byte PLC frame starting with 0xBC.
        expect(bytes[2 * 160], 0xBC);
        expect(bytes[2 * 160 + 1], 0x00);

        final highlights = await readRecordingHighlights(path, file.fileId);
        expect(highlights, [0, 80]);
      },
    );

    test(
      'R1 (BLE): stale encrypted slices before head are dropped without corrupting file',
      () async {
        final dev = _Dev(sessionKey);
        final packets = StreamController<DecodedPacket>.broadcast();
        addTearDown(packets.close);
        final pull = BleFilePull(
          packets: packets.stream,
          write: (_) async {
            // Leftover slices 40..79 from previously cancelled file.
            for (var s = 40; s < 80; s++) {
              packets.add(
                DecodedPacket.fromBytes(
                  dev.slice(s, fill: 0x11, key: otherKey),
                ),
              );
            }
            packets.add(DecodedPacket.fromBytes(dev.head(500, 400)));
            for (var s = 0; s < 400; s++) {
              packets.add(DecodedPacket.fromBytes(dev.slice(s)));
            }
            packets.add(_rx(0x1A, 0x0A));
          },
          crypto: DeviceCrypto()..sessionKey = sessionKey,
        );

        final path = await pull.pullFile(
          OfflineFileEntry(fileId: 500, sizeBytes: 400 * 20),
        );
        final bytes = await File(path).readAsBytes();
        expect(bytes.length, 400 * 160);
        expect(_badFrames(bytes), 0);
      },
    );

    test(
      'R2 (BLE): resume mismatch drops pre-head stale slices on immediate offset-0 retry',
      () async {
        final dev = _Dev(sessionKey);
        final packets = StreamController<DecodedPacket>.broadcast();
        addTearDown(packets.close);
        final offsets = <int>[];
        final dest = p.join(
          tempDir.path,
          'AnkerRecorder',
          'exports',
          '501.opus',
        );
        final spool = await TransferSpool.open(dest);
        for (var s = 0; s < 100; s++) {
          spool.put(
            s,
            Uint8List(160)
              ..fillRange(1, 160, 0x55)
              ..[0] = 0xBC,
          );
        }
        await spool.close();

        final pull = BleFilePull(
          packets: packets.stream,
          write: (f) async {
            offsets.add(readU32Le(Uint8List.fromList(f), 9));
            if (offsets.length == 1) {
              packets.add(DecodedPacket.fromBytes(dev.head(501, 400)));
              packets.add(
                DecodedPacket.fromBytes(
                  dev.slice(150, fill: 0x11, key: otherKey),
                ),
              );
            } else {
              for (var s = 151; s < 200; s++) {
                packets.add(
                  DecodedPacket.fromBytes(
                    dev.slice(s, fill: 0x11, key: otherKey),
                  ),
                );
              }
              packets.add(DecodedPacket.fromBytes(dev.head(501, 400)));
              for (var s = 0; s < 400; s++) {
                packets.add(DecodedPacket.fromBytes(dev.slice(s)));
              }
              packets.add(_rx(0x1A, 0x0A));
            }
          },
          crypto: DeviceCrypto()..sessionKey = sessionKey,
        );

        final path = await pull.pullFile(
          OfflineFileEntry(fileId: 501, sizeBytes: 400 * 20),
        );
        final bytes = await File(path).readAsBytes();
        expect(offsets, [100 * 166, 0]);
        expect(bytes.length, 400 * 160);
        expect(_badFrames(bytes), 0);
      },
    );

    test(
      'R3 (BLE): unwrappable file key is rejected and never saved as opus',
      () async {
        final dev = _Dev(otherKey); // mismatched session key
        final packets = StreamController<DecodedPacket>.broadcast();
        addTearDown(packets.close);
        final pull = BleFilePull(
          packets: packets.stream,
          write: (_) async {
            packets.add(DecodedPacket.fromBytes(dev.head(502, 400)));
            for (var s = 0; s < 400; s++) {
              packets.add(DecodedPacket.fromBytes(dev.slice(s)));
            }
            packets.add(_rx(0x1A, 0x0A));
          },
          crypto: DeviceCrypto()..sessionKey = sessionKey,
        );

        await expectLater(
          pull.pullFile(OfflineFileEntry(fileId: 502, sizeBytes: 400 * 20)),
          throwsStateError,
        );
        final out = File(
          p.join(tempDir.path, 'AnkerRecorder', 'exports', '502.opus'),
        );
        expect(await out.exists(), isFalse);
      },
    );

    test(
      'BLE pull rejects head errorCode != 0 even if slices+done follow, keeping .part',
      () async {
        final dev = _Dev(sessionKey);
        final packets = StreamController<DecodedPacket>.broadcast();
        addTearDown(packets.close);
        final offsets = <int>[];
        final file = OfflineFileEntry(fileId: 8802, sizeBytes: 4 * 20);
        var call = 0;

        final pull = BleFilePull(
          packets: packets.stream,
          write: (frame) async {
            offsets.add(readU32Le(frame, 9));
            call++;
            if (call == 1) {
              // Attempt 1: send slices 0 and 1 (mark on 1), then stall.
              packets.add(DecodedPacket.fromBytes(dev.head(file.fileId, 4)));
              packets.add(DecodedPacket.fromBytes(dev.slice(0)));
              packets.add(DecodedPacket.fromBytes(dev.slice(1, flags: 0x01)));
            } else if (call == 2) {
              // Attempt 2: errorCode=4 followed by slices 2, 3, and 1A/0A.
              // Without the errorCode check this would falsely complete!
              packets.add(
                DecodedPacket.fromBytes(dev.head(file.fileId, 4, err: 4)),
              );
              packets.add(DecodedPacket.fromBytes(dev.slice(2)));
              packets.add(DecodedPacket.fromBytes(dev.slice(3)));
              packets.add(_rx(0x1A, 0x0A));
            } else {
              // Attempt 3: resumes from seq 2 (offset = 2 * 166 = 332).
              packets.add(DecodedPacket.fromBytes(dev.head(file.fileId, 4)));
              packets.add(DecodedPacket.fromBytes(dev.slice(2)));
              packets.add(DecodedPacket.fromBytes(dev.slice(3)));
              packets.add(_rx(0x1A, 0x0A));
            }
          },
          crypto: DeviceCrypto()..sessionKey = sessionKey,
        );

        await expectLater(
          pull.pullFile(file, timeout: const Duration(milliseconds: 120)),
          throwsStateError,
        );
        await expectLater(
          pull.pullFile(file, timeout: const Duration(milliseconds: 200)),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('err=4'),
            ),
          ),
        );
        final dest = p.join(
          tempDir.path,
          'AnkerRecorder',
          'exports',
          '8802.opus',
        );
        expect(await File(dest).exists(), isFalse);
        // Attempt 2 must NOT have written slices 2 & 3 into .part.
        expect(
          await TransferSpool.partFileFor(dest).length(),
          2 * TransferSpool.recordSize,
        );

        final path = await pull.pullFile(
          file,
          timeout: const Duration(milliseconds: 300),
        );
        expect(offsets, [0, 2 * 166, 2 * 166]);
        expect(await File(path).length(), 4 * 160);
        expect(_badFrames(await File(path).readAsBytes()), 0);
        expect(await readRecordingHighlights(path, file.fileId), [20]);
        expect(await TransferSpool.partFileFor(path).exists(), isFalse);
      },
    );

    test(
      'TransferSpool rejects undecrypted transfers and bad TOC consistency',
      () async {
        final dest = p.join(tempDir.path, 'bad_decrypt.opus');
        final spool = await TransferSpool.open(dest, keepExisting: false);
        for (var seq = 0; seq < 60; seq++) {
          final frame = Uint8List(160)..[0] = seq;
          spool.put(seq, frame);
        }

        final undecrypted = spool.evaluate(
          listFrames: 60,
          gotDone: true,
          decrypted: false,
        );
        expect(undecrypted.kind, TransferVerdictKind.rejected);

        final badToc = spool.evaluate(
          listFrames: 60,
          gotDone: true,
          decrypted: true,
        );
        expect(badToc.kind, TransferVerdictKind.rejected);
        await spool.remove();
        expect(await TransferSpool.partFileFor(dest).exists(), isFalse);
      },
    );

    test(
      'StreamQuietPolicy waits, relinks after threshold, respects cooldown, proceeds, and gives up',
      () {
        expect(
          StreamQuietPolicy.next(
            sinceLastStray: const Duration(seconds: 1),
            listened: const Duration(seconds: 2),
            sinceRelink: null,
          ),
          StreamQuietStep.wait,
        );
        expect(
          StreamQuietPolicy.next(
            sinceLastStray: const Duration(seconds: 1),
            listened: const Duration(seconds: 9),
            sinceRelink: null,
          ),
          StreamQuietStep.relink,
        );
        expect(
          StreamQuietPolicy.next(
            sinceLastStray: const Duration(seconds: 1),
            listened: const Duration(seconds: 9),
            sinceRelink: const Duration(minutes: 1),
          ),
          StreamQuietStep.wait,
        );
        expect(
          StreamQuietPolicy.next(
            sinceLastStray: const Duration(seconds: 4),
            listened: const Duration(seconds: 4),
            sinceRelink: null,
          ),
          StreamQuietStep.proceed,
        );
        expect(
          StreamQuietPolicy.next(
            sinceLastStray: const Duration(milliseconds: 100),
            listened: const Duration(seconds: 25),
            sinceRelink: const Duration(seconds: 10),
            maxWait: const Duration(seconds: 25),
          ),
          StreamQuietStep.giveUp,
        );
      },
    );

    test(
      'RealtimeBleStream requests offset 0, rejects head errorCode, and saves marks',
      () async {
        final packets = StreamController<DecodedPacket>.broadcast();
        final sentOffsets = <int>[];
        final stream = RealtimeBleStream(
          packets: packets.stream,
          write: (frame) async {
            if (frame[5] == 0x1A && frame[6] == 0x07) {
              sentOffsets.add(readU32Le(frame, 9));
            }
          },
          crypto: DeviceCrypto(),
        );
        addTearDown(() async {
          await stream.dispose();
          await packets.close();
        });

        final exports = Directory(
          p.join(tempDir.path, 'AnkerRecorder', 'exports'),
        );
        await exports.create(recursive: true);
        final existingPath = p.join(exports.path, '9001.opus');
        await File(existingPath).writeAsBytes(Uint8List(320));

        await stream.startForFile(9001);
        expect(sentOffsets, [0]);

        final settled = stream.stateStream.firstWhere((s) => !s.active);
        packets.add(
          DecodedPacket.fromBytes(
            _headFrame(fileId: 9001, headSize: 0xFFFFFFFF, errorCode: 1),
          ),
        );
        final state = await settled.timeout(const Duration(seconds: 2));
        expect(state.active, isFalse);

        await stream.startForFile(9002);
        packets.add(DecodedPacket.fromBytes(_sliceFrame(100, flags: 0x02)));
        packets.add(DecodedPacket.fromBytes(_sliceFrame(105, flags: 0x03)));
        await Future<void>.delayed(Duration.zero);
        final saved = await stream.stop();
        expect(saved, isNotNull);
        expect(await readRecordingHighlights(saved!, 9002), [100]);
      },
    );
  });

  group('Wi-Fi export, strict crypto, batch isolation, & SoftAP bypass', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('openbean-wifi-');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => tempDir.path,
          );
    });

    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            null,
          );
      await tempDir.delete(recursive: true);
    });

    test(
      'WifiExportService falls back to 192.168.43.1:443 after bare 1A/05 ACK',
      () async {
        final blePackets = StreamController<DecodedPacket>.broadcast();
        addTearDown(blePackets.close);
        final wifi = WifiExportService(
          blePackets: blePackets.stream,
          bleWrite: (frame) async {
            if (frame[5] == 0x1A && frame[6] == 0x05) {
              scheduleMicrotask(() => blePackets.add(_rx(0x1A, 0x05)));
            }
          },
        );
        addTearDown(wifi.dispose);

        final ep = await wifi.openSoftAp(
          ssid: 'WiFi-test',
          password: 'password123',
          bareAckFallbackTimeout: const Duration(milliseconds: 80),
          startupDelay: Duration.zero,
        );
        expect(ep.ip, '192.168.43.1');
        expect(ep.port, 443);
      },
    );

    test(
      'Wi-Fi export drops pre-head stale slices, preserves highlights, rejects bad keys, and refuses truncated files',
      () async {
        final previousOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = previousOverrides);

        final dev = _Dev(sessionKey);
        final badDev = _Dev(otherKey);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        var mode = 'complete_with_stale';
        server.listen((req) async {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.listen((msg) {
            if (msg is String && msg.startsWith('08ee0000001a07')) {
              final raw = DeviceCrypto.parseHex(msg)!;
              final fileId = readU32Le(raw, 13);
              if (mode == 'complete_with_stale') {
                // Pre-head stale slices from another key must be dropped!
                for (var s = 0; s < 3; s++) {
                  ws.add(dev.slice(s, fill: 0x11, key: otherKey));
                }
                ws.add(dev.head(fileId, 3));
                ws.add(dev.slice(0, flags: 0x02));
                ws.add(dev.slice(1, flags: 0x01));
                ws.add(dev.slice(2, flags: 0x04));
                ws.add(_rxBytes(0x1A, 0x0A));
              } else if (mode == 'bad_key') {
                ws.add(badDev.head(fileId, 3));
                for (var s = 0; s < 3; s++) {
                  ws.add(badDev.slice(s));
                }
                ws.add(_rxBytes(0x1A, 0x0A));
              } else if (mode == 'truncated') {
                ws.add(dev.head(fileId, 100));
                ws.add(dev.slice(0));
                ws.add(dev.slice(1));
                ws.close();
              }
            }
          });
        });

        final ep = WifiEndpoint(
          ssid: 'WiFi-test',
          password: 'password123',
          ip: server.address.address,
          port: server.port,
        );
        final wifi = WifiExportService(
          blePackets: const Stream<DecodedPacket>.empty(),
          bleWrite: (_) async {},
          crypto: DeviceCrypto()..sessionKey = sessionKey,
        );
        addTearDown(wifi.dispose);

        // 1. Complete file preceded by stale slices -> 0 corrupt frames + highlights.
        final saved = await wifi.transferFiles(
          endpoint: ep,
          files: [OfflineFileEntry(fileId: 9101, sizeBytes: 3 * 20)],
          useSsl: false,
        );
        expect(saved, hasLength(1));
        final bytes = await File(saved.single).readAsBytes();
        expect(bytes.length, 3 * 160);
        expect(_badFrames(bytes), 0);
        expect(await readRecordingHighlights(saved.single, 9101), [20]);

        // 2. Unwrappable file key -> rejected, never written as opus.
        mode = 'bad_key';
        await expectLater(
          wifi.transferFiles(
            endpoint: ep,
            files: [OfflineFileEntry(fileId: 9103, sizeBytes: 3 * 20)],
            useSsl: false,
          ),
          throwsStateError,
        );
        final exportsDir = p.join(tempDir.path, 'AnkerRecorder', 'exports');
        expect(await File(p.join(exportsDir, '9103.opus')).exists(), isFalse);

        // 3. Truncated transfer -> fails and preserves .part for resume.
        mode = 'truncated';
        await expectLater(
          wifi.transferFiles(
            endpoint: ep,
            files: [OfflineFileEntry(fileId: 9102, sizeBytes: 100 * 20)],
            useSsl: false,
          ),
          throwsStateError,
        );
        expect(await File(p.join(exportsDir, '9102.opus')).exists(), isFalse);
        expect(
          await TransferSpool.partFileFor(
            p.join(exportsDir, '9102.opus'),
          ).exists(),
          isTrue,
        );
      },
    );

    test('Wi-Fi batch continues remaining files when one file fails', () async {
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousOverrides);

      final dev = _Dev(sessionKey);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen((msg) {
          if (msg is String && msg.startsWith('08ee0000001a07')) {
            final raw = DeviceCrypto.parseHex(msg)!;
            final fileId = readU32Le(raw, 13);
            if (fileId == 9201) {
              // First file returns errorCode=1 (missing/busy).
              ws.add(dev.head(fileId, 2, err: 1));
            } else {
              // Second file succeeds cleanly on the same WebSocket.
              ws.add(dev.head(fileId, 2));
              ws.add(dev.slice(0));
              ws.add(dev.slice(1));
              ws.add(_rxBytes(0x1A, 0x0A));
            }
          }
        });
      });

      final ep = WifiEndpoint(
        ssid: 'WiFi-test',
        password: 'password123',
        ip: server.address.address,
        port: server.port,
      );
      final wifi = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
        crypto: DeviceCrypto()..sessionKey = sessionKey,
      );
      addTearDown(wifi.dispose);

      final progressEvents = <ExportProgress>[];
      final sub = wifi.progress.listen(progressEvents.add);
      addTearDown(sub.cancel);

      final saved = await wifi.transferFiles(
        endpoint: ep,
        files: [
          OfflineFileEntry(fileId: 9201, sizeBytes: 2 * 20),
          OfflineFileEntry(fileId: 9202, sizeBytes: 2 * 20),
        ],
        useSsl: false,
      );

      expect(saved, hasLength(1));
      expect(p.basename(saved.single), '9202.opus');
      expect(await File(saved.single).length(), 2 * 160);
      expect(_badFrames(await File(saved.single).readAsBytes()), 0);
      await Future<void>.delayed(Duration.zero);
      expect(progressEvents.last.error, contains('有 1 个文件未完成'));
    });

    test(
      'SoftAP cellular bypass resolves local subnet IP and binds HttpClient connectionFactory',
      () async {
        // 1. Pure subnet matching helper.
        final picked = WifiExportService.findSoftApLocalIp('192.168.43.1', [
          '10.20.30.40',
          '192.168.43.1', // device's own IP must not be selected
          '192.168.4.12',
          '192.168.43.88',
        ]);
        expect(picked, '192.168.43.88');

        final altSubnet = WifiExportService.findSoftApLocalIp('192.168.4.1', [
          '10.20.30.40',
          '192.168.4.55',
        ]);
        expect(altSubnet, '192.168.4.55');

        expect(
          WifiExportService.findSoftApLocalIp('192.168.43.1', [
            '10.20.30.40',
            '192.168.4.55',
          ]),
          isNull,
        );

        // 2. Custom connectionFactory bound to loopback connects cleanly.
        final previousOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = previousOverrides);

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          req.response
            ..statusCode = 200
            ..write('softap-ok');
          await req.response.close();
        });

        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        WifiExportService.configureSoftApHttpClient(
          client,
          localAddress: InternetAddress.loopbackIPv4,
        );
        final req = await client.getUrl(
          Uri.parse('http://${server.address.address}:${server.port}/ping'),
        );
        final resp = await req.close();
        final body = await utf8.decodeStream(resp);
        expect(resp.statusCode, 200);
        expect(body, 'softap-ok');
      },
    );
  });

  group('Stream-quiet relink, R4–R9, wake lifecycle, & real low-MTU logic', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('openbean-ctrl-');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => tempDir.path,
          );
    });

    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            null,
          );
      await tempDir.delete(recursive: true);
    });

    RecorderController makeController(_StubBle ble) =>
        RecorderController(
            loadPersistedState: false,
            ble: ble,
            wifiSoftApStartupDelay: Duration.zero,
          )
          ..autoRealtime = false
          ..bound = true
          ..lastKnownDevice = ScannedDevice(
            id: 'D3200-test',
            name: 'soundcore Work',
            rssi: -42,
            isD3200: true,
          )
          ..activeDevice = ScannedDevice(
            id: 'D3200-test',
            name: 'soundcore Work',
            rssi: -42,
            isD3200: true,
          )
          ..connected = true
          ..phase = AppPhase.ready;

    _Dev? wireHandshake(_StubBle ble) {
      _Dev? activeDev;
      final devPair = DeviceCrypto.generateKeyPair();
      ble.onWrite = (cmd, frame) {
        if (cmd == '2E/01') {
          final appPub = Uint8List.fromList(frame.sublist(9, 9 + 65));
          final shared = DeviceCrypto.computeSharedSecret(
            devPair.privateKey,
            appPub,
          )!;
          activeDev = _Dev(DeviceCrypto.deriveBindingKey(shared));
          scheduleMicrotask(
            () => ble.emit(
              _rx(0x2E, 0x01, payload: [...devPair.publicKey, ...shared]),
            ),
          );
        } else if (cmd == '1A/07' && activeDev != null) {
          final id = readU32Le(frame, 13);
          ble.emit(DecodedPacket.fromBytes(activeDev!.head(id, 1)));
          ble.emit(DecodedPacket.fromBytes(activeDev!.slice(0)));
          ble.emit(_rx(0x1A, 0x0A));
        }
      };
      return activeDev;
    }

    test(
      'R4: waitForStreamQuiet relink resets ECDH session and runs a fresh 2E/01 handshake',
      () async {
        final ble = _StubBle();
        final c = makeController(ble);
        addTearDown(() async {
          c.dispose();
          await ble.close();
        });

        wireHandshake(ble);
        expect(
          await c.establishEncryptSession(mtuWaitTimeout: Duration.zero),
          isTrue,
        );
        final handshakesBefore = ble.cmds.where((x) => x == '2E/01').length;
        expect(handshakesBefore, 1);

        ble.strayAge = const Duration(milliseconds: 1);
        final quiet = await c.waitForStreamQuiet(
          relinkAfter: const Duration(milliseconds: 30),
          pollInterval: const Duration(milliseconds: 5),
        );
        final handshakesAfter = ble.cmds.where((x) => x == '2E/01').length;

        expect(quiet, isTrue);
        expect(ble.dropCalls, 1);
        expect(ble.connectCalls, 1);
        expect(handshakesAfter, handshakesBefore + 1);
      },
    );

    test(
      'R5: explicit disconnect followed by probeAfterWake does not reconnect',
      () async {
        final ble = _StubBle();
        final c = makeController(ble);
        addTearDown(() async {
          c.dispose();
          await ble.close();
        });

        await c.disconnect();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        final scansBefore = ble.startScanCalls;

        await c.probeAfterWake(settleDelay: Duration.zero);
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(ble.startScanCalls, scansBefore);
        expect(c.phase, AppPhase.idle);
        expect(c.connected, isFalse);
      },
    );

    test(
      'R6: probeAfterWake while recording never drops the active BLE link',
      () async {
        final ble = _StubBle();
        final c = makeController(ble)..recording = true;
        addTearDown(() async {
          c.dispose();
          await ble.close();
        });

        await c.probeAfterWake(
          settleDelay: Duration.zero,
          probeTimeout: const Duration(milliseconds: 30),
        );

        expect(ble.dropCalls, 0);
        expect(c.recording, isTrue);
        expect(c.connected, isTrue);
        expect(ble.cmds.where((x) => x == '01/01'), isEmpty);
      },
    );

    test(
      'R8: back-to-back clean manual BLE downloads have no 3-second quiet delay',
      () async {
        final ble = _StubBle();
        final c = makeController(ble);
        addTearDown(() async {
          c.dispose();
          await ble.close();
        });

        wireHandshake(ble);
        expect(
          await c.establishEncryptSession(mtuWaitTimeout: Duration.zero),
          isTrue,
        );
        c.files = [
          OfflineFileEntry(fileId: 11, sizeBytes: 20),
          OfflineFileEntry(fileId: 12, sizeBytes: 20),
        ];

        await c.downloadFileOverBle(c.files[0]);
        final sw = Stopwatch()..start();
        await c.downloadFileOverBle(c.files[1]);
        sw.stop();

        expect(c.localPathFor(11), isNotNull);
        expect(c.localPathFor(12), isNotNull);
        expect(sw.elapsedMilliseconds, lessThan(1000));
      },
    );

    test(
      'R9: auto-transfer waits/relinks on stray slices; manual & Wi-Fi abort if quiet fails',
      () async {
        // Part A: auto-transfer does NOT immediately send 1A/07 while stray slices stream.
        final ble = _StubBle()..strayAge = const Duration(milliseconds: 1);
        final c = makeController(ble)
          ..autoRealtime = true
          ..streamQuietWindow = const Duration(milliseconds: 250)
          ..streamQuietRelinkAfter = const Duration(milliseconds: 60)
          ..streamQuietMaxWait = const Duration(seconds: 2)
          ..streamQuietPollInterval = const Duration(milliseconds: 10);
        addTearDown(() async {
          c.autoRealtime = false;
          c.dispose();
          await ble.close();
        });

        _Dev? activeDev;
        final devPair = DeviceCrypto.generateKeyPair();
        var sawDownloadBeforeRelink = false;
        ble.onWrite = (cmd, f) {
          if (cmd == '2E/01') {
            final appPub = Uint8List.fromList(f.sublist(9, 9 + 65));
            final shared = DeviceCrypto.computeSharedSecret(
              devPair.privateKey,
              appPub,
            )!;
            activeDev = _Dev(DeviceCrypto.deriveBindingKey(shared));
            scheduleMicrotask(
              () => ble.emit(
                _rx(0x2E, 0x01, payload: [...devPair.publicKey, ...shared]),
              ),
            );
          } else if (cmd == '1B/0E') {
            ble.emit(_fileList1B([21]));
          } else if (cmd == '1A/07') {
            if (ble.dropCalls == 0) sawDownloadBeforeRelink = true;
            final id = readU32Le(f, 13);
            ble.emit(DecodedPacket.fromBytes(activeDev!.head(id, 1)));
            ble.emit(DecodedPacket.fromBytes(activeDev!.slice(0)));
            ble.emit(_rx(0x1A, 0x0A));
          }
        };

        expect(
          await c.establishEncryptSession(mtuWaitTimeout: Duration.zero),
          isTrue,
        );
        await c.listFiles();
        await _until(() => c.localPathFor(21) != null);
        expect(sawDownloadBeforeRelink, isFalse);
        expect(ble.dropCalls, 1);

        // Part B: manual download & beginWifiExport abort cleanly when stream never quiets.
        c.autoRealtime = false;
        c.files = [OfflineFileEntry(fileId: 22, sizeBytes: 20)];
        ble.alwaysStray = true;
        c.streamQuietMaxWait = const Duration(milliseconds: 50);

        ble.cmds.clear();
        await c.downloadFileOverBle(c.files.single);
        expect(ble.cmds.where((x) => x == '1A/07'), isEmpty);
        expect(c.errorMessage, contains('仍在传输'));

        final ep = await c.beginWifiExport(files: c.files);
        expect(ep, isNull);
        expect(ble.cmds.where((x) => x == '1A/05'), isEmpty);
        expect(c.errorMessage, contains('仍在传输'));
      },
    );

    test(
      'probeDeviceHealth reconnects after threshold failures and wake probes offline bound device',
      () async {
        final ble = _StubBle();
        final controller = makeController(ble);
        addTearDown(() async {
          controller.dispose();
          await ble.close();
        });

        expect(
          await controller.probeDeviceHealth(
            reconnectAfterFailures: 2,
            timeout: const Duration(milliseconds: 30),
          ),
          isFalse,
        );
        expect(controller.connected, isTrue);
        expect(ble.dropCalls, 0);

        expect(
          await controller.probeDeviceHealth(
            reconnectAfterFailures: 2,
            timeout: const Duration(milliseconds: 30),
          ),
          isFalse,
        );
        expect(ble.dropCalls, 1);
        expect(controller.connected, isFalse);

        controller.phase = AppPhase.idle;
        final scansBefore = ble.startScanCalls;
        await controller.probeAfterWake(settleDelay: Duration.zero);
        await Future<void>.delayed(Duration.zero);
        expect(ble.startScanCalls, greaterThan(scansBefore));

        controller.setAppInBackground(true);
        expect(ble.backgroundScan, isTrue);
        controller.setAppInBackground(false);
        expect(ble.backgroundScan, isFalse);
      },
    );

    test(
      'real BleService.isLowMtu, waitForUsableMtu, and shouldDropOnHandshakeFailure govern ECDH failure handling',
      () async {
        // Low MTU (20B): real BleService.isLowMtu & shouldDropOnHandshakeFailure return true.
        final lowBle = _StubBle()..simulatedWriteLimit = 20;
        expect(lowBle.isLowMtu, isTrue);
        expect(lowBle.shouldDropOnHandshakeFailure, isTrue);

        final controller = makeController(lowBle);
        addTearDown(() async {
          controller.dispose();
          await lowBle.close();
        });

        final devPair = DeviceCrypto.generateKeyPair();
        lowBle.onWrite = (cmd, frame) {
          if (cmd == '2E/01') {
            scheduleMicrotask(() {
              lowBle.emit(
                _rx(
                  0x2E,
                  0x01,
                  payload: [...devPair.publicKey, ...List.filled(32, 0x11)],
                ),
              );
            });
          }
        };

        final okLow = await controller.establishEncryptSession(
          timeout: const Duration(milliseconds: 200),
          mtuWaitTimeout: Duration.zero,
        );
        expect(okLow, isFalse);
        expect(lowBle.dropCalls, 1);
        expect(controller.connected, isFalse);

        // Normal MTU (509B) on desktop: isLowMtu is false, does NOT drop on handshake failure.
        final normalBle = _StubBle()..simulatedWriteLimit = 509;
        expect(normalBle.isLowMtu, isFalse);
        expect(normalBle.shouldDropOnHandshakeFailure, Platform.isIOS);
        final normalCtrl = makeController(normalBle);
        addTearDown(() async {
          normalCtrl.dispose();
          await normalBle.close();
        });
        normalBle.onWrite = (cmd, frame) {
          if (cmd == '2E/01') {
            scheduleMicrotask(() {
              normalBle.emit(
                _rx(
                  0x2E,
                  0x01,
                  payload: [...devPair.publicKey, ...List.filled(32, 0x11)],
                ),
              );
            });
          }
        };
        final okNormal = await normalCtrl.establishEncryptSession(
          timeout: const Duration(milliseconds: 200),
          mtuWaitTimeout: Duration.zero,
        );
        expect(okNormal, isFalse);
        if (!Platform.isIOS) {
          expect(normalBle.dropCalls, 0);
          expect(normalCtrl.connected, isTrue);
        }

        // waitForUsableMtu returns as soon as currentWriteLimit rises above 20.
        final upgradingBle = _StubBle()..simulatedWriteLimit = 20;
        addTearDown(upgradingBle.close);
        Future<void>.delayed(
          const Duration(milliseconds: 60),
          () => upgradingBle.simulatedWriteLimit = 509,
        );
        final negotiated = await upgradingBle.waitForUsableMtu(
          timeout: const Duration(milliseconds: 500),
        );
        expect(negotiated, 509);
      },
    );

    testWidgets(
      'macOS focus switches do not trigger wake probe; iOS background resume does',
      (tester) async {
        final ble = _StubBle();
        ble.onWrite = (cmd, _) {
          if (cmd == '01/01') {
            // Answer device info immediately so no timeout timer remains pending.
            scheduleMicrotask(() => ble.emit(_rx(0x01, 0x01)));
          }
        };
        final controller = makeController(ble);
        addTearDown(() async {
          debugDefaultTargetPlatformOverride = null;
          controller.dispose();
          await ble.close();
        });

        await tester.pumpWidget(SoundcoreManagerApp(controller: controller));

        // On macOS, inactive/hidden/resumed (window focus switch) must NOT probe.
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        expect(ble.cmds.where((c) => c == '01/01'), isEmpty);

        // On iOS, inactive -> resumed (e.g. notification shade) must NOT probe.
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        expect(ble.cmds.where((c) => c == '01/01'), isEmpty);

        // On iOS, full background (inactive -> hidden -> paused) then resume DOES probe once.
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        expect(ble.cmds.where((c) => c == '01/01'), hasLength(1));

        // Clear the platform override before the test framework's invariant check.
        debugDefaultTargetPlatformOverride = null;
      },
    );
  });
}

Future<void> _until(bool Function() ready) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (!ready() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(ready(), isTrue, reason: 'Condition did not become ready in time');
}

DecodedPacket _fileList1B(List<int> ids) {
  final data = ByteData(2 + ids.length * 12)
    ..setUint16(0, ids.length, Endian.little);
  for (var i = 0; i < ids.length; i++) {
    data.setUint32(2 + i * 12, ids[i], Endian.little);
    data.setUint32(6 + i * 12, ids[i] + 1, Endian.little);
    data.setUint32(10 + i * 12, 20, Endian.little);
  }
  return _rx(0x1B, 0x0E, payload: data.buffer.asUint8List());
}

DecodedPacket _fileList1A(List<int> ids) {
  final data = ByteData(2 + ids.length * 8 + 8)
    ..setUint16(0, ids.length, Endian.little);
  for (var i = 0; i < ids.length; i++) {
    data.setUint32(2 + i * 8, ids[i], Endian.little);
    data.setUint32(6 + i * 8, 100, Endian.little);
  }
  return _rx(0x1A, 0x0E, payload: data.buffer.asUint8List());
}

class _StubBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _scans = StreamController<List<ScannedDevice>>.broadcast();
  final _conns = StreamController<bool>.broadcast();
  final _logs = StreamController<String>.broadcast();

  final cmds = <String>[];
  final frames = <Uint8List>[];
  int dropCalls = 0;
  int connectCalls = 0;
  int startScanCalls = 0;
  int? simulatedWriteLimit = 509;
  Duration? strayAge;
  bool alwaysStray = false;
  bool _connected = true;

  void Function(String cmd, Uint8List frame)? onWrite;

  void emit(DecodedPacket pkt) => _packets.add(pkt);

  @override
  Stream<DecodedPacket> get packets => _packets.stream;
  @override
  Stream<List<ScannedDevice>> get scanResults => _scans.stream;
  @override
  Stream<bool> get connectionState => _conns.stream;
  @override
  Stream<String> get logs => _logs.stream;
  @override
  bool get isConnected => _connected;

  // Override ONLY currentWriteLimit so BleService's real isLowMtu,
  // waitForUsableMtu, and shouldDropOnHandshakeFailure logic runs under test.
  @override
  int? get currentWriteLimit => _connected ? simulatedWriteLimit : null;

  @override
  Duration? straySliceAge({DateTime? now}) {
    if (alwaysStray) return const Duration(milliseconds: 1);
    return connectCalls > 0 ? null : strayAge;
  }

  @override
  Future<bool> isD3200ConnectedToSystem(String remoteId) async => false;

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    startScanCalls++;
  }

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> connect(
    String remoteId, {
    String? serviceUuidHint,
    int maxAttempts = 3,
  }) async {
    connectCalls++;
    _connected = true;
    _conns.add(true);
  }

  @override
  Future<void> disconnect() async {
    _connected = false;
    _conns.add(false);
  }

  @override
  Future<void> dropConnection() async {
    dropCalls++;
    _connected = false;
  }

  @override
  Future<void> writeCommand(List<int> frame) async {
    final bytes = Uint8List.fromList(frame);
    final cmd =
        '${bytes[5].toRadixString(16).padLeft(2, '0').toUpperCase()}/'
        '${bytes[6].toRadixString(16).padLeft(2, '0').toUpperCase()}';
    cmds.add(cmd);
    frames.add(bytes);
    onWrite?.call(cmd, bytes);
  }

  Future<void> close() async {
    await _packets.close();
    await _scans.close();
    await _conns.close();
    await _logs.close();
  }
}
