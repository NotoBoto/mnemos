import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

/// CRYPTO-4.3-g, CRYPTO-4.1-f: what a device without MK can tell about the
/// storage password, and that a planted copy cannot hide the password field.
void main() {
  setUpAll(initCrypto);

  test('CRYPTO-4.3-g no keys.bin: none', () async {
    final channel = InMemoryChannelBackend(random: null);
    expect(
      await storagePasswordState(channel: channel),
      StoragePasswordState.none,
    );
  });

  test('CRYPTO-4.1-f a storage without a password: unset', () async {
    final channel = InMemoryChannelBackend(random: null);
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      prepared: prepareStorage(crypto: crypto, keysService: fastKeys()),
    );
    addTearDown(s.keys.dispose);
    s.recoveryKey?.dispose();
    expect(
      await storagePasswordState(channel: channel, storageId: s.storageId),
      StoragePasswordState.unset,
    );
  });

  test('CRYPTO-4.3-g one copy with a password is enough: set', () async {
    final channel = InMemoryChannelBackend(random: null);
    final svc = fastKeys();
    final prepared = prepareStorage(crypto: crypto, keysService: svc);
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      prepared: prepared,
    );
    addTearDown(s.keys.dispose);
    s.recoveryKey?.dispose();
    // The first device sets a password: a second copy without pw_unset.
    final next = svc.changePassword(prepared.keysFile, s.keys, pw('pass'));
    await channel.sendDocumentMessage(keysFileName, next.encode());
    expect(
      await storagePasswordState(channel: channel, storageId: s.storageId),
      StoragePasswordState.set,
    );
  });

  test('CRYPTO-4.3-g copies of another storage are ignored', () async {
    final channel = InMemoryChannelBackend(random: null);
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      prepared: prepareStorage(crypto: crypto, keysService: fastKeys()),
    );
    addTearDown(s.keys.dispose);
    s.recoveryKey?.dispose();
    final other = fastKeys().create(pw('other storage'));
    addTearDown(other.keyRing.dispose);
    addTearDown(other.recoveryKey.dispose);
    await channel.sendDocumentMessage(keysFileName, other.keysFile.encode());
    expect(
      await storagePasswordState(channel: channel, storageId: s.storageId),
      StoragePasswordState.unset,
    );
  });

  test('CRYPTO_SPEC.md 10: an empty storage without a password is told by '
      'its storage_id; a journal record, a file or a copy with a password '
      'is not empty', () async {
    final channel = InMemoryChannelBackend(random: null);
    final svc = fastKeys();
    final prepared = prepareStorage(crypto: crypto, keysService: svc);
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      prepared: prepared,
    );
    addTearDown(s.keys.dispose);
    s.recoveryKey?.dispose();
    await channel.sendText('a post of the user');
    expect(
      hexOf((await emptyStorageWithoutPassword(channel))!),
      hexOf(s.storageId),
    );
    final withFile = InMemoryChannelBackend(random: null);
    final s2 = await createStorage(
      crypto: crypto,
      channel: withFile,
      prepared: prepareStorage(crypto: crypto, keysService: svc),
    );
    addTearDown(s2.keys.dispose);
    s2.recoveryKey?.dispose();
    await withFile.sendDocumentMessage('0001.mnm', Uint8List(10));
    expect(await emptyStorageWithoutPassword(withFile), isNull);
    final next = svc.changePassword(prepared.keysFile, s.keys, pw('pass'));
    await channel.sendDocumentMessage(keysFileName, next.encode());
    expect(await emptyStorageWithoutPassword(channel), isNull);
    expect(
      await emptyStorageWithoutPassword(InMemoryChannelBackend(random: null)),
      isNull,
    );
  });
}
