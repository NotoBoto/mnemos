// The «сбой в точке» bench (plan/STAGE_03.md, «Инструменты проверки»;
// package:mnemos_core/testing.dart) on the key changes of a profile: a new
// password or recovery key (`keys.update`, CRYPTO-4.4-a/b/c), the later
// repair of a copy that was not confirmed (`keys.repair`, CRYPTO-4.4-a),
// and a master-key rotation, won (`keys.rotate`, CRYPTO-4.5-a/d) or lost
// (`keys.rotate_lost`, CRYPTO-4.5-d).
//
// The files of a profile are its local database and the channel (the
// server keeps what was sent before the kill); the system key store is
// modelled by the key ring the app saved at the last KeysChanged it saw
// (CRYPTO-10-a). A kill copies all three; the restart opens a new host on
// the copies.
//
// The invariant of every key change: the key is not lost (the secret of
// the `keys.bin` announced last opens it, the device keeps its MK or asks
// for the password that opens it), the half-state is recorded where the
// user sees it (the unconfirmed copy, the rotation pending, the password
// asked for), and later passes finish it: one pinned copy, the announced
// one; a secret that was replaced opens nothing.
import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_core/testing.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

const oldPw = 'correct horse battery';
const newPw = 'another long storage password';

/// The sources of the core (tests run in the package folder).
List<String> coreSources() => [
  for (final f in Directory('lib').listSync(recursive: true))
    if (f is File && f.path.endsWith('.dart')) f.readAsStringSync(),
];

/// What a killed process leaves: the local database, the channel, the key
/// store.
typedef Files = (Database, InMemoryChannelBackend, Map<int, Uint8List>, int);

/// One app run: a host, its channel and the profiles it opened.
final class Rig {
  Rig._(this.host, this.channel, this.store, this.storeCurrent);

  final CoreHost host;

  /// The channel of the profiles opened from now on.
  InMemoryChannelBackend channel;

  /// The key store: MK bytes by version, and the current version.
  final Map<int, Uint8List> store;
  int storeCurrent;
  int nowMs = 0;
  final dbs = <Database>[];
  final events = <HostEvent>[];
  final profiles = <String, Profile>{};

  static Rig? _live;

  /// A new run (the one before is closed: one host per process).
  static Future<Rig> start(
    InMemoryChannelBackend channel, {
    Map<int, Uint8List>? store,
    int storeCurrent = 1,
    int? nowMs,
  }) async {
    await _live?.close();
    late Rig rig;
    final host = CoreHost(
      crypto: crypto,
      nowMs: () => rig.nowMs,
      sleep: (_) async {},
    );
    rig = Rig._(host, channel, {...?store}, storeCurrent)
      ..nowMs = nowMs ?? channel.clock * 1000;
    host.events.listen((e) {
      rig.events.add(e);
      // CRYPTO-10-a: the app stores the ring of the profile it is told of
      // (the store modelled is the one of profile A).
      if (e is KeysChanged && e.profile == 'A') {
        final keys = rig.profiles[e.profile]?.engine.keys;
        if (keys == null) return;
        try {
          for (var v = 1; v <= keys.currentVersion; v++) {
            if (keys.hasVersion(v)) {
              rig.store[v] = keys.master(v).extractBytes();
            }
          }
          rig.storeCurrent = keys.currentVersion;
        } on Object {
          // A ring disposed by a close: nothing stored.
        }
      }
    });
    return _live = rig;
  }

  /// The key ring of the key store.
  KeyRing ring() {
    final r = KeyRing(crypto, currentVersion: storeCurrent);
    for (final MapEntry(:key, :value) in store.entries) {
      r.addMaster(key, crypto.secureCopy(value));
    }
    return r;
  }

  Future<Profile> open(
    String id,
    Uint8List storageId, {
    Database? db,
    AcceptedKeys? loginKeys,
  }) async {
    final d = db ?? sqlite3.openInMemory();
    dbs.add(d);
    final p = await host.openProfile(
      ProfileConfig(
        id: id,
        db: d,
        sqlite: sqlite3,
        backend: channel,
        keys: ring(),
        storageId: storageId,
        deviceId: crypto.randomBytes(16),
        deviceName: id,
        sources: (_) => null,
        sinks: (_, {required resumeAt}) async => MemorySink(),
        batchDelay: Duration.zero,
        loginKeys: loginKeys,
      ),
    );
    return profiles[id] = p;
  }

