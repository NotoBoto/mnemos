// Recovery drill of a storage made without a password (plan/README.md,
// step 4 item 3; CRYPTO_SPEC.md 4.1-f, 4.2-e, 4.3-g and 10): the path of
// the first run (prepareStorage, MK on the device, then createStorage),
// a restart from the local data and the OS key store, the loss of the
// device, «Защитить» (Profile.changePassword) and «Новый ключ
// восстановления» (Profile.newRecoveryKey), then restores from the channel
// alone by password and by the recovery key. The channel is the in-memory
// backend; a live drill on the Telegram test servers is separate
// (docs/LIVE_TESTS.md).
//
// Every file is several 1 MiB chunks at most: a second part starts after
// 1984 MiB (large_object_test.dart and transfer_large_test.dart, tag
// `large`, cover it).
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

/// The OS key store of the app (app/lib/src/core/profile_keys.dart,
/// saveMasters and loadMasters): MK bytes by version and the current one.
final class FakeKeyStore {
  final Map<String, Uint8List> vault = {};

  void saveMasters(String profile, KeyRing ring) {
    final versions = ring.versions.toList()..sort();
    for (final v in versions) {
      vault['$profile.mk.$v'] = ring.master(v).extractBytes();
    }
    vault['$profile.mk.current'] = Uint8List.fromList(
      utf8.encode('${ring.currentVersion}'),
    );
  }

  KeyRing? loadMasters(String profile) {
    final cur = vault['$profile.mk.current'];
    if (cur == null) return null;
    final current = int.parse(utf8.decode(cur));
    final ring = KeyRing(crypto, currentVersion: current);
    for (var v = 1; v <= current; v++) {
      final b = vault['$profile.mk.$v'];
      if (b == null) continue;
      ring.addMaster(v, crypto.sodium.secureCopy(Uint8List.fromList(b)));
    }
    return ring;
  }

  /// The device is lost: nothing of the key store stays.
  void wipe() {
    for (final b in vault.values) {
      b.fillRange(0, b.length, 0);
    }
    vault.clear();
  }
}

const both = KeysFormat.flagPwUnset | KeysFormat.flagRkUnseen;

