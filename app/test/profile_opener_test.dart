// The real `openStrict` (app/lib/src/core/profile_opener.dart; stage 3
// review, V13) over an in-memory channel: the strict profile's keys.bin is
// read from the channel and opened with the storage password or the
// recovery key's words (CRYPTO_SPEC.md 10, requirements 8.5).
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/core/profile_opener.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart';

late CryptoPrimitives crypto;

KeysService fastKeys() => KeysService(
  crypto,
  opsLimit: KeysFormat.minOpsLimit,
  memLimitKiB: KeysFormat.minMemLimitKiB,
);

Uint8List pw(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  const password = 'correct horse battery staple';
  late InMemoryChannelBackend channel;
  late OpenedStorage created;
  late List<String> words;
  late ProfileRecord record;

  setUp(() async {
    channel = InMemoryChannelBackend();
    created = await createStorage(
      crypto: crypto,
      channel: channel,
      password: pw(password),
      keysService: fastKeys(),
    );
    words = created.recoveryKey!.toWords();
    created.recoveryKey!.dispose();
    created.keys.dispose();
    record = ProfileRecord(
      id: 'p-0000000a',
      name: 'Строгий',
      chatId: channel.chatId,
      storageId: created.storageId,
      deviceId: crypto.randomBytes(16),
      strict: true,
    );
  });

  test('the storage password opens the profile\'s own storage', () async {
    final o = await openStrict(
      crypto,
      channel,
      record,
      StrictSecret.password(pw(password)),
      keysService: fastKeys(),
    );
    expect(hexOf(o.storageId), hexOf(record.storageId));
    expect(hexOf(o.keysHash), hexOf(created.keysHash));
    o.keys.dispose();
  });

  test('the recovery key\'s words open it too', () async {
    final o = await openStrict(
      crypto,
      channel,
      record,
      StrictSecret.words(List.of(words)),
      keysService: fastKeys(),
    );
    expect(hexOf(o.storageId), hexOf(record.storageId));
    o.keys.dispose();
  });

  test('a wrong password is WrongPasswordException', () async {
    await expectLater(
      openStrict(
        crypto,
        channel,
        record,
        StrictSecret.password(pw('not the storage password')),
        keysService: fastKeys(),
      ),
      throwsA(isA<WrongPasswordException>()),
    );
  });

  test('words that are not a recovery key, or another key, are '
      'WrongRecoveryKeyException', () async {
    for (final bad in [
      ['слово', 'не', 'из', 'словаря'],
      List.of(words.reversed),
    ]) {
      await expectLater(
        openStrict(
          crypto,
          channel,
          record,
          StrictSecret.words(bad),
          keysService: fastKeys(),
        ),
        throwsA(isA<WrongRecoveryKeyException>()),
        reason: bad.first,
      );
    }
  });

  test('another storage in the channel is refused', () async {
    final other = ProfileRecord(
      id: record.id,
      name: record.name,
      chatId: record.chatId,
      storageId: crypto.randomBytes(16),
      deviceId: record.deviceId,
      strict: true,
    );
    await expectLater(
      openStrict(
        crypto,
        channel,
        other,
        StrictSecret.password(pw(password)),
        keysService: fastKeys(),
      ),
      throwsA(isA<StateError>()),
    );
  });

  test('V13 (review of PR 68, 6): the key ring of another storage is '
      'released; the secret is wiped by wipe()', () async {
    final other = ProfileRecord(
      id: record.id,
      name: record.name,
      chatId: record.chatId,
      storageId: crypto.randomBytes(16),
      deviceId: record.deviceId,
      strict: true,
    );
    OpenedStorage? seen;
    final secret = StrictSecret.password(pw(password));
    await expectLater(
      openStrict(
        crypto,
        channel,
        other,
        secret,
        keysService: fastKeys(),
        open:
            ({
              required crypto,
              required channel,
              password,
              recoveryKey,
              keysService,
            }) async => seen = await openStorage(
              crypto: crypto,
              channel: channel,
              password: password,
              recoveryKey: recoveryKey,
              keysService: keysService,
            ),
      ),
      throwsA(isA<StateError>()),
    );
    expect(
      () => seen!.keys.master(seen!.keys.currentVersion),
      throwsA(isA<CryptoUsageError>()),
      reason: 'released',
    );
    secret.wipe();
    expect(secret.password, everyElement(0));
    final words = StrictSecret.words(['abandon', 'ability']);
    words.wipe();
    expect(words.words, everyElement(''));
  });
}
