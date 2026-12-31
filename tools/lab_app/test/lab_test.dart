import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos_lab/lab_android.dart';
import 'package:mnemos_lab/lab_screen.dart';
import 'package:mnemos_lab/lab_session.dart';
import 'package:mnemos_lab/lab_stream.dart';
import 'package:sodium/sodium_sumo.dart';

void main() {
  test('Lab arguments', () {
    final a = LabArgs([
      '--lab',
      '--lab-run=3,4',
      '--lab-param=count=500',
      '--lab-param=x=a=b',
      '--lab-exit',
    ]);
    expect(a.open, isTrue);
    expect(a.run, ['3', '4']);
    expect(a.params, {'count': '500', 'x': 'a=b'});
    expect(a.exit, isTrue);
    expect(LabArgs(['--other']).open, isFalse);
  });

  test('the Android intent starts only checks without Telegram', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(labChannel, null));
    Future<List<String>> args(String intent) {
      messenger.setMockMethodCallHandler(labChannel, (_) async => intent);
      return androidLabArgs();
    }

    // As tools/lab/container_memory.sh starts it.
    const mem = '--lab-run=mem --lab-param=parallel=2 --lab-exit';
    expect(await args(mem), mem.split(' '));
    expect(await args('--lab-run=mem,3 --lab-exit'), ['--lab-exit']);
  });

  test('FLOOD_WAIT parsing', () {
    expect(
      LabSession.floodSeconds(429, 'Too Many Requests: retry after 13'),
      13,
    );
    expect(LabSession.floodSeconds(400, 'retry after 13'), isNull);
  });

  group('temporary STREAM (CRYPTO_SPEC.md 5.1-5.3)', () {
    late SodiumSumo sodium;
    setUpAll(() async => sodium = await SodiumSumoInit.init());

    test('round trip, key commitment, tampering', () {
      final s = LabStream(sodium, sodium.crypto.kdf.keygen());
      final header = s.header(
        objectId: sodium.randombytes.buf(16),
        noncePrefix: sodium.randombytes.buf(16),
      );
      expect(header.length, 96);
      expect(String.fromCharCodes(header.sublist(0, 8)), 'MNEMOS\u0000O');
      expect(s.checkCommit(header), isTrue);
      final other = LabStream(sodium, sodium.crypto.kdf.keygen());
      expect(other.checkCommit(header), isFalse); // CRYPTO-5.3-a

      final plain = Uint8List.fromList(List.generate(1000, (i) => i % 251));
      final sealed = s.encryptChunk(header, 7, true, plain);
      expect(sealed.length, plain.length + LabStream.tagSize);
      expect(s.decryptChunk(header, 7, true, sealed), plain);
      // Wrong index, wrong is_final and a flipped bit are rejected.
      expect(() => s.decryptChunk(header, 6, true, sealed), throwsA(anything));
      expect(() => s.decryptChunk(header, 7, false, sealed), throwsA(anything));
      final bad = Uint8List.fromList(sealed)..[3] ^= 1;
      expect(() => s.decryptChunk(header, 7, true, bad), throwsA(anything));
    });

    test('segment layout', () {
      expect(LabStream.chunkCount(0), 1);
      expect(LabStream.chunkCount(LabStream.chunkSize), 1);
      expect(LabStream.chunkCount(LabStream.chunkSize + 1), 2);
      expect(LabStream.chunkOffset(2), 96 + 2 * 1048592);
    });
  });
}