void main() {
  setUpAll(initCrypto);

  /// The channel as the latest client of the account sees it: a restart
  /// or a lost device closes the client, [next] opens a new one.
  late InMemoryChannelBackend channel;
  late CoreHost host;
  late FakeKeyStore store;
  late Map<String, LocalSource> files;
  late Map<String, MemorySink> sinks;
  final dbs = <Database>[];
  StreamSubscription<HostEvent>? sub;

  setUp(() {
    channel = InMemoryChannelBackend(random: null);
    final nowMs = channel.clock * 1000;
    host = CoreHost(crypto: crypto, nowMs: () => nowMs, sleep: (_) async {});
    store = FakeKeyStore();
    files = {};
    sinks = {};
    sub = host.events.listen((_) {});
  });

  tearDown(() async {
    await sub?.cancel();
    await host.dispose();
    for (final d in dbs) {
      d.close();
    }
    dbs.clear();
  });

  InMemoryChannelBackend next() => channel = channel.reopen();

  Database newDb() {
    final db = sqlite3.openInMemory();
    dbs.add(db);
    return db;
  }

  /// A device of the app: the profile record (db, device id, login keys)
  /// that survives a restart.
  Future<Profile> open(
    String id, {
    required KeyRing ring,
    required Uint8List storageId,
    required Database db,
    required Uint8List deviceId,
    required ChannelBackend on,
    AcceptedKeys? loginKeys,
  }) => host.openProfile(
    ProfileConfig(
      id: id,
      db: db,
      sqlite: sqlite3,
      backend: on,
      keys: ring,
      storageId: storageId,
      deviceId: deviceId,
      deviceName: id,
      sources: (k) => files[k],
      sinks: (k, {required resumeAt}) async =>
          sinks.putIfAbsent(k, MemorySink.new),
      batchDelay: Duration.zero,
      channelRef: 1,
      loginKeys: loginKeys,
    ),
  );

  AcceptedKeys loginOf(OpenedStorage s) => AcceptedKeys(
    hash: s.keysHash,
    keyVersion: s.keys.currentVersion,
    flags: s.flags,
  );

  Future<void> upload(Profile p, String path, Uint8List data) async {
    final key = 'src:$path';
    files[key] = MemorySource(data);
    p.putFile(key, path);
    expect(await p.runTransfers(), 1, reason: path);
  }

  Future<Uint8List> fetch(Profile p, String path) async {
    final key = 'out:${p.id}:$path';
    sinks.remove(key);
    p.download(path, key);
    await p.runTransfers();
    return Uint8List.fromList(sinks[key]!.bytes);
  }

  String hashOf(Uint8List b) => hexOf(crypto.blake2b(b));

  /// Every file downloads from [p] with its recorded BLAKE2b-256 hash and
  /// size.
  Future<void> sameFiles(Profile p, Map<String, Uint8List> content) async {
    for (final e in content.entries) {
      final n = p.stat(e.key);
      expect(n, isNotNull, reason: e.key);
      expect(n!.size, e.value.length, reason: e.key);
      expect(hashOf(await fetch(p, e.key)), hashOf(e.value), reason: e.key);
    }
  }

  /// `flags` of every `keys.bin` pinned in [on] (CRYPTO-4.3-g).
  Future<List<int>> pinnedFlags(ChannelBackend on) async {
    final out = <int>[];
    final pinned = await on.pinnedMessages();
    for (final e in await on.getMessages(pinned)) {
      if (e == null || e.fileName != keysFileName) continue;
      out.add(KeysFile.parse(await on.downloadDocument(e.id)).flags);
    }
    return out;
  }

  /// The first run (app/lib/src/first_run/first_run.dart, _create): keys
  /// without a password, MK into the key store, then keys.bin into the
  /// channel; the profile opens with the ring the key store gives back and
  /// the login keys of the published marker.
  Future<(OpenedStorage, Profile, Database, Uint8List)> firstRun() async {
    final draft = prepareStorage(crypto: crypto, keysService: fastKeys());
    // CRYPTO-4.2-e: the recovery key is wiped in prepareStorage, never
    // shown.
    expect(() => draft.recoveryKey.toWords(), throwsA(isA<CryptoUsageError>()));
    store.saveMasters('P', draft.keyRing);
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      prepared: draft,
    );
    expect(s.flags, both);
    expect(s.passwordUnset, isTrue);
    expect(s.recoveryKeyUnseen, isTrue);
    final db = newDb();
    final dev = crypto.randomBytes(16);
    final p = await open(
      'P',
      ring: store.loadMasters('P')!,
      storageId: s.storageId,
      db: db,
      deviceId: dev,
      on: channel,
      loginKeys: loginOf(s),
    );
    await p.flush();
    return (s, p, db, dev);
  }

  /// The device is lost: the profile closed, its database and key store
  /// gone; only the channel stays (a new TDLib client of the account).
  Future<InMemoryChannelBackend> loseDevice() async {
    await host.closeProfile('P');
    store.wipe();
    return next();
  }

  /// A new device opens the storage from the channel, like the wizard:
  /// openStorage, then the profile with its login keys.
  Future<Profile> restore(
    String id,
    InMemoryChannelBackend on, {
    Uint8List? password,
    RecoveryKey? recoveryKey,
  }) async {
    final st = await openStorage(
      crypto: crypto,
      channel: on,
      password: password,
      recoveryKey: recoveryKey,
    );
    final p = await open(
      id,
      ring: st.keys,
      storageId: st.storageId,
      db: newDb(),
      deviceId: crypto.randomBytes(16),
      on: on,
      loginKeys: loginOf(st),
    );
    await p.flush();
    return p;
  }

  final firstFiles = {
    'Фото/большое.jpg': patternBytes(3 * 1048576 + 7, 1),
    'Фото/ровно мегабайт.jpg': patternBytes(1048576, 2),
    'Документы/малый.txt': patternBytes(1000, 3),
    'Документы/один байт.bin': Uint8List.fromList([42]),
  };
  final laterFiles = {
    'После защиты/видео.mp4': patternBytes(2 * 1048576 + 333, 4),
    'После защиты/заметка.txt': patternBytes(5000, 5),
  };

  test('no password: a restart keeps the files and both flags; the device '
      'lost, the storage cannot be opened by anyone (CRYPTO-4.1-f, '
      'CRYPTO_SPEC.md 10)', () async {
    // Step 1: created without a password, files put.
    final (s, p, db, dev) = await firstRun();
    for (final e in firstFiles.entries) {
      await upload(p, e.key, e.value);
    }
    await p.flush();
    expect(p.keysAccepted, isTrue);
    expect(p.passwordUnset, isTrue);
    expect(p.recoveryKeyUnseen, isTrue);
    final state = p.engine.stateHash();

    // Step 2: restart; the same database, MK from the key store.
    await host.closeProfile('P');
    final again = await open(
      'P',
      ring: store.loadMasters('P')!,
      storageId: s.storageId,
      db: db,
      deviceId: dev,
      on: next(),
      loginKeys: loginOf(s),
    );
    await again.flush();
    expect(again.engine.stateHash(), state);
    await sameFiles(again, firstFiles);
    expect(again.passwordUnset, isTrue);
    expect(again.recoveryKeyUnseen, isTrue);
    expect(again.acceptedKeysFlags, both);
    expect(await pinnedFlags(channel), [both]);

    // Step 3: the device is lost. The channel holds every file, but no
    // password and no shown recovery key exist: nothing opens it.
    final left = await loseDevice();
    expect(
      await storagePasswordState(
        channel: left,
        storageId: await channelStorageId(left),
      ),
      StoragePasswordState.unset,
      reason: 'the second-device screen: «откройте на первом устройстве»',
    );
    // Files are in it: never recreated silently (CRYPTO_SPEC.md 10).
    expect(await emptyStorageWithoutPassword(left), isNull);
    // «Начать заново» would be allowed to delete it: the documented risk.
    expect(await allKeysCopiesUnset(left), isTrue);
    await expectLater(
      openStorage(
        crypto: crypto,
        channel: left,
        password: pw('any password at all'),
      ),
      throwsA(isA<WrongPasswordException>()),
    );
    final guess = RecoveryKey.generate(crypto);
    await expectLater(
      openStorage(crypto: crypto, channel: left, recoveryKey: guess),
      throwsA(isA<WrongRecoveryKeyException>()),
    );
    guess.dispose();
  });

  test('protected, then a new recovery key: after the loss of the device '
      'the channel alone restores every file by the password, then by the '
      '24 words (CRYPTO-4.4-b, CRYPTO-4.4-c)', () async {
    // Step 4: a storage without a password, files, «Защитить», «Новый ключ
    // восстановления», more files.
    final (s, p, _, _) = await firstRun();
    for (final e in firstFiles.entries) {
      await upload(p, e.key, e.value);
    }
    expect(
      await p.changePassword(pw('correct horse battery')),
      KeysUpdateResult.done,
    );
    expect(p.passwordUnset, isFalse);
    expect(p.recoveryKeyUnseen, isTrue);
    expect(await pinnedFlags(channel), [KeysFormat.flagRkUnseen]);
    final (r, rk) = await p.newRecoveryKey();
    expect(r, KeysUpdateResult.done);
    final words = rk.toWords(); // written down by the user
    rk.dispose();
    expect(p.passwordUnset, isFalse);
    expect(p.recoveryKeyUnseen, isFalse);
    expect(await pinnedFlags(channel), [0]);
    for (final e in laterFiles.entries) {
      await upload(p, e.key, e.value);
    }
    await p.flush();
    final all = {...firstFiles, ...laterFiles};
    final paths = {for (final k in all.keys) k: p.stat(k)!.objectId};
    expect(s.storageId, p.engine.storageId);

    // Step 5: lost; restored by the password.
    final left = await loseDevice();
    expect(
      await storagePasswordState(
        channel: left,
        storageId: await channelStorageId(left),
      ),
      StoragePasswordState.set,
    );
    expect(await allKeysCopiesUnset(left), isFalse);
    final byPw = await restore(
      'R1',
      left,
      password: pw('correct horse battery'),
    );
    await sameFiles(byPw, all);
    for (final e in paths.entries) {
      expect(byPw.stat(e.key)!.objectId, e.value, reason: e.key);
    }
    expect(byPw.keysAccepted, isTrue);
    expect(byPw.passwordUnset, isFalse);
    expect(byPw.recoveryKeyUnseen, isFalse);
    expect(byPw.acceptedKeysFlags, 0);
    expect(byPw.keysHeld, isFalse);
    expect(byPw.needsPassword, isFalse);

    // Step 6: lost again; restored by the 24 words.
    await host.closeProfile('R1');
    final last = next();
    final key = RecoveryKey.fromWords(crypto, words);
    final byRk = await restore('R2', last, recoveryKey: key);
    key.dispose();
    await sameFiles(byRk, all);
    expect(byRk.keysAccepted, isTrue);
    expect(byRk.acceptedKeysFlags, 0);
    // Two restores of one channel reach the same index state.
    final again = await restore(
      'R3',
      last,
      password: pw('correct horse battery'),
    );
    await byRk.sync();
    await again.sync();
    expect(again.engine.stateHash(), byRk.engine.stateHash());
  });

  test('protected, killed before a new recovery key: the password restores '
      'with rk_unseen still set; no recovery key opens it, since none was '
      'ever shown (CRYPTO-4.2-e)', () async {
    final (_, p, _, _) = await firstRun();
    for (final e in firstFiles.entries) {
      await upload(p, e.key, e.value);
    }
    expect(
      await p.changePassword(pw('correct horse battery')),
      KeysUpdateResult.done,
    );
    // Killed here: «Новый ключ восстановления» never ran.
    final left = await loseDevice();
    expect(await pinnedFlags(left), [KeysFormat.flagRkUnseen]);

    final r = await restore('R', left, password: pw('correct horse battery'));
    await sameFiles(r, firstFiles);
    expect(r.keysAccepted, isTrue);
    expect(r.passwordUnset, isFalse);
    expect(r.recoveryKeyUnseen, isTrue, reason: 'the yellow banner stays');
    expect(r.acceptedKeysFlags, KeysFormat.flagRkUnseen);

    // The wrap_rk in the channel belongs to a key wiped in prepareStorage:
    // no words the user could hold open it.
    final guess = RecoveryKey.generate(crypto);
    await expectLater(
      openStorage(crypto: crypto, channel: left, recoveryKey: guess),
      throwsA(isA<WrongRecoveryKeyException>()),
    );
    guess.dispose();

    // The restored device shows a new key: from then on the words work.
    final (done, rk) = await r.newRecoveryKey();
    expect(done, KeysUpdateResult.done);
    expect(r.recoveryKeyUnseen, isFalse);
    final words = rk.toWords();
    rk.dispose();
    await host.closeProfile('R');
    final key = RecoveryKey.fromWords(crypto, words);
    final byRk = await restore('R2', next(), recoveryKey: key);
    key.dispose();
    await sameFiles(byRk, firstFiles);
    expect(byRk.acceptedKeysFlags, 0);
  });
}
