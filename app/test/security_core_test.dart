// The security screens over the real core (requirements 8.5 «Экраны
// безопасности профиля»; CRYPTO-4.4-b, CRYPTO-4.4-c, CRYPTO-4.5): what
// ProfileKeyChanges and runKeyChange give the screens, with an in-memory
// channel.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/security/key_changes.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:sqlite3/sqlite3.dart';

late CryptoPrimitives crypto;

KeysService fastKeys() => KeysService(
  crypto,
  opsLimit: KeysFormat.minOpsLimit,
  memLimitKiB: KeysFormat.minMemLimitKiB,
);

Uint8List pw(String s) => Uint8List.fromList(utf8.encode(s));

/// Documents sent once [armed] cannot be downloaded: the read back of a
/// new `keys.bin` fails after its `keys.update` / `keys.rotate`.
final class _ReadBackFails extends InMemoryChannelBackend {
  bool armed = false;
  final _sent = <int>{};

  @override
  Future<SentMessage> sendDocumentMessage(
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) async {
    final m = await super.sendDocumentMessage(
      fileName,
      bytes,
      caption: caption,
    );
    if (armed) _sent.add(m.id);
    return m;
  }

  @override
  Future<Uint8List> downloadDocument(int msgId) async {
    if (_sent.contains(msgId)) throw const ChannelNotFound('read back');
    return super.downloadDocument(msgId);
  }
}

