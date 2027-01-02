// Channel checks (SYNC-13-b; INDEX_SYNC_SPEC.md 13; stage 3b), through the
// host as the app uses it: InMemoryChannelBackend says what Telegram says
// about the channel (auto-delete, protected content, rights, owner) and
// tells the client when it changes.
import 'dart:async';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

int writes(InMemoryChannelBackend c) =>
    [for (final op in InMemoryChannelBackend.writeOps) c.calls[op] ?? 0]
        .fold(0, (a, b) => a + b);

/// A check held by [checkGate] ends with [cut] (the connection is lost, or
/// the client closed). Not an error of the gate: that one does not cross
/// into the error zone of a profile's task.
final class CutCheck extends InMemoryChannelBackend {
  ChannelException? cut;

  @override
  Future<ChannelCheck> checkChannel() async {
    final held = checkGate != null;
    final c = await super.checkChannel();
    if (held && cut != null) throw cut!;
    return c;
  }
}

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
  StreamSubscription<HostEvent>? sub;

  setUp(() {
    channel = InMemoryChannelBackend(random: null);
    nowMs = channel.clock * 1000;
    slept.clear();
    sleepGate = null;
    host = CoreHost(
      crypto: crypto,
      nowMs: () => nowMs,
      sleep: (d) async {
        slept.add(d);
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

  Future<void> settle() async {
    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  List<ChannelCheckChanged> checks() =>
      events.whereType<ChannelCheckChanged>().toList();

  group('ChannelCheck', () {
    test('SYNC-13-b: every problem, in a fixed order; only «cannot pin» '
        'lets writes go on', () {
      expect(ChannelCheck.fine.problems, isEmpty);
      expect(ChannelCheck.fine.holdsWrites, isFalse);
      const all = ChannelCheck(
        isChannel: false,
        autoDeleteSeconds: 86400,
        protectedContent: true,
        isPublic: true,
        canPost: false,
        canEdit: false,
        canDelete: false,
        canPin: false,
      );
      expect(all.problems, ChannelProblem.values);
      for (final p in ChannelProblem.values) {
        expect(p.holdsWrites, p != ChannelProblem.cannotPin, reason: p.name);
      }
      expect(const ChannelCheck(canPin: false).holdsWrites, isFalse);
      expect(const ChannelCheck(autoDeleteSeconds: 1).holdsWrites, isTrue);
      // SYNC-13-d: a public channel holds writes too.
      expect(const ChannelCheck(isPublic: true).problems, [
        ChannelProblem.public,
      ]);
      expect(const ChannelCheck(isPublic: true).holdsWrites, isTrue);
      // Not owning the channel is a warning, not a problem.
      expect(const ChannelCheck(isOwner: false).problems, isEmpty);
    });
  });

  test('SYNC-13-b: a channel with auto-delete holds every write from the '
      'opening on, without a request; reading and downloads go on; fixed '
      '— the held records go out by themselves', () async {
    final s = await create();
    final a = await open('A', s);
    final before = patternBytes(300 * 1024, 1);
    files['old'] = MemorySource(before);
    a.putFile('old', 'Docs/old.bin');
    expect(await a.runTransfers(), 1);
    await a.flush();
    await host.closeProfile('A');

    // The owner turned auto-delete on while the app was closed.
    channel = channel.reopen()
      ..setCheck(const ChannelCheck(autoDeleteSeconds: 86400), signal: false);
    final b = await open('A2', await join());
    await settle();
    expect(checks().single.problems, [ChannelProblem.autoDelete]);
    expect(events.whereType<HostError>(), isEmpty);
    await b.sync();
    final w = writes(channel);

    b.mkdirs('New');
    await expectLater(b.flush(), throwsA(isA<ChannelUnfit>()));
    files['new'] = MemorySource(patternBytes(200 * 1024, 2));
    b.putFile('new', 'Docs/new.bin');
    b.download('Docs/old.bin', 'out');
    expect(await b.runTransfers(), 1); // only the download
    expect(Uint8List.fromList(sinks['out']!.bytes), before);
    await b.runMaintenance(unmeteredOrPc: true);
    await expectLater(b.snapshotNow(), throwsA(isA<ChannelUnfit>()));
    // Nothing reached Telegram: no probe as with a restriction.
    expect(writes(channel), w);
    expect(b.engine.pendingOps(), isNotEmpty);
    expect(b.hasPendingWork, isFalse);
    // Reading goes on.
    final other = channel.post('not a record');
    await b.sync();
    expect(b.engine.appliedUpto, greaterThanOrEqualTo(other));

    // Fixed: Telegram tells the client; the records go out.
    channel.setCheck(ChannelCheck.fine);
    await settle();
    expect(checks().last.problems, isEmpty);
    expect(b.hasPendingWork, isTrue);
    expect(await b.runTransfers(), 1);
    await b.flush();
    expect(b.engine.pendingOps(), isEmpty);
    expect(b.transfers.list(), isEmpty);
    expect(events.whereType<HostError>(), isEmpty);
  });

  test(
    'SYNC-13-b, SYNC-13-d: a storage whose channel became public (or '
    'is connected public) holds its writes, reading and downloads go '
    'on; made private again, the held records go out by themselves',
    () async {
      final s = await create();
      final a = await open('A', s);
      final before = patternBytes(100 * 1024, 3);
      files['old'] = MemorySource(before);
      a.putFile('old', 'Docs/old.bin');
      expect(await a.runTransfers(), 1);
      await a.flush();
      await host.closeProfile('A');

      // Connected while public (a public name given while it was closed).
      channel = channel.reopen()
        ..setCheck(const ChannelCheck(isPublic: true), signal: false);
      final b = await open('A2', await join());
      await settle();
      expect(checks().single.problems, [ChannelProblem.public]);
      // SYNC-13-e: a check that changed something is its own confirmation.
      expect(
        events.whereType<ChannelConfirmed>().where((e) => e.profile == 'A2'),
        isEmpty,
      );
      await b.sync();
      final w = writes(channel);
      b.mkdirs('New');
      await expectLater(b.flush(), throwsA(isA<ChannelUnfit>()));
      b.download('Docs/old.bin', 'out');
      expect(await b.runTransfers(), 1);
      expect(Uint8List.fromList(sinks['out']!.bytes), before);
      expect(writes(channel), w);
      expect(b.hasPendingWork, isFalse);

      // Private again: Telegram tells the client; the records go out.
      channel.setCheck(ChannelCheck.fine);
      await settle();
      expect(checks().last.problems, isEmpty);
      await b.flush();
      expect(b.engine.pendingOps(), isEmpty);
      expect(writes(channel), greaterThan(w));

      // Public again while open: held at once, without asking.
      channel.setCheck(const ChannelCheck(isPublic: true));
      await settle();
      expect(checks().last.problems, [ChannelProblem.public]);
      b.mkdirs('Later');
      await expectLater(b.flush(), throwsA(isA<ChannelUnfit>()));
      expect(events.whereType<HostError>(), isEmpty);
    },
  );

  test('SYNC-13-g: a change Telegram does not tell of (a public name set '
      'in another app, live record of 20.12.2026) is seen when the app asks '
      'again on its return to the screen: writes are held, and lifted the '
      'same way; calls while a check runs are dropped; a closed profile '
      'asks nothing', () async {
    final a = await open('A', await create());
    await settle();
    expect(channel.calls['checkChannel'], 1);

    channel.setCheck(const ChannelCheck(isPublic: true), signal: false);
    await settle();
    expect(checks(), isEmpty);
    expect(a.channelProblems, isEmpty);

    // Back on screen; a second return before the answer asks nothing more.
    nowMs += Profile.recheckMinMs;
    final gate = Completer<void>();
    channel.checkGate = gate.future;
    a.recheckChannel();
    a.recheckChannel();
    await settle();
    expect(checks(), isEmpty);
    gate.complete();
    channel.checkGate = null;
    await settle();
    expect(channel.calls['checkChannel'], 2);
    expect(checks().single.problems, [ChannelProblem.public]);
    a.mkdirs('Held');
    await expectLater(a.flush(), throwsA(isA<ChannelUnfit>()));

    // Private again, not told either: the next return lifts the hold and
    // the held record goes out by itself.
    channel.setCheck(ChannelCheck.fine, signal: false);
    nowMs += Profile.recheckMinMs;
    a.recheckChannel();
    await settle();
    expect(channel.calls['checkChannel'], 3);
    expect(checks().last.problems, isEmpty);
    await a.flush();
    expect(a.engine.pendingOps(), isEmpty);

    // No network: nothing changes, and the next return asks again.
    channel.online = false;
    channel.setCheck(const ChannelCheck(isPublic: true), signal: false);
    nowMs += Profile.recheckMinMs;
    a.recheckChannel();
    await settle();
    expect(checks(), hasLength(2));
    // A check that did not answer starts no wait (M1): asked again at once.
    channel.online = true;
    a.recheckChannel();
    await settle();
    expect(checks().last.problems, [ChannelProblem.public]);
    expect(events.whereType<HostError>(), isEmpty);

    final asked = channel.calls['checkChannel'];
    await host.closeProfile('A');
    a.recheckChannel();
    await settle();
    expect(channel.calls['checkChannel'], asked);
  });

  test('SYNC-13-g (review A of PR 125, M1): a return to the screen sooner '
      'than Profile.recheckMinMs after an answered check asks nothing; the '
      'bound is short, and a clock set back does not hold a check', () async {
    expect(Profile.recheckMinMs, inInclusiveRange(5000, 15000));
    final a = await open('A', await create());
    await settle();
    expect(channel.calls['checkChannel'], 1);
    // The window is activated again and again.
    for (var i = 0; i < 5; i++) {
      nowMs += 1000;
      a.recheckChannel();
      await settle();
    }
    expect(channel.calls['checkChannel'], 1);
    nowMs += Profile.recheckMinMs - 5000 - 1;
    a.recheckChannel();
    await settle();
    expect(channel.calls['checkChannel'], 1);
    nowMs += 1;
    channel.setCheck(const ChannelCheck(isPublic: true), signal: false);
    a.recheckChannel();
    await settle();
    expect(channel.calls['checkChannel'], 2);
    expect(checks().single.problems, [ChannelProblem.public]);
    // The bound counts from that answer.
    nowMs += Profile.recheckMinMs - 1;
    a.recheckChannel();
    await settle();
    expect(channel.calls['checkChannel'], 2);
    // A clock set back: asked, not held until the clock catches up.
    nowMs -= 3600 * 1000;
    a.recheckChannel();
    await settle();
    expect(channel.calls['checkChannel'], 3);
  });

  test('SYNC-13-g (review A of PR 125, M3): a check Telegram does not answer '
      '(TDLib holds a request while the device is offline) is no running '
      'task, the profile closes under it, and a late answer changes '
      'nothing', () async {
    final a = await open('A', await create());
    await settle();
    await a.sync();
    expect(a.isIdle, isTrue);
    final gate = Completer<void>();
    channel
      ..checkGate = gate.future
      ..setCheck(const ChannelCheck(isPublic: true), signal: false);
    nowMs += Profile.recheckMinMs;
    a.recheckChannel();
    await settle();
    expect(channel.calls['checkChannel'], 2);
    expect(a.isIdle, isTrue, reason: 'a hung check is not a task');
    // Returns meanwhile ask nothing more.
    nowMs += Profile.recheckMinMs;
    a.recheckChannel();
    await settle();
    expect(channel.calls['checkChannel'], 2);
    await host.closeProfile('A').timeout(const Duration(seconds: 5));
    gate.complete();
    await settle();
    expect(checks(), isEmpty);
    expect(events.whereType<HostError>(), isEmpty);
  });

  test('SYNC-13-g (review A of PR 125, M3): the check answers once the '
      'network is back, and the next return asks again', () async {
    final a = await open('A', await create());
    await settle();
    final gate = Completer<void>();
    channel
      ..checkGate = gate.future
      ..setCheck(const ChannelCheck(isPublic: true), signal: false);
    nowMs += Profile.recheckMinMs;
    a.recheckChannel();
    await settle();
    expect(checks(), isEmpty);
    gate.complete();
    channel.checkGate = null;
    await settle();
    expect(checks().single.problems, [ChannelProblem.public]);
    channel.setCheck(ChannelCheck.fine, signal: false);
    nowMs += Profile.recheckMinMs;
    a.recheckChannel();
    await settle();
    expect(checks().last.problems, isEmpty);
  });

  test('SYNC-13-b (review A of PR 125, M4; user 20.12.2026: «плашку без '
      'сети сейчас»): a channel last seen public is shown public after a '
      'restart without network; nothing is written and nothing is confirmed '
      'until a check of this opening answers, and only such an answer '
      'lifts it', () async {
    final s = await create();
    final db = newDb();
    final device = crypto.randomBytes(16);
    var a = await open('A', s, db: db, deviceId: device);
    await settle();
    // Fine: the record says so, and a restart shows nothing.
    expect(a.engine.sql.local('channel_check'), containsPair('u', false));
    channel.setCheck(const ChannelCheck(isPublic: true), signal: false);
    nowMs += Profile.recheckMinMs;
    a.recheckChannel();
    await settle();
    expect(checks().single.problems, [ChannelProblem.public]);
    // Local only, flags only: no ids, no names.
    final saved = a.engine.sql.local('channel_check') as Map;
    expect(saved['u'], isTrue);
    expect(saved.values.every((v) => v is bool || v is int), isTrue);
    await host.closeProfile('A');
    events.clear();

    // The app starts again without network: the check does not answer.
    // (Keys are read anew for every opening: closing wipes them.)
    var offline = channel.reopen()..online = false;
    a = await open(
      'A',
      await join(channel.reopen()),
      on: offline,
      db: db,
      deviceId: device,
    );
    await settle();
    expect(checks().single.problems, [ChannelProblem.public]);
    expect(checks().single.answered, isFalse);
    expect(a.channelProblems, [ChannelProblem.public]);
    expect(a.channelChecked, isFalse);
    expect(events.whereType<ChannelConfirmed>(), isEmpty);
    // Nothing is written on the word of the old check or against it.
    final w = writes(channel) + writes(offline);
    a.mkdirs('Held');
    await expectLater(a.flush(), throwsA(isA<ChannelException>()));
    expect(writes(channel) + writes(offline), w);
    expect(a.engine.pendingOps(), isNotEmpty);

    // The network is back and the channel is still public: told again, as
    // an answer this time (never as «confirmed fit»), writes held.
    offline.online = true;
    a.recheckChannel();
    await settle();
    expect(checks(), hasLength(2));
    expect(checks().last.problems, [ChannelProblem.public]);
    expect(checks().last.answered, isTrue);
    expect(events.whereType<ChannelConfirmed>(), isEmpty);
    expect(a.channelChecked, isTrue);
    await expectLater(a.flush(), throwsA(isA<ChannelUnfit>()));
    await host.closeProfile('A');
    events.clear();

    // Made private while the app was closed; started without network:
    // still shown public — only an answer of the server lifts it.
    channel.setCheck(ChannelCheck.fine, signal: false);
    offline = channel.reopen()..online = false;
    a = await open(
      'A',
      await join(channel.reopen()),
      on: offline,
      db: db,
      deviceId: device,
    );
    await settle();
    expect(checks().single.problems, [ChannelProblem.public]);
    expect(checks().single.answered, isFalse);
    offline.online = true;
    a.recheckChannel();
    await settle();
    expect(checks().last.problems, isEmpty);
    expect(checks().last.answered, isTrue);
    expect(a.channelChecked, isTrue);
    await a.flush();
    expect(a.engine.pendingOps(), isEmpty);
    expect(a.engine.sql.local('channel_check'), containsPair('u', false));
    await host.closeProfile('A');
    events.clear();

    // Last seen fit: a restart without network shows nothing.
    offline = channel.reopen()..online = false;
    a = await open(
      'A',
      await join(channel.reopen()),
      on: offline,
      db: db,
      deviceId: device,
    );
    await settle();
    expect(checks(), isEmpty);
    expect(a.channelProblems, isEmpty);
    await host.closeProfile('A');

    // A damaged record restores nothing; one that held no writes neither.
    for (final bad in <Object?>[
      null,
      'x',
      {'u': true},
      {...saved, 'a': -1},
      {...saved, 'p': 1},
      // Private, only the right to pin missing: writes were not held.
      {...saved, 'u': false, 'n': false, 'o': false},
    ]) {
      final g = AccountGuard(channel.reopen(), nowMs: () => nowMs);
      expect(g.restoreCheck(bad), isFalse, reason: '$bad');
      expect(g.channelProblems, isEmpty);
      await g.close();
    }
    final g = AccountGuard(channel.reopen(), nowMs: () => nowMs);
    expect(g.restoreCheck(saved), isTrue);
    expect(g.channelProblems, [ChannelProblem.public]);
    expect(g.channelHeld, isFalse, reason: 'a write asks first');
    expect(g.channelChecked, isFalse);
    await g.close();
  });

  test(
    'SYNC-13-b: a change while the profile is open (rights taken, '
    'protected content) is seen through the update, without asking',
    () async {
      final a = await open('A', await create());
      await settle();
      expect(checks(), isEmpty); // fine from the start: no event
      // SYNC-13-e (review A of PR 106): but the first answer confirms it,
      // once.
      expect(events.whereType<ChannelConfirmed>().map((e) => e.profile), ['A']);
      expect(a.channelChecked, isTrue);
      final asked = channel.calls['checkChannel'];
      expect(asked, 1);

      channel.setCheck(const ChannelCheck(canPost: false, canDelete: false));
      await settle();
      expect(checks().single.problems, [
        ChannelProblem.cannotPost,
        ChannelProblem.cannotDelete,
      ]);
      a.mkdirs('X');
      await expectLater(a.flush(), throwsA(isA<ChannelUnfit>()));

      // The same problems again: no new event.
      channel.setCheck(const ChannelCheck(canPost: false, canDelete: false));
      await settle();
      expect(checks(), hasLength(1));

      channel.setCheck(const ChannelCheck(protectedContent: true));
      await settle();
      expect(checks().last.problems, [ChannelProblem.protectedContent]);
      await expectLater(a.flush(), throwsA(isA<ChannelUnfit>()));
      expect(channel.calls['checkChannel'], asked);

      channel.setCheck(ChannelCheck.fine);
      await settle();
      await a.flush();
      expect(a.engine.pendingOps(), isEmpty);
    },
  );

  test(
    'SYNC-13-b: without the right to pin, writes go on and pinning is '
    'skipped; another device still finds keys.bin through the history',
    () async {
      final s = await create();
      channel.setCheck(const ChannelCheck(canPin: false), signal: false);
      final pinnedBefore = {...channel.pinned};
      final pins = channel.calls['pin'];
      final a = await open('A', s);
      await settle();
      expect(checks().single.problems, [ChannelProblem.cannotPin]);
      a.mkdirs('Docs');
      await a.flush();
      await a.snapshotNow();
      expect(a.engine.pendingOps(), isEmpty);
      expect(channel.pinned, pinnedBefore);
      expect(channel.calls['pin'], pins);
      expect(events.whereType<HostError>(), isEmpty);

      final b = await open('B', await join());
      await b.sync();
      expect(b.engine.stateHash(), a.engine.stateHash());
    },
  );

  test('SYNC-13-b: a foreign channel is no problem but the event says so '
      '(the interface warns that its owner can delete it)', () async {
    final s = await create();
    channel.setCheck(const ChannelCheck(isOwner: false), signal: false);
    final a = await open('A', s);
    await settle();
    final e = checks().single;
    expect(e.problems, isEmpty);
    expect(e.isOwner, isFalse);
    a.mkdirs('Docs');
    await a.flush();
    expect(a.engine.pendingOps(), isEmpty);
  });

  test('SYNC-13-b: a check that fails leaves the channel unchecked: the '
      'next write checks first and is held if the channel turned unfit '
      'without an update (review of PR 2)', () async {
    final s = await create();
    channel.online = false;
    final a = await open('A', s);
    await settle();
    expect(checks(), isEmpty);
    channel.online = true;
    // Unfit, and the client was not told.
    channel.setCheck(const ChannelCheck(autoDeleteSeconds: 60), signal: false);
    final w = writes(channel);
    a.mkdirs('Docs');
    await expectLater(a.flush(), throwsA(isA<ChannelUnfit>()));
    expect(writes(channel), w);
    expect(checks().single.problems, [ChannelProblem.autoDelete]);
    channel.setCheck(ChannelCheck.fine);
    await settle();
    await a.flush();
    expect(a.engine.pendingOps(), isEmpty);
  });

  test('SYNC-13-b (review A of PR 125, N1): a result by an update that '
      'comes before the check of the opening answers is no answered check: '
      'the restored banner stays, nothing is confirmed and no write goes '
      'out', () async {
    const public = ChannelCheck(isPublic: true);
    channel.setCheck(public, signal: false);
    // The last opening saw it public.
    final last = AccountGuard(channel.reopen(), nowMs: () => nowMs);
    await last.checkChannel();
    final saved = last.checkToMap();
    await last.close();
    final gate = Completer<void>();
    channel.checkGate = gate.future;
    final guard = AccountGuard(channel, nowMs: () => nowMs);
    var changed = 0, confirmed = 0, answered = 0;
    guard
      ..onChannelChanged = (() => changed++)
      ..onChannelConfirmed = (() => confirmed++)
      ..onChannelAnswered = () => answered++;
    expect(guard.restoreCheck(saved), isTrue);
    final opening = guard.checkChannel(); // as Profile._start does
    await settle();
    // An update of the chat arrives first; what the client remembers
    // still says «private». The server's answer will say «public».
    channel.setCheck(ChannelCheck.fine);
    channel.check = public;
    await settle();
    expect(guard.channelChecked, isFalse);
    expect(guard.channelProblems, [ChannelProblem.public]);
    expect([changed, confirmed, answered], [0, 0, 0]);
    final write = guard.sendText('μj1:queued');
    await settle();
    expect(writes(channel), 0);
    gate.complete();
    await opening;
    await expectLater(write, throwsA(isA<ChannelUnfit>()));
    expect(writes(channel), 0);
    expect(guard.channelChecked, isTrue);
    expect(guard.channelProblems, [ChannelProblem.public]);
    expect([changed, confirmed], [1, 0]);
    // Once checked, updates count at once.
    channel.setCheck(ChannelCheck.fine);
    await settle();
    expect(guard.channelProblems, isEmpty);
    expect(changed, 2);
    await guard.close();
  });

  test('SYNC-13-g: a new client under an open profile is not checked yet: a '
      'write waits for its answer, one of the client before does not count, '
      'the problems shown stay and are told again', () async {
    channel.setCheck(const ChannelCheck(isPublic: true), signal: false);
    final guard = AccountGuard(channel, nowMs: () => nowMs);
    var changed = 0, confirmed = 0;
    guard
      ..onChannelChanged = (() => changed++)
      ..onChannelConfirmed = () => confirmed++;
    await guard.checkChannel();
    expect([changed, confirmed], [1, 0]);
    final old = Completer<void>();
    channel.checkGate = old.future;
    final late = guard.checkChannel();
    await settle();
    guard.reopened();
    expect(guard.channelChecked, isFalse);
    expect(guard.channelProblems, [ChannelProblem.public]);
    final answer = Completer<void>();
    channel.checkGate = answer.future;
    old.complete();
    await late;
    expect(guard.channelChecked, isFalse);
    expect(guard.lookedAtMs, isNull);
    final write = guard.setPinned(1, pinned: true);
    await settle();
    expect(writes(channel), 0);
    answer.complete();
    await expectLater(write, throwsA(isA<ChannelUnfit>()));
    expect(writes(channel), 0);
    // Not «confirmed»: that is told as «fit».
    expect([changed, confirmed], [2, 0]);
    await guard.close();
  });

  test('SYNC-4.1-e: over a new client only the reader of the journal lets '
      'records out, and only having read from that client', () async {
    final guard = AccountGuard(channel, nowMs: () => nowMs);
    await guard.sendText('μj1:before');
    final before = guard.client;
    guard.reopened();
    await readWholeChannel(guard).drain<void>();
    await expectLater(guard.sendText('μj1:x'), throwsA(isA<ChannelError>()));
    expect(guard.readToEnd(before), isFalse);
    await expectLater(guard.sendText('μj1:x'), throwsA(isA<ChannelError>()));
    expect(guard.readToEnd(guard.client), isTrue);
    await guard.sendText('μj1:x');
    expect(channel.messages.map((e) => e.text), ['μj1:before', 'μj1:x']);
    await guard.close();
  });

  test('SYNC-13-b: a write before the first check answers waits for it '
      'and is held if the channel is unfit (review of PR 2: records left '
      'from the last session)', () async {
    channel.setCheck(
      const ChannelCheck(autoDeleteSeconds: 3600),
      signal: false,
    );
    final gate = Completer<void>();
    channel.checkGate = gate.future;
    final guard = AccountGuard(channel, nowMs: () => nowMs);
    final opening = guard.checkChannel(); // as Profile._start does
    final write = guard.sendText('μj1:left over');
    await settle();
    expect(writes(channel), 0);
    gate.complete();
    await opening;
    await expectLater(write, throwsA(isA<ChannelUnfit>()));
    expect(writes(channel), 0);
    // Without any check started, the write starts one itself.
    final fresh = AccountGuard(channel.reopen(), nowMs: () => nowMs);
    await expectLater(fresh.sendText('μj1:x'), throwsA(isA<ChannelUnfit>()));
    await guard.close();
    await fresh.close();
  });

  // N1 of the review of PR 176 (INVARIANTS.md #31, #32).
  for (final (error, naps) in <(ChannelException, int)>[
    (const ChannelError(0, 'client closed'), 0),
    (const NetworkError('no connection'), 1),
  ]) {
    test('SYNC-13-g: a record waits for the check and the check ends with '
        '${error.runtimeType}: repeated after a pause $naps times, stays '
        'queued and goes out', () async {
      channel = CutCheck()..cut = error;
      final s = await create();
      final made = writes(channel);
      final gate = Completer<void>();
      channel.checkGate = gate.future;
      final a = await open('A', s);
      a.mkdirs('Docs');
      final sent = a.flush();
      if (naps == 0) {
        unawaited(expectLater(sent, throwsA(isA<ChannelError>())));
      }
      await settle();
      expect(writes(channel), made);
      expect(a.engine.pendingOps(), isNotEmpty);
      slept.clear();
      gate.complete();
      channel.checkGate = null;
      if (naps > 0) await sent;
      await settle();
      expect(slept, hasLength(naps));
      expect(a.engine.pendingOps(), naps == 0 ? isNotEmpty : isEmpty);
      await a.flush();
      expect(a.engine.pendingOps(), isEmpty);
    });
  }

  test('SYNC-13-g: the check of a client closed meanwhile fails: a write '
      'over the new client is no failure for good', () async {
    final guard = AccountGuard(channel, nowMs: () => nowMs);
    final old = Completer<void>();
    channel.checkGate = old.future;
    final write = expectLater(
      guard.sendPart('a', 0, const Stream.empty(), caption: () async => ''),
      throwsA(isA<NetworkError>()),
    );
    await settle();
    guard.reopened();
    old.completeError(const ChannelError(0, 'client closed'));
    await write;
    await guard.close();
  });

  test('SYNC-13-b: an answer to an older check does not overwrite a newer '
      'update (review of PR 2)', () async {
    final s = await create();
    final a = await open('A', s);
    await settle();
    // A slow check is in flight while the update arrives.
    channel.latency = const Duration(milliseconds: 20);
    final slow = a.guard.checkChannel();
    channel.setCheck(const ChannelCheck(autoDeleteSeconds: 60));
    // The slow answer was the channel before the update... but the fake
    // answers with the current state; make it stale by hand:
    channel.check = ChannelCheck.fine;
    await slow;
    channel.latency = Duration.zero;
    expect(a.guard.channelHeld, isTrue);
  });

  test('SYNC-13-b: ChannelUnfit names the problems', () {
    final e = ChannelUnfit([ChannelProblem.autoDelete]);
    expect(e.problems, [ChannelProblem.autoDelete]);
    expect(e, isA<ChannelException>());
  });
}
