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

void main() {
  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  late InMemoryChannelBackend channel;
  late CoreHost host;
  final dbs = <Database>[];

  setUp(() {
    channel = InMemoryChannelBackend();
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
        sources: (_) => null,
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
      p.mkdirs('d$i');
    }
    await p.flush();
    final keys = ProfileKeyChanges(p);
    final (o, r) = await runKeyChange(
      keys,
      () => keys.rotate(pw('another good password')),
    );
    expect(o, KeyChangeOutcome.done);
    expect(r!.won, isTrue);
    r.recoveryKey?.dispose();
    var guard = 0;
    while (!keys.rotationStatus().reencrypted && guard++ < 50) {
      await keys.reencrypt(limit: 1);
    }
    expect(keys.rotationStatus().reencrypted, isTrue);
    expect(keys.rotationStatus().remaining, 0);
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
}
