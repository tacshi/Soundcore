import 'package:anker_recorder/state/local_deletion_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('encode/decode round-trips file ids sorted', () {
    final encoded = LocalDeletionStore.encode({103, 101, 102});
    expect(encoded['fileIds'], [101, 102, 103]);
    expect(LocalDeletionStore.decode(encoded), {101, 102, 103});
  });

  test('decode tolerates malformed payloads', () {
    expect(LocalDeletionStore.decode(null), isEmpty);
    expect(LocalDeletionStore.decode('nope'), isEmpty);
    expect(LocalDeletionStore.decode({'fileIds': 'nope'}), isEmpty);
    expect(
      LocalDeletionStore.decode({
        'fileIds': [1, '2', null, 'x', 3.5],
      }),
      {1, 2},
    );
  });
}