  /// The files of this instant (a kill).
  Files capture(String profile) => (
    sqlite3.copyIntoMemory(profiles[profile]!.config.db as Database),
    channel.reopen(),
    {...store},
    storeCurrent,
  );

  Future<void> close() async {
    if (identical(_live, this)) _live = null;
    try {
      await host.dispose();
    } on Object {
      // A killed run may fail on the way out: it is dead anyway.
    }
    for (final d in dbs) {
      d.close();
    }
  }
}

Future<OpenedStorage> login(InMemoryChannelBackend ch, String password) =>
    openStorage(
      crypto: crypto,
      channel: ch,
      password: pw(password),
      keysService: fastKeys(),
    );

/// The hash of the `keys.bin` [password] opens on [ch], or null.
Future<String?> opensWith(InMemoryChannelBackend ch, String password) async {
  try {
    final s = await login(ch, password);
    s.keys.dispose();
    return hexOf(s.keysHash);
  } on WrongPasswordException {
    return null;
  } on MnemosCryptoException {
    return null;
  }
}

/// The hash of the `keys.bin` [key] opens on [ch], or null.
Future<String?> opensWithKey(InMemoryChannelBackend ch, RecoveryKey key) async {
  try {
    final s = await openStorage(
      crypto: crypto,
      channel: ch,
      recoveryKey: key,
      keysService: fastKeys(),
    );
    s.keys.dispose();
    return hexOf(s.keysHash);
  } on WrongRecoveryKeyException {
    return null;
  } on MnemosCryptoException {
    return null;
  }
}

List<int> keysCopies(InMemoryChannelBackend ch) => [
  for (final m in ch.messages)
    if (m.fileName == keysFileName) m.id,
];

/// A later pass of the restarted app is due (CRYPTO-4.4-a: at most hourly).
Future<void> laterPasses(Rig rig, Profile p, {int n = 3}) async {
  for (var i = 0; i < n; i++) {
    rig.nowMs += Profile.unverifiedRetrySeconds * 1000;
    await p.flush();
  }
}

/// The app started again on [files]: a new host, the profile reopened from
/// its database (no login: the accepted keys are in it).
Future<(Rig, Profile)> restart(Files files, Uint8List storageId) async {
  final (db, ch, store, current) = files;
  final rig = await Rig.start(ch, store: store, storeCurrent: current);
  final p = await rig.open('A', storageId, db: db);
  return (rig, p);
}

/// A change of the password or of the recovery key: the bench of
/// `keys.update`. [first] damages the first new copy read back, so the
/// republication (V12) is part of the run.
Future<void> benchUpdate({
  Future<void> Function(Profile a)? prepare,
  required Future<void> Function(Profile a) change,
  required Future<void> Function(Files files, String? point, Uint8List sid)
  check,
}) async {
  late Rig rig;
  late Uint8List sid;
  final points = await checkCrashPoints<Files>(
    operations: ['keys.update'],
    sources: coreSources(),
    setUp: () async {
      final ch = InMemoryChannelBackend(random: null);
      final s = await createStorage(
        crypto: crypto,
        channel: ch,
        password: pw(oldPw),
        keysService: fastKeys(),
      );
      s.recoveryKey?.dispose();
      sid = s.storageId;
      rig = await Rig.start(ch, store: {1: s.keys.master(1).extractBytes()});
      final a = await rig.open(
        'A',
        sid,
        loginKeys: AcceptedKeys(
          hash: s.keysHash,
          keyVersion: 1,
          flags: s.flags,
        ),
      );
      s.keys.dispose();
      await a.flush();
      await prepare?.call(a);
      final first = keysCopies(ch).toSet();
      int? spoiled;
      ch.onDownload = (id, b) {
        final isKeys = ch.messages.any(
          (m) => m.id == id && m.fileName == keysFileName,
        );
        if (isKeys && !first.contains(id)) spoiled ??= id;
        if (id == spoiled) b[b.length ~/ 2] ^= 1;
        return b;
      };
    },
    run: (_) => change(rig.profiles['A']!),
    capture: () => rig.capture('A'),
    check: (files, point) => check(files, point, sid),
  );
  await Rig._live?.close();
  expect(points, [
    'keys.update.accepted',
    'keys.update.announced',
    'keys.update.failed_deleted',
    'keys.update.old_deleted',
    'keys.update.pinned',
    'keys.update.queued',
    'keys.update.recorded',
    'keys.update.republished',
    'keys.update.sent',
  ]);
}

