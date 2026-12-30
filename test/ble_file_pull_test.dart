import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'completed BLE export preserves only highlight flags as milliseconds',
    () async {
      final dev = _EncryptedDevice();
      final packets = StreamController<DecodedPacket>();
      addTearDown(packets.close);
      final file = OfflineFileEntry(fileId: 1700000010, sizeBytes: 14640);
      final pull = BleFilePull(
        packets: packets.stream,
        write: (_) async {
          packets.add(dev.headPacket(file.fileId, 732 * 166));
          for (var i = 0; i < 732; i++) {
            final flags = switch (i) {
              0 => 2,
              460 => 1,
              731 => 4,
              _ => 0,
            };
            packets.add(dev.slicePacket(i, flags: flags));
          }
          packets.add(_packet(RxCmd.fileDoneId, Uint8List(10)));
        },
        crypto: dev.clientCrypto(),
      );
      final path = await pull.pullFile(file);
      final audio = File(path);
      final highlights = File(
        '${audio.parent.path}/${file.fileId}.highlights.json',
      );
      addTearDown(() async {
        await audio.delete();
        if (await highlights.exists()) await highlights.delete();
      });
      expect(await audio.length(), 732 * 160);
      expect(jsonDecode(await highlights.readAsString()), [9200]);
    },
  );

  test('active BLE transfer can outlive the inactivity timeout', () async {
    final dev = _EncryptedDevice();
    final packets = StreamController<DecodedPacket>();
    final scheduledPackets = <Future<void>>[];
    final file = OfflineFileEntry(
      fileId: 1700000011,
      sizeBytes: 80, // 4 frames
    );
    final pull = BleFilePull(
      packets: packets.stream,
      write: (_) async {
        packets.add(dev.headPacket(file.fileId, 4 * 166));
        for (var i = 0; i < 4; i++) {
          scheduledPackets.add(
            Future<void>.delayed(Duration(milliseconds: 25 * (i + 1)), () {
              packets.add(dev.slicePacket(i));
            }),
          );
        }
      },
      crypto: dev.clientCrypto(),
    );

    final path = await pull.pullFile(
      file,
      timeout: const Duration(milliseconds: 50),
    );
    addTearDown(() async {
      await Future.wait(scheduledPackets);
      await packets.close();
      final output = File(path);
      if (await output.exists()) await output.delete();
    });

    expect(await File(path).length(), 640);
  });

  test(
    'list size is converted to payload bytes when head omits file size',
    () async {
      final dev = _EncryptedDevice();
      final packets = StreamController<DecodedPacket>();
      final scheduled = <Future<void>>[];
      final file = OfflineFileEntry(fileId: 1700000001, sizeBytes: 160);
      final pull = BleFilePull(
        packets: packets.stream,
        write: (_) async {
          packets.add(dev.headPacket(file.fileId, 0));
          for (var i = 0; i < 8; i++) {
            scheduled.add(
              Future<void>.delayed(Duration(milliseconds: 10 * (i + 1)), () {
                packets.add(dev.slicePacket(i));
              }),
            );
          }
          scheduled.add(
            Future<void>.delayed(const Duration(milliseconds: 120), () {
              packets.add(_packet(RxCmd.fileDoneId, Uint8List(10)));
            }),
          );
        },
        crypto: dev.clientCrypto(),
      );

      final path = await pull.pullFile(file);
      addTearDown(() async {
        await Future.wait(scheduled);
        await packets.close();
        final output = File(path);
        if (await output.exists()) await output.delete();
      });

      expect(await File(path).length(), 8 * 160);
    },
  );

  test('head size is converted from transport to payload bytes', () async {
    final dev = _EncryptedDevice();
    final packets = StreamController<DecodedPacket>();
    final scheduled = <Future<void>>[];
    // The list deliberately reports fewer frames than the head.
    final file = OfflineFileEntry(fileId: 1700000002, sizeBytes: 20);
    final pull = BleFilePull(
      packets: packets.stream,
      write: (_) async {
        packets.add(dev.headPacket(file.fileId, 4 * 166));
        for (var i = 0; i < 4; i++) {
          scheduled.add(
            Future<void>.delayed(Duration(milliseconds: 10 * (i + 1)), () {
              packets.add(dev.slicePacket(i));
            }),
          );
        }
      },
      crypto: dev.clientCrypto(),
    );

    final path = await pull.pullFile(
      file,
      timeout: const Duration(milliseconds: 200),
    );
    addTearDown(() async {
      await Future.wait(scheduled);
      await packets.close();
      final output = File(path);
      if (await output.exists()) await output.delete();
    });

    expect(await File(path).length(), 4 * 160);
  });

  test('a head for another file is rejected', () async {
    final dev = _EncryptedDevice();
    final packets = StreamController<DecodedPacket>();
    final file = OfflineFileEntry(fileId: 1700000003, sizeBytes: 20);
    final pull = BleFilePull(
      packets: packets.stream,
      write: (_) async {
        packets.add(dev.headPacket(1700000099, 166));
        packets.add(dev.slicePacket(0));
        packets.add(_packet(RxCmd.fileDoneId, Uint8List(10)));
      },
      crypto: dev.clientCrypto(),
    );
    addTearDown(packets.close);

    await expectLater(pull.pullFile(file), throwsStateError);
  });

  test('file list values map to frames, duration, and payload', () {
    final entry = OfflineFileEntry(fileId: 1, sizeBytes: 1032580);
    expect(entry.frameCount, 51629);
    expect(entry.durationMs, 1032580);
    expect(entry.payloadBytes, 51629 * 160);
    expect(OfflineFileEntry.payloadBytesForHeadSize(8570414), 51629 * 160);
  });
}

