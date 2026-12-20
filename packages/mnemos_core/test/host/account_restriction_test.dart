// Account restrictions (SYNC-13-c; MNEMOS_REQUIREMENTS.md 3.9; stage 3d),
// through the host exactly as the app uses it: the restriction is
// simulated by InMemoryChannelBackend (Telegram refuses writes), lifted,
// signalled (a freeze), and the session ends or the account goes.
import 'dart:async';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/baits.dart';
import '../support/crypto_env.dart';

const hour = 3600 * 1000;

int writes(InMemoryChannelBackend c) =>
    [for (final op in InMemoryChannelBackend.writeOps) c.calls[op] ?? 0]
        .fold(0, (a, b) => a + b);

void main() {
  setUpAll(initCrypto);

  late InMemoryChannelBackend channel;
  late CoreHost host;
  late int nowMs;
  late Map<String, LocalSource> files;
  late Map<String, MemorySink> sinks;
  final dbs = <Database>[];
  final events = <HostEvent>[];
  final slept = <Duration>[];
  Completer<void>? sleepGate;
  Object? sleepThrows;
  StreamSubscription<HostEvent>? sub;

  setUp(() {
    channel = InMemoryChannelBackend(random: null);
    nowMs = channel.clock * 1000;
    slept.clear();
    sleepGate = null;
    sleepThrows = null;
    host = CoreHost(
      crypto: crypto,
      nowMs: () => nowMs,
      sleep: (d) async {
        slept.add(d);
        final e = sleepThrows;
        if (e != null) {
          sleepThrows = null;
          throw e;
        }
        await sleepGate?.future;
        nowMs += d.inMilliseconds;
      },
    );
    files = {};
    sinks = {};
    events.clear();
    sub = host.events.listen(events.add);
  });

  tearDown(() async {
    await sub?.cancel();
    await host.dispose();
    for (final d in dbs) {
      d.close();
    }
    dbs.clear();
  });

  Future<OpenedStorage> create() => createStorage(
    crypto: crypto,
    channel: channel,
    password: pw('correct horse battery'),
    keysService: fastKeys(),
  );

  Future<OpenedStorage> join([InMemoryChannelBackend? on]) => openStorage(
    crypto: crypto,
    channel: on ?? channel,
    password: pw('correct horse battery'),
    keysService: fastKeys(),
  );

  Database newDb() {
    final db = sqlite3.openInMemory();
    dbs.add(db);
    return db;
  }

  Future<Profile> open(
    String id,
    OpenedStorage s, {
    ChannelBackend? on,
    Database? db,
    Uint8List? deviceId,
    DiagLog? log,
    Duration recheck = defaultRestrictionRecheck,
  }) => host.openProfile(
    ProfileConfig(
      id: id,
      db: db ?? newDb(),
      sqlite: sqlite3,
      backend: on ?? channel,
      keys: s.keys,
      storageId: s.storageId,
      deviceId: deviceId ?? crypto.randomBytes(16),
      deviceName: id,
      sources: (k) => files[k],
      sinks: (k, {required resumeAt}) async =>
          sinks.putIfAbsent(k, MemorySink.new),
      batchDelay: Duration.zero,
      log: log,
      restrictionRecheck: recheck,
      loginKeys: AcceptedKeys(
        hash: s.keysHash,
        keyVersion: s.keys.currentVersion,
      ),
    ),
  );

  List<AccountStatus> states() => [
    for (final e in events.whereType<AccountStateChanged>()) e.status,
  ];

  Future<void> settle() async {
    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  test(
    'SYNC-13-c: a spam restriction holds uploads and records on the '
    'device without repeats; downloads and reading go on; one probe per N '
    'hours; after the lift everything goes out and nothing is lost',
    () async {
      final s = await create();
      final a = await open('A', s);
      await a.flush();
      final before = patternBytes(700 * 1024, 1);
      files['old'] = MemorySource(before);
      a.putFile('old', 'Docs/old.bin');
      expect(await a.runTransfers(), 1);

      // Telegram restricts the account: the next record is refused.
      channel.restrict(RestrictionKind.spam);
      var w = writes(channel);
      a.rename('Docs/old.bin', 'kept.bin');
      await expectLater(a.flush(), throwsA(isA<AccountRestricted>()));
      final data = patternBytes(1500 * 1024, 2);
      files['new'] = MemorySource(data);
      a.putFile('new', 'Docs/new.bin');
      a.download('Docs/kept.bin', 'out');
      expect(await a.runTransfers(), 1); // only the download
      expect(Uint8List.fromList(sinks['out']!.bytes), before);
      // One refused write reached Telegram; nothing after it.
      expect(writes(channel), w + 1);
      expect(states(), [AccountStatus.spam]);
      expect(a.accountStatus, AccountStatus.spam);
      expect(events.whereType<HostError>(), isEmpty);
      w = writes(channel);

      // Within the recheck time: syncs, live messages, more commands and
      // transfer runs do not ask Telegram again; reading goes on.
      final other = channel.post('not a record');
      for (var i = 0; i < 3; i++) {
        await a.sync();
        await a.runTransfers();
        channel.post(null);
        await settle();
      }
      a.mkdirs('More');
      await expectLater(a.flush(), throwsA(isA<AccountRestricted>()));
      expect(writes(channel), w);
      expect(a.engine.appliedUpto, greaterThanOrEqualTo(other));
      expect(a.engine.pendingOps(), isNotEmpty);
      expect(a.transfers.pendingUploads(), hasLength(1));
      // Held writes are no pending work: the app does not open Telegram.
      expect(a.hasPendingWork, isFalse);

      // 6 h later: one probe, still restricted: exactly one more write.
      nowMs += 6 * hour;
      expect(a.hasPendingWork, isTrue);
      await a.runTransfers();
      expect(writes(channel), w + 1);
      expect(a.hasPendingWork, isFalse);
      w = writes(channel);
      nowMs += 5 * hour;
      await a.runTransfers();
      await a.sync();
      expect(writes(channel), w);

      // Lifted; at the next probe everything goes out.
      channel.lift();
      nowMs += 1 * hour;
      expect(await a.runTransfers(), 1);
      await a.flush();
      await settle();
      expect(a.accountStatus, AccountStatus.ok);
      expect(states(), [AccountStatus.spam, AccountStatus.ok]);
      expect(a.engine.pendingOps(), isEmpty);
      expect(a.transfers.list(), isEmpty);

      // Another device sees all of it.
      final b = await open('B', await join());
      await b.sync();
      expect(b.engine.stateHash(), a.engine.stateHash());
      expect(b.stat('Docs/kept.bin'), isNotNull);
      expect(b.stat('More'), isNotNull);
      b.download('Docs/new.bin', 'new-out');
      await b.runTransfers();
      expect(Uint8List.fromList(sinks['new-out']!.bytes), data);
    },
  );

  test('SYNC-13-c: a freeze signalled by Telegram holds writes without a '
      'request; its lift sends the held records by itself', () async {
    final s = await create();
    final a = await open('A', s);
    await a.flush();
    final w = writes(channel);
    channel.restrict(
      RestrictionKind.frozen,
      signal: true,
      appealLink: baits[8],
    );
    await settle();
    final frozen = events.whereType<AccountStateChanged>().single;
    expect(frozen.status, AccountStatus.frozen);
    expect(frozen.appealLink, baits[8]);
    a.mkdirs('Held');
    await expectLater(a.flush(), throwsA(isA<AccountRestricted>()));
    expect(writes(channel), w);
    expect(a.engine.pendingOps(), isNotEmpty);

    channel.lift(signal: true);
    await settle();
    await a.flush();
    expect(states(), [AccountStatus.frozen, AccountStatus.ok]);
    expect(a.engine.pendingOps(), isEmpty);
    expect(a.stat('Held'), isNotNull);
    expect(writes(channel), greaterThan(w));
  });

  test('SYNC-13-c: the state survives a restart; a crash in the middle of '
      'a probe does not allow another one sooner (the time is stored '
      'first); an old copy of the database asks Telegram once', () async {
    final s = await create();
    final dbA = newDb();
    final idA = crypto.randomBytes(16);
    final crashing = _CrashOnWrite(channel);
    final a = await open('A', s, on: crashing, db: dbA, deviceId: idA);
    await a.flush();
    channel.restrict(RestrictionKind.spam);
    a.mkdirs('x');
    await expectLater(a.flush(), throwsA(isA<AccountRestricted>()));
    expect(a.accountStatus, AccountStatus.spam);

    // 6 h later the probe starts and the process "dies" inside it.
    nowMs += 6 * hour;
    crashing.crashDb = dbA;
    a.mkdirs('y');
    await expectLater(a.flush(), throwsA(isA<_Crash>()));
    final storedAtCrash = crashing.storedProbe!;
    expect(storedAtCrash, nowMs); // stored before the request
    await host.closeProfile('A');
    // The process died there: the database is as it was at that moment.
    dbA.execute("UPDATE sync_state SET value = ? WHERE key = 'account_state'", [
      crashing.storedRaw,
    ]);

    // Restart with the same database on a new client: still restricted,
    // the UI hears it, and no write goes out within the recheck time.
    final c2 = channel.reopen();
    events.clear();
    final keys2 = (await join(c2)).keys;
    final a2 = await host.openProfile(
      ProfileConfig(
        id: 'A',
        db: dbA,
        sqlite: sqlite3,
        backend: c2,
        keys: keys2,
        storageId: s.storageId,
        deviceId: idA,
        deviceName: 'A',
        sources: (k) => files[k],
        sinks: (k, {required resumeAt}) async =>
            sinks.putIfAbsent(k, MemorySink.new),
        batchDelay: Duration.zero,
      ),
    );
    await expectLater(a2.flush(), throwsA(isA<AccountRestricted>()));
    await settle();
    expect(states(), [AccountStatus.spam]);
    expect(writes(c2), 0);
    expect(a2.engine.pendingOps().length, greaterThanOrEqualTo(2));

    // A device with an old copy of the database (no restriction known):
    // its first write reaches Telegram once, then it holds too.
    final b = await open('B', await join(c2), on: c2);
    await expectLater(b.flush(), throwsA(isA<AccountRestricted>()));
    expect(writes(c2), 1);
    await expectLater(b.flush(), throwsA(isA<AccountRestricted>()));
    b.mkdirs('z');
    await expectLater(b.flush(), throwsA(isA<AccountRestricted>()));
    expect(writes(c2), 1);
    expect(b.accountStatus, AccountStatus.spam);
  });

  test('SYNC-13-c: a broken connection or FLOOD_WAIT during the probe is no '
      'probe', () async {
    final s = await create();
    final a = await open('A', s);
    await a.flush();
    channel.restrict(RestrictionKind.spam);
    a.mkdirs('x');
    await expectLater(a.flush(), throwsA(isA<AccountRestricted>()));
    channel.lift();
    nowMs += 6 * hour;
    // The probe meets a broken connection (after the scheduler's retries).
    channel.injectFailure(const NetworkError(), op: 'sendText', times: 6);
    await expectLater(a.flush(), throwsA(isA<NetworkError>()));
    expect(a.accountStatus, AccountStatus.spam);
    expect(a.hasPendingWork, isTrue); // the probe is still due
    // Then FLOOD_WAIT: the scheduler waits and the probe goes again.
    channel.injectFailure(const FloodWait(30), op: 'sendText');
    slept.clear();
    await a.flush();
    expect(slept, contains(const Duration(seconds: 30)));
    expect(a.accountStatus, AccountStatus.ok);
    expect(a.engine.pendingOps(), isEmpty);
  });

  test('SYNC-13-c: an ended session or a gone account stops reads too; '
      'no host error; a new session starts fine', () async {
    final s = await create();
    final dbA = newDb();
    final idA = crypto.randomBytes(16);
    final a = await open('A', s, db: dbA, deviceId: idA);
    await a.flush();
    channel.endSession();
    await settle();
    expect(states(), [AccountStatus.sessionEnded]);
    final reads = channel.calls['history'] ?? 0;
    await expectLater(a.sync(), throwsA(isA<SessionEnded>()));
    channel.post(null); // a live message tries to sync
    await settle();
    expect(channel.calls['history'] ?? 0, reads);
    expect(a.hasPendingWork, isFalse);
    expect(await a.runTransfers(), 0);
    expect(events.whereType<HostError>(), isEmpty);
    await host.closeProfile('A');

    // After a new login the profile opens on a new session: state ok.
    final c2 = channel.reopen();
    events.clear();
    final a2 = await open('A', await join(c2), on: c2, db: dbA, deviceId: idA);
    a2.mkdirs('after');
    await a2.flush();
    expect(a2.accountStatus, AccountStatus.ok);
    expect(states(), isEmpty);
    expect(a2.stat('after'), isNotNull);

    // The account is deleted: Telegram answers so, once.
    c2.deleteAccount();
    await expectLater(a2.sync(), throwsA(isA<AccountGone>()));
    expect(a2.accountStatus, AccountStatus.gone);
    final calls = c2.calls['history'] ?? 0;
    await expectLater(a2.sync(), throwsA(isA<AccountGone>()));
    expect(c2.calls['history'] ?? 0, calls);
  });

  test('SYNC-13-c: any write of the profile (key updates, mirrors, '
      'invites) is refused on the device; reads pass; while a probe is in '
      'flight other writes are refused too', () async {
    final s = await create();
    final a = await open('A', s);
    await a.flush();
    channel.restrict(RestrictionKind.spam);
    a.mkdirs('x');
    await expectLater(a.flush(), throwsA(isA<AccountRestricted>()));
    final w = writes(channel);
    await expectLater(
      a.backend.sendDocument('keys.bin', Uint8List(3)),
      throwsA(isA<AccountRestricted>().having((e) => e.held, 'held', true)),
    );
    await expectLater(
      a.backend.createInviteLink(),
      throwsA(isA<AccountRestricted>()),
    );
    await expectLater(
      a.backend.deleteMessages([1]),
      throwsA(isA<AccountRestricted>()),
    );
    expect(writes(channel), w);
    expect(await a.backend.history(), isNotEmpty);

    // The probe is due; it hangs in the network; a second write meanwhile
    // is refused on the device: one request reaches Telegram.
    nowMs += 6 * hour;
    final texts = channel.calls['sendText'] ?? 0;
    final gate = Completer<void>();
    channel
      ..latency = const Duration(milliseconds: 1)
      ..sleep = (_) => gate.future;
    final probe = a.backend.sendText('probe');
    await settle();
    await expectLater(
      a.backend.sendText('second'),
      throwsA(isA<AccountRestricted>().having((e) => e.held, 'held', true)),
    );
    channel.lift();
    gate.complete();
    await probe;
    expect(a.accountStatus, AccountStatus.ok);
    expect(channel.calls['sendText'], texts + 1);
  });

  test('SYNC-13-c: maintenance, snapshots and compaction do not run while '
      'restricted', () async {
    final s = await create();
    final a = await open('A', s);
    await a.flush();
    channel.restrict(RestrictionKind.spam);
    a.mkdirs('x');
    await expectLater(a.flush(), throwsA(isA<AccountRestricted>()));
    final w = writes(channel);
    expect(await a.runMaintenance(unmeteredOrPc: true), isEmpty);
    await expectLater(a.snapshotNow(), throwsA(isA<AccountRestricted>()));
    expect(await a.compactNow(), isFalse);
    expect(writes(channel), w);
  });

  test('SYNC-13-c (review M2), CRYPTO-10-b: a rotation decided while '
      'restricted is kept until its pin can be written; nothing of it is '
      'forgotten (rot_mk stays until the decision is carried out)', () async {
    final s = await create();
    s.recoveryKey!.dispose();
    final a = await open('A', s);
    await a.flush();
    // The pin of the new keys.bin is refused: the account got restricted.
    channel.injectFailure(
      const AccountRestricted(RestrictionKind.spam, 'USER_RESTRICTED'),
      op: 'pin',
    );
    final r = await a.rotate(
      pw('another good password'),
      keysService: fastKeys(),
    );
    r.recoveryKey?.dispose();
    expect(a.accountStatus, AccountStatus.spam);
    expect(a.rotationPending, isTrue);
    expect(a.engine.keyVersion, 2);
    final pins = channel.pinned.length;
    await a.sync();
    expect(a.rotationPending, isTrue);
    expect(a.engine.sql.local('rot_mk'), isNotNull);
    // Lifted: the next probe pins it and only then forgets.
    channel.lift();
    nowMs += 6 * hour;
    a.mkdirs('probe');
    await a.flush();
    await a.sync();
    expect(a.accountStatus, AccountStatus.ok);
    expect(a.rotationPending, isFalse);
    expect(a.engine.sql.local('rot_mk'), isNull);
    expect(channel.pinned.length, greaterThanOrEqualTo(pins));
  });

  test('SYNC-13-c: a mirror into a channel is refused while restricted, a '
      'refused copy restricts the profile; a lost device report says the '
      'retire waits', () async {
    final s = await create();
    final a = await open('A', s);
    await a.flush();
    final mirror = InMemoryChannelBackend(random: null, chatId: -1003);
    channel.peers[mirror.chatId] = mirror;
    final mid = await a.setMirror(
      kind: MirrorKinds.account,
      enabled: true,
      target: cborEncode({'chat': mirror.chatId}),
    );
    ChannelMirrorStore store() => ChannelMirrorStore(
      mirror: mirror,
      source: a.backend,
      mirrorChatId: mirror.chatId,
    );
    // The copy is refused by Telegram (the source is the guarded backend).
    channel.injectFailure(
      const AccountRestricted(RestrictionKind.spam, 'PEER_FLOOD'),
      op: 'copy',
    );
    await expectLater(
      a.runMirror(mid, store()),
      throwsA(isA<AccountRestricted>()),
    );
    expect(a.accountStatus, AccountStatus.spam);
    final copies = channel.calls['copy'];
    await expectLater(
      a.runMirror(mid, store()),
      throwsA(isA<AccountRestricted>()),
    );
    expect(channel.calls['copy'], copies);

    final report = await a.reportLostDevice(crypto.randomBytes(16));
    expect(report.retirePending, isTrue);
    expect(a.engine.pendingOps().map((o) => o.type), contains('device.retire'));
  });

  test('SYNC-13-c: the guard: damaged or future saved state, a dead session '
      'stays dead, a spam signal does not hide a freeze, at least 1 h '
      'between probes; settings change on the fly', () async {
    final now = 100 * hour;
    AccountGuard guard() =>
        AccountGuard(InMemoryChannelBackend(random: null), nowMs: () => now);
    final g = guard()..restore({'s': 'spam', 'p': 'x', 'l': 5});
    expect(g.status, AccountStatus.spam);
    expect(g.probeAtMs, now);
    expect(g.appealLink, isNull);
    final f = guard()..restore({'s': 'frozen', 'p': now + 50 * hour});
    expect(f.probeAtMs, now); // a clock set back does not block probes
    for (final bad in [
      null,
      7,
      'spam',
      {'s': 'gone'},
      {'s': 1},
    ]) {
      expect((guard()..restore(bad)).status, AccountStatus.ok);
    }
    final m = guard()..recheck = Duration.zero;
    expect(m.recheck, AccountGuard.minRecheck);

    final c = InMemoryChannelBackend(random: null);
    final d = AccountGuard(c, nowMs: () => now)..listen();
    c.restrict(RestrictionKind.frozen, signal: true);
    c.restrict(RestrictionKind.spam, signal: true);
    expect(d.status, AccountStatus.frozen);
    c.endSession();
    expect(d.status, AccountStatus.sessionEnded);
    c.restrict(RestrictionKind.frozen, signal: true);
    c.lift(signal: true);
    expect(d.status, AccountStatus.sessionEnded);
    await d.close();

    final s = await create();
    final a = await open('A', s);
    await a.flush();
    a.setTransferPolicy(const TransferPolicy(maxParallel: 9, gentle: true));
    expect(a.scheduler.policy.parallel, 1);
    channel.restrict(RestrictionKind.spam);
    a.mkdirs('x');
    await expectLater(a.flush(), throwsA(isA<AccountRestricted>()));
    a.setRestrictionRecheck(const Duration(hours: 24));
    nowMs += 6 * hour;
    expect(a.guard.probeDue, isFalse);
    nowMs += 18 * hour;
    expect(a.guard.probeDue, isTrue);
  });

  test('the log of account changes holds the state only: no appeal link, no '
      'error text (INVARIANTS.md #25)', () async {
    final store = MemoryDiagStore();
    final log = DiagLog(
      crypto: crypto,
      key: crypto.randomKey(),
      store: store,
      nowMs: () => nowMs,
    );
    final s = await create();
    final a = await open('A', s, log: log);
    await a.flush();
    channel.restrict(
      RestrictionKind.frozen,
      signal: true,
      appealLink: baits[8],
    );
    await settle();
    channel.restrict(RestrictionKind.spam);
    channel.lift(signal: true);
    await settle();
    final r = log.report();
    expect(r, contains('account state'));
    expect(r, contains('frozen'));
    expectNoBaits(r);
    log.dispose();
  });

  test('SYNC-13-f (INVARIANTS.md #23): a FLOOD_WAIT pause outlives the '
      'process: stored before the wait, the reopened profile sends nothing '
      'before it ends and reports no pending work meanwhile', () async {
    final s = await create();
    final dbA = newDb();
    final idA = crypto.randomBytes(16);
    final a = await open('A', s, db: dbA, deviceId: idA);
    await a.flush();
    // Telegram asks for an hour; the process dies inside the wait.
    channel.injectFailure(const FloodWait(3600), op: 'sendText');
    sleepThrows = _Crash();
    slept.clear();
    final t0 = nowMs;
    a.mkdirs('x');
    await expectLater(a.flush(), throwsA(anything));
    expect(slept, [const Duration(seconds: 3600)]);
    final stored = cborDecode(
      dbA
              .select("SELECT value FROM sync_state WHERE key = 'flood_wait'")
              .single['value']
          as Uint8List,
    );
    expect(stored, {'u': t0 + 3600 * 1000, 'n': 3600});
    await host.closeProfile('A');

    // A new process a minute later, with the same database.
    nowMs = t0 + 60 * 1000;
    final c2 = channel.reopen();
    final keys2 = (await join(c2)).keys;
    final before = Map.of(c2.calls);
    slept.clear();
    final gate = sleepGate = Completer<void>();
    final a2 = await host.openProfile(
      ProfileConfig(
        id: 'A',
        db: dbA,
        sqlite: sqlite3,
        backend: c2,
        keys: keys2,
        storageId: s.storageId,
        deviceId: idA,
        deviceName: 'A',
        sources: (k) => files[k],
        sinks: (k, {required resumeAt}) async =>
            sinks.putIfAbsent(k, MemorySink.new),
        batchDelay: Duration.zero,
      ),
    );
    expect(a2.engine.pendingOps(), isNotEmpty);
    expect(a2.hasPendingWork, isFalse); // SYNC-13-f: Telegram stays closed
    final flushed = a2.flush();
    await settle();
    expect(slept, isNotEmpty);
    expect(slept.first, const Duration(seconds: 3540));
    expect(c2.calls, before); // not one request before the end
    gate.complete();
    await flushed;
    expect(nowMs, greaterThanOrEqualTo(t0 + 3600 * 1000));
    expect(a2.stat('x'), isNotNull);
    expect(a2.engine.pendingOps(), isEmpty);
  });

  test('SYNC-13-f (adversary #116, 4): a stored pause from a clock that ran '
      'ahead is capped on open and stored capped at once', () async {
    final s = await create();
    final dbA = newDb();
    final idA = crypto.randomBytes(16);
    await open('A', s, db: dbA, deviceId: idA);
    await host.closeProfile('A');
    dbA.execute(
      "INSERT OR REPLACE INTO sync_state(key, value) VALUES ('flood_wait', ?)",
      [
        cborEncode({'u': nowMs + 30 * 86400 * 1000, 'n': 3600}),
      ],
    );
    sleepGate = Completer<void>(); // nothing goes out in this test
    final a2 = await open('A', s, db: dbA, deviceId: idA);
    final stored = cborDecode(
      dbA
              .select("SELECT value FROM sync_state WHERE key = 'flood_wait'")
              .single['value']
          as Uint8List,
    );
    expect(stored, {'u': nowMs + 3600 * 1000, 'n': 3600});
    expect(a2.scheduler.floodRemainingMs, 3600 * 1000);
    sleepGate!.complete();
  });

  test('SYNC-13-f (review А #116, 3): FLOOD_WAIT on the channel check at '
      'opening reaches the scheduler: it waits and asks again', () async {
    final s = await create();
    channel.injectFailure(const FloodWait(50), op: 'checkChannel');
    slept.clear();
    await open('A', s);
    await settle();
    expect(slept, contains(const Duration(seconds: 50)));
    expect(channel.calls['checkChannel'], 2);
  });

  test('SYNC-13-f (review А #116, 4): a FLOOD_WAIT that arrives while the '
      'profile closes is stored', () async {
    final s = await create();
    final dbA = newDb();
    final a = await open('A', s, db: dbA);
    await a.flush();
    final net = Completer<void>();
    channel
      ..latency = const Duration(milliseconds: 1)
      ..sleep = ((_) => net.future)
      ..injectFailure(const FloodWait(600), op: 'sendText');
    sleepThrows = _Crash();
    final t0 = nowMs;
    a.mkdirs('x');
    final flushed = a.flush().then((_) {}, onError: (Object _) {});
    await settle();
    final closing = host.closeProfile('A');
    await settle();
    net.complete(); // the answer comes inside the close
    await closing;
    await flushed;
    final stored = cborDecode(
      dbA
              .select("SELECT value FROM sync_state WHERE key = 'flood_wait'")
              .single['value']
          as Uint8List,
    );
    expect(stored, {'u': t0 + 600 * 1000, 'n': 600});
  });

  test('SYNC-13-f (review А #116, 6, 8): the app reads the pause before '
      'opening (floodPauseLeftMs); damaged bytes are no pause and the '
      'profile opens', () async {
    final s = await create();
    final dbA = newDb();
    final idA = crypto.randomBytes(16);
    await open('A', s, db: dbA, deviceId: idA);
    await host.closeProfile('A');
    expect(floodPauseLeftMs(dbA, nowMs: nowMs), 0);
    dbA.execute(
      "INSERT OR REPLACE INTO sync_state(key, value) VALUES ('flood_wait', ?)",
      [
        cborEncode({'u': nowMs + 90 * 1000, 'n': 90}),
      ],
    );
    expect(floodPauseLeftMs(dbA, nowMs: nowMs), 90 * 1000);
    // Review А of PR 116, note A: the clock was a month ahead when the
    // pause was stored. What is left is capped at the wait and stored
    // capped, so asking again later counts down (a background window that
    // waits for the pause would otherwise never open the profile).
    dbA.execute(
      "INSERT OR REPLACE INTO sync_state(key, value) VALUES ('flood_wait', ?)",
      [
        cborEncode({'u': nowMs + 30 * 86400 * 1000, 'n': 3600}),
      ],
    );
    expect(floodPauseLeftMs(dbA, nowMs: nowMs), 3600 * 1000);
    expect(floodPauseLeftMs(dbA, nowMs: nowMs + 3000 * 1000), 600 * 1000);
    expect(floodPauseLeftMs(dbA, nowMs: nowMs + 3600 * 1000), 0);
    dbA.execute("UPDATE sync_state SET value = ? WHERE key = 'flood_wait'", [
      Uint8List.fromList([0xff, 0x00, 0x13]),
    ]);
    expect(floodPauseLeftMs(dbA, nowMs: nowMs), 0);
    final a2 = await open('A', s, db: dbA, deviceId: idA);
    expect(a2.scheduler.floodRemainingMs, 0);
  });

  test('SYNC-13-f (review А #116, 5): a backend that re-checks on its own '
      'gets the scheduler as its pacer', () async {
    final s = await create();
    final paced = _PacedChecks(channel);
    final a = await open('A', s, on: paced);
    expect(paced.pacer, isNotNull);
    // During a pause the paced check waits.
    channel.injectFailure(const FloodWait(70), op: 'sendText');
    a.mkdirs('y');
    slept.clear();
    await a.flush();
    slept.clear();
    nowMs -= 10 * 1000; // inside the pause again
    await paced.pacer!(() async => ChannelCheck.fine);
    expect(slept, isNotEmpty);
  });

  test('FLOOD_WAIT met by a download pauses the journal records of the '
      'account too (INVARIANTS.md #23)', () async {
    final s = await create();
    final a = await open('A', s);
    await a.flush();
    files['f'] = MemorySource(patternBytes(300 * 1024, 5));
    a.putFile('f', 'f.bin');
    await a.runTransfers();
    a.download('f.bin', 'out');
    channel.injectFailure(const FloodWait(40), op: 'readRange');
    slept.clear();
    final gate = sleepGate = Completer<void>();
    final run = a.runTransfers();
    await settle();
    expect(slept, [const Duration(seconds: 40)]);
    // While the download waits, a record of the same account waits too.
    final sends = channel.calls['sendText'] ?? 0;
    a.mkdirs('later');
    final flushed = a.flush();
    await settle();
    expect(slept, [const Duration(seconds: 40), const Duration(seconds: 40)]);
    expect(channel.calls['sendText'] ?? 0, sends);
    gate.complete();
    await run;
    await flushed;
    expect(a.stat('later'), isNotNull);
    expect(sinks['out']!.bytes, hasLength(300 * 1024));
  });
}

final class _Crash implements Exception {}

/// Dies inside the first write once [crashDb] is set, after noting the
/// probe time the profile stored before it.
final class _CrashOnWrite extends InMemoryChannelBackend {
  _CrashOnWrite(this.inner) : super(random: null);
  final InMemoryChannelBackend inner;
  Database? crashDb;
  int? storedProbe;
  Uint8List? storedRaw;

  Future<T> _maybeCrash<T>(Future<T> Function() f) async {
    final db = crashDb;
    if (db != null) {
      crashDb = null;
      final row = db.select(
        "SELECT value FROM sync_state WHERE key = 'account_state'",
      );
      storedRaw = row.single['value'] as Uint8List;
      final m = cborDecode(storedRaw!)! as Map;
      storedProbe = m['p'] as int;
      throw _Crash();
    }
    return f();
  }

  @override
  Future<SentMessage> sendText(String text) =>
      _maybeCrash(() => inner.sendText(text));
  @override
  Future<SentMessage> sendPart(
    String fileName,
    int length,
    Stream<List<int>> bytes, {
    required Future<String> Function() caption,
  }) => _maybeCrash(
    () => inner.sendPart(fileName, length, bytes, caption: caption),
  );
  @override
  Future<SentMessage> sendDocumentMessage(
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) => _maybeCrash(
    () => inner.sendDocumentMessage(fileName, bytes, caption: caption),
  );
  @override
  Future<int> sendDocument(String n, Uint8List b, {String? caption}) =>
      _maybeCrash(() => inner.sendDocument(n, b, caption: caption));
  @override
  Future<List<ChannelEntry>> history({
    int afterId = 0,
    int limit = StorageChannel.batch,
  }) => inner.history(afterId: afterId, limit: limit);
  @override
  Future<List<ChannelEntry?>> getMessages(List<int> ids) =>
      inner.getMessages(ids);
  @override
  Future<Uint8List> downloadDocument(int id) => inner.downloadDocument(id);
  @override
  Future<int> documentSize(int id) => inner.documentSize(id);
  @override
  Future<Uint8List> readRange(int id, int o, int l) =>
      inner.readRange(id, o, l);
  @override
  Future<List<int>> pinnedMessages() => inner.pinnedMessages();
  @override
  Future<void> setPinned(int id, {required bool pinned}) =>
      inner.setPinned(id, pinned: pinned);
  @override
  Future<void> deleteMessages(List<int> ids) => inner.deleteMessages(ids);
  @override
  Future<void> editCaption(int id, String c) => inner.editCaption(id, c);
  @override
  Future<int> topMessageId() => inner.topMessageId();
  @override
  Stream<ChannelEntry> get newMessages => inner.newMessages;
  @override
  Stream<AccountSignal> get accountSignals => inner.accountSignals;
}

/// A backend that re-checks its channel on its own (like TDLib).
final class _PacedChecks extends _CrashOnWrite implements PacedChannelChecks {
  _PacedChecks(super.inner);
  Future<ChannelCheck> Function(Future<ChannelCheck> Function())? pacer;

  @override
  set checkPacer(
    Future<ChannelCheck> Function(Future<ChannelCheck> Function() check)? p,
  ) => pacer = p;
}