/// Killed before `keys.update` was queued, the change never happened.
const notAnnounced = {
  'keys.update.recorded',
  'keys.update.sent',
  'keys.update.pinned',
};

void main() {
  setUpAll(initCrypto);
  tearDown(() async => Rig._live?.close());

  test('keys.update, password (CRYPTO-4.4-a, CRYPTO-4.4-b): killed at any '
      'point, the storage opens with the password announced last — the new '
      'one once keys.update was queued, else the old one; the unconfirmed '
      'copy is recorded until later passes confirm it; later passes leave '
      'one pinned copy: the old copies go, and so does the copy of a change '
      'killed before keys.update (found by this bench)', () async {
    await benchUpdate(
      change: (a) => a.changePassword(pw(newPw), keysService: fastKeys()),
      check: (files, point, sid) async {
        final (rig, a) = await restart(files, sid);
        final ch = rig.channel;
        final announced = notAnnounced.contains(point) ? oldPw : newPw;
        final replaced = announced == oldPw ? newPw : oldPw;
        if (point != null && !notAnnounced.contains(point)) {
          expect(
            a.keysCopyUnverified,
            isTrue,
            reason: 'the half-state is recorded ($point)',
          );
        }
        await laterPasses(rig, a);
        expect(a.needsPassword, isFalse, reason: '$point');
        expect(a.keysHeld, isFalse, reason: '$point');
        expect(a.keysCopyUnverified, isFalse, reason: 'finished ($point)');
        final hash = hexOf(a.engine.acceptedKeys!.hash);
        if (a.engine.announcedKeysHash case final h?) {
          expect(hexOf(h), hash, reason: '$point');
        }
        expect(await opensWith(ch, announced), hash, reason: '$point');
        expect(keysCopies(ch), hasLength(1), reason: 'one copy ($point)');
        expect(ch.pinned, contains(keysCopies(ch).single));
        expect(
          await opensWith(ch, replaced),
          isNull,
          reason: 'the other password opens nothing left ($point)',
        );
      },
    );
  });

  test('keys.update, recovery key (CRYPTO-4.4-a, CRYPTO-4.4-c): killed at '
      'any point, the password still opens the storage; the recovery key '
      'in force is the new one once keys.update was queued (its words were '
      'never shown: the app keeps the yellow banner until «Записал», '
      'finding В4 of the PR 64 review), else the old one; once finished '
      'the replaced key opens nothing', () async {
    RecoveryKey? oldKey;
    RecoveryKey? newKey;
    addTearDown(() {
      oldKey?.dispose();
      newKey?.dispose();
    });
    await benchUpdate(
      // The key in force before: made here, so it is known.
      prepare: (a) async {
        oldKey?.dispose();
        newKey?.dispose();
        newKey = null;
        final (r, k) = await a.newRecoveryKey(keysService: fastKeys());
        expect(r, KeysUpdateResult.done);
        oldKey = k;
      },
      change: (a) async {
        final (_, k) = await a.newRecoveryKey(keysService: fastKeys());
        newKey = k;
      },
      check: (files, point, sid) async {
        final (rig, a) = await restart(files, sid);
        final ch = rig.channel;
        await laterPasses(rig, a);
        expect(a.keysCopyUnverified, isFalse, reason: 'finished ($point)');
        final hash = hexOf(a.engine.acceptedKeys!.hash);
        expect(
          await opensWith(ch, oldPw),
          hash,
          reason: 'the password is not lost ($point)',
        );
        expect(keysCopies(ch), hasLength(1), reason: 'one copy ($point)');
        final viaOld = await opensWithKey(ch, oldKey!);
        if (notAnnounced.contains(point)) {
          expect(viaOld, hash, reason: 'nothing changed ($point)');
          return;
        }
        expect(viaOld, isNull, reason: 'the old key is revoked ($point)');
        if (point == null) expect(await opensWithKey(ch, newKey!), hash);
      },
    );
  });

  test('keys.repair (CRYPTO-4.4-a, review of PR 68, 4): a change whose '
      'copies all read back damaged is repaired by later passes — one '
      'damaged again, then a sound one; killed at any point, the new '
      'password is the one in force, the record stays until a pass confirms '
      'a copy, and the passes after the restart leave one pinned copy that '
      'the new password opens and nothing the old one opens', () async {
    late Rig rig;
    late Uint8List sid;
    late Database db;
    var damaging = true;
    final bad = <int>{};
    final points = await checkCrashPoints<Files>(
      operations: ['keys.repair'],
      sources: coreSources(),
      setUp: () async {
        final ch = InMemoryChannelBackend(random: null);
        final s = await createStorage(
          crypto: crypto,
          channel: ch,
          password: pw(oldPw),
          keysService: fastKeys(),
        );
        s.recoveryKey?.dispose();
        sid = s.storageId;
        final store = {1: s.keys.master(1).extractBytes()};
        final first = await Rig.start(ch, store: store);
        db = sqlite3.openInMemory();
        final a = await first.open(
          'A',
          sid,
          db: db,
          loginKeys: AcceptedKeys(
            hash: s.keysHash,
            keyVersion: 1,
            flags: s.flags,
          ),
        );
        first.dbs.remove(db); // kept for the next run
        s.keys.dispose();
        await a.flush();
        final old = keysCopies(ch).toSet();
        damaging = true;
        bad.clear();
        // New keys.bin copies read back damaged while [damaging].
        Uint8List Function(int, Uint8List) hook(InMemoryChannelBackend on) =>
            (id, b) {
              final isKeys = on.messages.any(
                (m) => m.id == id && m.fileName == keysFileName,
              );
              if (isKeys && !old.contains(id) && damaging) bad.add(id);
              if (bad.contains(id)) b[b.length ~/ 2] ^= 1;
              return b;
            };
        ch.onDownload = hook(ch);
        final r = await a.changePassword(pw(newPw), keysService: fastKeys());
        expect(r, KeysUpdateResult.verifyFailed);
        // Closed before a later pass (no send gets through).
        ch.injectFailure(
          const NetworkError('down'),
          op: 'sendDocument',
          times: 1000,
        );
        final now = first.nowMs;
        await first.close();
        final again = ch.reopen();
        again.onDownload = hook(again);
        rig = await Rig.start(
          again,
          store: store,
          nowMs: now + Profile.unverifiedRetrySeconds * 1000,
        );
      },
      run: (_) async {
        // The opening's own pass: one more copy, damaged too.
        final a = await rig.open('A', sid, db: db);
        final before = bad.length;
        await a.flush();
        expect(bad.length, before + 1, reason: 'one more damaged copy');
        expect(a.keysCopyUnverified, isTrue);
        damaging = false;
        rig.nowMs += Profile.unverifiedRetrySeconds * 1000;
        await a.flush(); // a sound copy: confirmed
        expect(a.keysCopyUnverified, isFalse);
      },
      capture: () => rig.capture('A'),
      check: (files, point) async {
        final (r2, a) = await restart(files, sid);
        final ch = r2.channel;
        if (point != null) {
          expect(a.keysCopyUnverified, isTrue, reason: 'recorded ($point)');
        }
        await laterPasses(r2, a);
        expect(a.keysCopyUnverified, isFalse, reason: 'finished ($point)');
        final hash = hexOf(a.engine.announcedKeysHash!);
        expect(hexOf(a.engine.acceptedKeys!.hash), hash, reason: '$point');
        expect(keysCopies(ch), hasLength(1), reason: 'one copy ($point)');
        expect(ch.pinned, contains(keysCopies(ch).single));
        expect(await opensWith(ch, newPw), hash, reason: '$point');
        expect(await opensWith(ch, oldPw), isNull, reason: '$point');
      },
    );
    expect(points, [
      'keys.repair.accepted',
      'keys.repair.bad_deleted',
      'keys.repair.bad_recorded',
      'keys.repair.old_deleted',
      'keys.repair.own_deleted',
      'keys.repair.pinned',
      'keys.repair.sent',
    ]);
  });

  /// A storage with device A open on it (the key store holds MK 1).
  Future<(Rig, Uint8List, AcceptedKeys)> storageWithA(
    InMemoryChannelBackend ch,
  ) async {
    final s = await createStorage(
      crypto: crypto,
      channel: ch,
      password: pw(oldPw),
      keysService: fastKeys(),
    );
    s.recoveryKey?.dispose();
    final rig = await Rig.start(
      ch,
      store: {1: s.keys.master(1).extractBytes()},
    );
    final login = AcceptedKeys(hash: s.keysHash, keyVersion: 1, flags: s.flags);
    final a = await rig.open('A', s.storageId, loginKeys: login);
    s.keys.dispose();
    await a.flush();
    return (rig, s.storageId, login);
  }

  test('keys.rotate (CRYPTO-4.5-a, CRYPTO-4.5-d, CRYPTO-10-a, CRYPTO-10-b): '
      'killed at any point, the new MK is never lost once keys.rotate may go '
      'out — after the restart the device holds version 2 (an undecided '
      'rotation is decided from rot_mk, KeysChanged stores the ring), or '
      'asks for the password that opens it (the app had not stored the ring '
      'yet); killed before, nothing changed and the next rotation is not '
      'blocked; once decided, the rotation record is gone', () async {
    late Rig rig;
    late Uint8List sid;
    final points = await checkCrashPoints<Files>(
      operations: ['keys.rotate'],
      sources: coreSources(),
      setUp: () async {
        (rig, sid, _) = await storageWithA(
          InMemoryChannelBackend(random: null),
        );
      },
      run: (_) async {
        final r = await rig.profiles['A']!.rotate(
          pw(newPw),
          keysService: fastKeys(),
        );
        expect(r.won, isTrue);
        expect(r.verified, isTrue);
        r.recoveryKey!.dispose();
      },
      capture: () => rig.capture('A'),
      check: (files, point) async {
        final (r2, a) = await restart(files, sid);
        final ch = r2.channel;
        // CRYPTO-10-b: killed after the record and before any pass decided
        // it, the new MK waits in the profile's database, with its version,
        // hash and message id (killed later, the pass of the flush itself
        // has decided it).
        final undecided = point == 'keys.rotate.recorded';
        if (undecided) {
          expect(
            a.engine.sql.local('rot_mk'),
            isA<Uint8List>(),
            reason: '$point',
          );
          expect(a.engine.sql.local('rot_version'), 2, reason: '$point');
          expect(a.engine.sql.local('rot_hash'), isA<Uint8List>());
          expect(a.engine.sql.local('rot_msg'), isA<int>());
        }
        await a.flush();
        await a.flush();
        expect(a.rotationPending, isFalse, reason: 'decided ($point)');
        for (final k in const [
          'rot_mk',
          'rot_version',
          'rot_hash',
          'rot_msg',
        ]) {
          expect(a.engine.sql.local(k), isNull, reason: 'erased: $k ($point)');
        }
        if (undecided) {
          // Decided from rot_mk: no password asked, the ring stored by the
          // app on KeysChanged (CRYPTO-10-a).
          expect(a.needsPassword, isFalse, reason: '$point');
          expect(r2.events.whereType<KeysChanged>(), isNotEmpty);
          expect(r2.store.keys, contains(2), reason: '$point');
          expect(r2.storeCurrent, 2, reason: '$point');
        }
        if (point == 'keys.rotate.sent') {
          // Never queued: the old key and password stay; the next rotation
          // goes (no record left to block it).
          expect(a.engine.keyVersion, 1, reason: '$point');
          expect(a.needsPassword, isFalse, reason: '$point');
          // Its copy (v2, the new password) is gone: a new device would
          // log in with it (review A of PR 99, minor 1).
          expect(keysCopies(ch), hasLength(1), reason: '$point');
          expect(await opensWith(ch, newPw), isNull, reason: '$point');
          final r = await a.rotate(pw(newPw), keysService: fastKeys());
          expect(r.won, isTrue, reason: '$point');
          r.recoveryKey!.dispose();
          return;
        }
        expect(a.engine.keyVersion, 2, reason: '$point');
        if (a.needsPassword) {
          // The ring was not stored before the kill: the password asked
          // for (PasswordNeeded) opens version 2.
          expect(
            r2.events.whereType<PasswordNeeded>(),
            isNotEmpty,
            reason: 'asked ($point)',
          );
          await a.unlock(password: pw(newPw), keysService: fastKeys());
        }
        expect(a.engine.keys.hasVersion(2), isTrue, reason: '$point');
        expect(a.wonRotation, 2, reason: 'won here ($point)');
        expect(a.needsPassword, isFalse, reason: '$point');
        final hash = hexOf(a.engine.announcedKeysHash!);
        expect(hexOf(a.engine.acceptedKeys!.hash), hash, reason: '$point');
        expect(await opensWith(ch, newPw), hash, reason: '$point');
        expect(
          [
            for (final m in keysCopies(ch))
              if (hexOf(keysFileHash(crypto, ch.documents[m]!)) == hash) m,
          ].where(ch.pinned.contains),
          isNotEmpty,
          reason: 'the announced copy is pinned ($point)',
        );
        // Writes go on with the new key.
        a.mkdirs('после сбоя');
        await a.flush();
        expect(a.engine.writesBlocked, isFalse, reason: '$point');
      },
    );
    expect(points, [
      'keys.rotate.flushed',
      'keys.rotate.pinned',
      'keys.rotate.read_back',
      'keys.rotate.recorded',
      'keys.rotate.sent',
      'keys.rotate.switched',
    ]);
  });

  test('review of PR 102, finding 3 (CRYPTO-10-b): the rotation record is '
      'erased in one transaction — a delete failing halfway leaves all four '
      'values, and the next pass decides the rotation', () async {
    final (rig, _, _) = await storageWithA(
      InMemoryChannelBackend(random: null),
    );
    final a = rig.profiles['A']!;
    final db = a.config.db as Database;
    // The third delete of the record fails (after rot_mk and rot_version).
    db.execute(
      "CREATE TRIGGER no_rot_hash BEFORE DELETE ON sync_state "
      "WHEN OLD.key = 'rot_hash' BEGIN SELECT RAISE(ABORT, 'injected'); END",
    );
    try {
      final r = await a.rotate(pw(newPw), keysService: fastKeys());
      r.recoveryKey?.dispose();
    } on Object {
      // The pass that decides it failed: the record must be whole.
    }
    for (final k in const ['rot_mk', 'rot_version', 'rot_hash', 'rot_msg']) {
      expect(a.engine.sql.local(k), isNotNull, reason: 'kept: $k');
    }
    expect(a.rotationPending, isTrue);
    db.execute('DROP TRIGGER no_rot_hash');
    await a.flush();
    await a.flush();
    expect(a.rotationPending, isFalse, reason: 'decided');
    for (final k in const ['rot_mk', 'rot_version', 'rot_hash', 'rot_msg']) {
      expect(a.engine.sql.local(k), isNull, reason: 'erased: $k');
    }
    expect(a.engine.keyVersion, 2);
    expect(a.needsPassword, isFalse);
  });

  test('keys.rotate_lost (CRYPTO-4.5-d, CRYPTO-10-b): a rotation queued '
      'offline loses to '
      'one of another device; killed while it drops its file, the restart '
      'drops it again, keeps no MK of its own and asks for the winner\'s '
      'password', () async {
    const bPw = 'the password of device B';
    late Rig rig;
    late Uint8List sid;
    late Database dbA;
    final points = await checkCrashPoints<Files>(
      operations: ['keys.rotate_lost'],
      sources: coreSources(),
      setUp: () async {
        final ch = InMemoryChannelBackend(random: null);
        final AcceptedKeys login;
        (rig, sid, login) = await storageWithA(ch);
        final b = await rig.open('B', sid, loginKeys: login);
        await b.flush();
        ch.injectFailure(
          const NetworkError('down'),
          op: 'sendText',
          times: 1000,
        );
        final a = rig.profiles['A']!;
        final ra = await a.rotate(pw(newPw), keysService: fastKeys());
        expect(ra.pending, isTrue);
        ra.recoveryKey!.dispose();
        // A is closed offline: its keys.rotate goes after B's (closing
        // a profile closes its backend: both reopen on a new one).
        dbA = a.config.db as Database;
        final dbB = b.config.db as Database;
        rig.dbs
          ..remove(dbA)
          ..remove(dbB);
        await rig.host.closeProfile('A');
        await rig.host.closeProfile('B');
        rig.channel = ch.reopen();
        final b2 = await rig.open('B', sid, db: dbB);
        final rb = await b2.rotate(pw(bPw), keysService: fastKeys());
        expect(rb.won, isTrue);
        rb.recoveryKey!.dispose();
      },
      run: (_) async {
        final a = await rig.open('A', sid, db: dbA);
        await a.flush();
        expect(a.rotationPending, isFalse);
        expect(a.needsPassword, isTrue);
      },
      capture: () => rig.capture('A'),
      check: (files, point) async {
        final (r2, a) = await restart(files, sid);
        final ch = r2.channel;
        await a.flush();
        expect(a.rotationPending, isFalse, reason: '$point');
        expect(a.engine.sql.local('rot_mk'), isNull, reason: 'dropped');
        expect(a.needsPassword, isTrue, reason: '$point');
        expect(keysCopies(ch), hasLength(1), reason: 'own file gone ($point)');
        expect(await opensWith(ch, newPw), isNull, reason: '$point');
        await a.unlock(password: pw(bPw), keysService: fastKeys());
        expect(a.engine.keyVersion, 2, reason: '$point');
        expect(a.wonRotation, isNull, reason: 'lost ($point)');
        expect(a.needsPassword, isFalse, reason: '$point');
      },
    );
    expect(points, ['keys.rotate_lost.deleted']);
  });

  test('review A of PR 99, important 1 (CRYPTO-4.5-a): the profile goes '
      'read-only while the rotation sends its keys.bin — refused, no '
      'rotation record is left half written (rot_version without '
      'keys.rotate would refuse every later key change), and the copy sent '
      'goes at the next pass; once writable, a rotation wins', () async {
    final ch = _HookedChannel();
    final (rig, _, _) = await storageWithA(ch);
    final a = rig.profiles['A']!;
    ch.beforeKeys = () {
      ch.beforeKeys = null;
      a.engine.stopReadOnly('test: read-only during the send');
    };
    await expectLater(
      a.rotate(pw(newPw), keysService: fastKeys()),
      throwsStateError,
    );
    expect(a.rotationPending, isFalse);
    expect(a.engine.sql.local('rot_version'), isNull);
    expect(
      a.engine.pendingOps().where((o) => o.type == 'keys.rotate'),
      isEmpty,
    );
    expect(keysCopies(ch), hasLength(2), reason: 'the copy went out');
    a.engine.sql.setLocal('read_only', null);
    rig.nowMs += Profile.unverifiedRetrySeconds * 1000;
    await a.flush();
    expect(keysCopies(ch), hasLength(1), reason: 'the orphan copy dropped');
    expect(await opensWith(ch, newPw), isNull);
    final r = await a.rotate(pw(newPw), keysService: fastKeys());
    expect(r.won, isTrue);
    r.recoveryKey!.dispose();
    expect(a.engine.keyVersion, 2);
  });

  test('review A of PR 99, minor 3 (CRYPTO-4.4-a; rules 31–33): the drop of '
      'an orphan copy reads the history, so a cut one is tried again at '
      'most hourly', () async {
    final ch = InMemoryChannelBackend(random: null);
    final (rig, _, _) = await storageWithA(ch);
    final a = rig.profiles['A']!;
    // Killed before keys.update is queued: the pin never happens.
    ch.injectFailure(const ChannelError(400, 'killed'), op: 'pin', times: 1);
    await expectLater(
      a.changePassword(pw(newPw), keysService: fastKeys()),
      throwsA(isA<ChannelException>()),
    );
    expect(keysCopies(ch), hasLength(2));
    // The first pass after it reaches the delete and is cut.
    ch.injectFailure(const NetworkError('cut'), op: 'delete', times: 1000);
    rig.nowMs += 1000;
    await a.flush();
    expect(keysCopies(ch), hasLength(2));
    final reads = ch.fullReads;
    await a.flush();
    expect(ch.fullReads, reads, reason: 'not again within the hour');
    ch.clearFailures();
    rig.nowMs += Profile.unverifiedRetrySeconds * 1000;
    await a.flush();
    expect(keysCopies(ch), hasLength(1));
    expect(await opensWith(ch, newPw), isNull);
  });
}

/// A channel that calls [beforeKeys] right before a `keys.bin` is sent.
final class _HookedChannel extends InMemoryChannelBackend {
  _HookedChannel() : super(random: null);
  void Function()? beforeKeys;

  @override
  Future<SentMessage> sendDocumentMessage(
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) {
    if (fileName == keysFileName) beforeKeys?.call();
    return super.sendDocumentMessage(fileName, bytes, caption: caption);
  }
}