void main() {
  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  late _ReadBackFails channel;
  late CoreHost host;
  final dbs = <Database>[];
  final files = <String, MemorySource>{};

  setUp(() {
    channel = _ReadBackFails();
    host = CoreHost(crypto: crypto, sleep: (_) async {});
  });

  tearDown(() async {
    await host.dispose();
    for (final d in dbs) {
      d.close();
    }
    dbs.clear();
  });

  Future<Profile> open() async {
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      password: pw('correct horse battery staple'),
      keysService: fastKeys(),
    );
    s.recoveryKey?.dispose();
    final db = sqlite3.openInMemory();
    dbs.add(db);
    final p = await host.openProfile(
      ProfileConfig(
        id: 'p1',
        db: db,
        sqlite: sqlite3,
        backend: channel,
        keys: s.keys,
        storageId: s.storageId,
        deviceId: crypto.randomBytes(16),
        deviceName: 'test',
        sources: (k) => files[k],
        sinks: (k, {required resumeAt}) async => MemorySink(),
        batchDelay: Duration.zero,
        loginKeys: AcceptedKeys(
          hash: s.keysHash,
          keyVersion: s.keys.currentVersion,
        ),
      ),
    );
    await p.flush();
    return p;
  }

  /// The pinned keys.bin of the channel opens with [password].
  Future<bool> opensWith(String password) async {
    final pinned = channel.pinned.toList();
    for (final id in pinned) {
      try {
        // The pinned notice is text, not a document.
        final bytes = await channel.downloadDocument(id);
        fastKeys()
            .openWithPassword(KeysFile.parse(bytes), pw(password))
            .dispose();
        return true;
      } on Object {
        continue;
      }
    }
    return false;
  }

  test('CRYPTO-4.4-b: the password changes; the channel opens with the new '
      'one only', () async {
    final keys = ProfileKeyChanges(await open());
    final (o, r) = await runKeyChange(
      keys,
      () => keys.changePassword(pw('a brand new long password')),
    );
    expect(o, KeyChangeOutcome.done);
    expect(outcomeOf(r!), KeyChangeOutcome.done);
    expect(await opensWith('a brand new long password'), isTrue);
    expect(await opensWith('correct horse battery staple'), isFalse);
  });

  test('stage 3 review, minor 13, INVARIANTS #7, CRYPTO-4.5-h, '
      'CRYPTO-10-b: a strict profile never starts a rotation, so no MK of it '
      'is ever kept in its database (rot_mk)', () async {
    final keys = ProfileKeyChanges(await open(), strict: true);
    final v = keys.keyVersion;
    await expectLater(
      keys.rotate(pw('a brand new long password for it')),
      throwsStateError,
    );
    expect(keys.rotationPending, isFalse);
    expect(keys.keyVersion, v);
  });

  test('review of #100: a weak new password is refused by ProfileKeyChanges '
      'before the core (CRYPTO-4.1-c, CRYPTO-4.1-d): «failed», nothing '
      'changes, for the password change and for the rotation', () async {
    final keys = ProfileKeyChanges(await open());
    for (final weak in [
      'aaaaaaaaaaaa',
      'пароль123456',
      'short',
      '\ufeffabcdefghij', // 10 + BOM: still too short
    ]) {
      final (o, r) = await runKeyChange(
        keys,
        () => keys.changePassword(pw(weak)),
      );
      expect(o, KeyChangeOutcome.failed, reason: weak);
      expect(r, isNull);
      final (o2, r2) = await runKeyChange(keys, () => keys.rotate(pw(weak)));
      expect(o2, KeyChangeOutcome.failed, reason: weak);
      expect(r2, isNull);
    }
    final (o, _) = await runKeyChange(
      keys,
      () => keys.changePassword(Uint8List.fromList([0xff, 0xfe, 0x41])),
    );
    expect(o, KeyChangeOutcome.failed, reason: 'not UTF-8');
    expect(keys.rotationPending, isFalse);
    expect(keys.rotationStatus().rotated, isFalse);
    expect(await opensWith('correct horse battery staple'), isTrue);
    expect(await opensWith('aaaaaaaaaaaa'), isFalse);
  });

  test('CRYPTO-4.4-c: a new recovery key opens the storage', () async {
    final keys = ProfileKeyChanges(await open());
    final (o, r) = await runKeyChange(keys, keys.newRecoveryKey);
    expect(o, KeyChangeOutcome.done);
    final (result, key) = r!;
    expect(outcomeOf(result), KeyChangeOutcome.done);
    final words = key.toWords();
    key.dispose();
    expect(words, hasLength(24));
    final again = RecoveryKey.fromWords(crypto, words);
    var opened = false;
    for (final id in channel.pinned.toList()) {
      try {
        fastKeys()
            .openWithRecoveryKey(
              KeysFile.parse(await channel.downloadDocument(id)),
              again,
            )
            .dispose();
        opened = true;
      } on Object {
        // another pinned file
      }
    }
    again.dispose();
    expect(opened, isTrue);
  });

  test('CRYPTO-4.5: a rotation wins, re-encrypts step by step to the end; '
      'the status counts it', () async {
    final p = await open();
    for (var i = 0; i < 3; i++) {
      files['f$i'] = MemorySource(Uint8List.fromList(List.filled(900 + i, i)));
      p.putFile('f$i', 'Документы/f$i.bin');
    }
    expect(await p.runTransfers(), 3);
    final keys = ProfileKeyChanges(p);
    expect(keys.rotationStatus().rotated, isFalse);
    final (o, r) = await runKeyChange(
      keys,
      () => keys.rotate(pw('another good password')),
    );
    expect(o, KeyChangeOutcome.done);
    expect(r!.won, isTrue);
    expect(r.verified, isTrue);
    r.recoveryKey?.dispose();
    final before = keys.rotationStatus();
    expect(before.rotated, isTrue);
    expect(before.total, 3);
    expect(before.remaining, 3);
    expect(before.lastReencryptDate, isNull);
    var guard = 0;
    while (!keys.rotationStatus().reencrypted && guard++ < 50) {
      expect(await keys.reencrypt(limit: 1), 1);
    }
    final after = keys.rotationStatus();
    expect(after.reencrypted, isTrue);
    expect(after.total - after.remaining - after.skipped.length, 3);
    expect(after.complete, isFalse, reason: 'old copies wait 30 days');
    // The date of the last `object.reencrypt` (CRYPTO_SPEC.md 4.5, item 6).
    expect(after.lastReencryptDate, isNotNull);
  });

  test('a restricted account: nothing is started, «ожидание»', () async {
    final p = await open();
    channel.restrict(RestrictionKind.spam);
    p.mkdirs('x');
    await expectLater(p.flush(), throwsA(isA<AccountRestricted>()));
    final keys = ProfileKeyChanges(p);
    expect(keys.accountStatus, isNot(AccountStatus.ok));
    var called = false;
    final (o, r) = await runKeyChange(keys, () async {
      called = true;
      return keys.changePassword(pw('a brand new long password'));
    });
    expect((o, r, called), (KeyChangeOutcome.restricted, null, false));
  });

  // CRYPTO-4.2-c: the optional check of all 24 words against wrap_rk.
  test('the current password and recovery key are checked against the '
      'channel; nothing changes', () async {
    final keys = ProfileKeyChanges(await open());
    final other = RecoveryKey.generate(crypto);
    final words = other.toWords();
    other.dispose();
    expect(
      await keys.checkPassword(pw('correct horse battery staple')),
      isTrue,
    );
    expect(await keys.checkPassword(pw('wrong')), isFalse);
    // A recovery key, but not this storage's.
    expect(await keys.checkRecoveryKey(words), isFalse);
    expect(await keys.checkRecoveryKey(['abandon']), isFalse);
    expect(await keys.checkRecoveryKey(List.filled(24, 'nonword')), isFalse);
    final (_, r) = await runKeyChange(keys, keys.newRecoveryKey);
    final (_, key) = r!;
    final mine = key.toWords();
    key.dispose();
    expect(await keys.checkRecoveryKey(mine), isTrue);
    expect(ProfileKeyChanges(keys.profile), keys, reason: 'same profile');
  });

  test('CRYPTO-4.4-a: the new recovery key is returned even if the read '
      'back fails after `keys.update`; the old copies stay', () async {
    final keys = ProfileKeyChanges(await open());
    final pinnedBefore = channel.pinned.length;
    channel.armed = true;
    final (o, r) = await runKeyChange(keys, keys.newRecoveryKey);
    expect(o, KeyChangeOutcome.done);
    final (result, key) = r!;
    expect(result, KeysUpdateResult.pending);
    final words = key.toWords();
    key.dispose();
    expect(words, hasLength(24));
    expect(channel.pinned.length, greaterThan(pinnedBefore));
    channel.armed = false;
  });

  test('CRYPTO-4.5: a won rotation not read back still gives its key '
      '(verified: false)', () async {
    final keys = ProfileKeyChanges(await open());
    channel.armed = true;
    final (o, r) = await runKeyChange(
      keys,
      () => keys.rotate(pw('another good password')),
    );
    expect(o, KeyChangeOutcome.done);
    expect(r!.won, isTrue);
    expect(r.verified, isFalse);
    expect(r.recoveryKey, isNotNull);
    r.recoveryKey!.dispose();
  });
}