class _EncryptedDevice {
  final sessionKey = Uint8List.fromList(List.generate(32, (i) => 210 - i));
  final nonce = Uint8List.fromList(List.generate(16, (i) => i + 1));
  final sessionNonce = Uint8List.fromList(List.generate(16, (i) => 80 + i));
  final fileKey = Uint8List.fromList(List.generate(32, (i) => (5 * i) & 0xFF));

  DeviceCrypto clientCrypto() => DeviceCrypto()..sessionKey = sessionKey;

  DecodedPacket headPacket(int fileId, int headSize) {
    final plain = Uint8List.fromList([
      ...utf8.encode(DeviceCrypto.fileKeyMagic),
      ...fileKey,
    ]);
    final enc = DeviceCrypto.aesCtrDecrypt(
      data: plain,
      key: sessionKey,
      iv: sessionNonce,
    )!;
    final raw = Uint8List(97);
    raw.setRange(9, 13, u32Le(fileId));
    raw.setRange(13, 17, u32Le(headSize));
    raw.setRange(17, 33, nonce);
    raw.setRange(33, 79, enc);
    raw.setRange(79, 95, sessionNonce);
    return _packet(RxCmd.fileHeadId, raw);
  }

  DecodedPacket slicePacket(int sequence, {int flags = 0}) {
    final plain = Uint8List(160)
      ..fillRange(1, 160, (sequence + 1) & 0xFF)
      ..[0] = 0xBC;
    final enc = AesCtrStreamDecrypt(
      fileKey: fileKey,
      nonce: nonce,
    ).decryptChunk(plain, sequence)!;
    final raw = Uint8List(175);
    raw.setRange(9, 13, u32Le(sequence));
    raw[13] = flags & 0xFF;
    raw.setRange(14, 174, enc);
    return _packet(RxCmd.fileSliceId, raw);
  }
}

DecodedPacket _packet(int commandId, Uint8List raw) {
  return DecodedPacket(
    raw: raw,
    statusByte: 1,
    cmdType: RxCmd.transportType,
    cmdId: commandId,
    payload: Uint8List(0),
  );
}
