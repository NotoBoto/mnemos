// The Telegram client in the background (requirements 3.7; INVARIANTS.md
// #31, #32; docs/ARCHITECTURE.md 10, «Клиент TDLib в фоне»): closed a
// minute after the app left the screen once nothing runs, opened again on
// return; the profile, its keys and the screens do not notice.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/background_close.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/parkable_backend.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profile_opener.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/core/sessions.dart';
import 'package:mnemos/src/first_run/first_run_providers.dart';
import 'package:mnemos/src/first_run/telegram_session.dart';
import 'package:mnemos/src/lock/app_lock.dart';
import 'package:mnemos/src/lock/lock_providers.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart' show ConnectionSource;
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:sqlite3/sqlite3.dart';

import 'first_run/fakes.dart' show FakeSession;
import 'first_run/first_run_screen_test.dart' as wizard;
import 'lock/fake_hasher.dart';
import 'support.dart';

late CryptoPrimitives crypto;

const password = 'correct horse battery';

Uint8List pw(String s) => Uint8List.fromList(utf8.encode(s));

KeysService fastKeys() => KeysService(
  crypto,
  opsLimit: KeysFormat.minOpsLimit,
  memLimitKiB: KeysFormat.minMemLimitKiB,
);

/// One Telegram client over a channel. Like TDLib: without a connection a
/// request is held, not refused, and closing the client cuts it.
final class FakeClient extends InMemoryChannelBackend
    implements ConnectionSource, PacedChannelChecks {
  FakeClient({super.chatId});

  /// The client after this one, over the same channel.
  FakeClient next() => FakeClient(chatId: chatId)
    ..clock = clock
    ..lastId = lastId
    ..check = check
    ..messages.addAll(messages)
    ..documents.addAll(documents)
    ..pinned.addAll(pinned)
    ..serviceMessages.addAll(serviceMessages);

  final _conn = StreamController<bool>.broadcast(sync: true);
  final _cut = Completer<void>();
  Completer<void>? _held;
  bool closed = false;
  final log = <String>[];

  @override
  bool get offline => _held != null;
  @override
  Stream<bool> get offlineChanges => _conn.stream;
  @override
  set checkPacer(Object? pacer) {}

  void setOffline({required bool on}) {
    if (on) {
      _held ??= Completer<void>();
    } else {
      _held?.complete();
      _held = null;
    }
    _conn.add(on);
  }

  Future<void> _wait(String op) async {
    log.add(op);
    await Future.any([_held?.future ?? Future<void>.value(), _cut.future]);
    if (closed) throw const NetworkError('backend closed');
  }

  @override
  Future<SentMessage> sendText(String text) async {
    await _wait('sendText');
    return super.sendText(text);
  }

  @override
  Future<List<ChannelEntry>> history({
    int afterId = 0,
    int limit = StorageChannel.batch,
  }) async {
    await _wait('history');
    return super.history(afterId: afterId, limit: limit);
  }

  @override
  Future<void> close() async {
    closed = true;
    if (!_cut.isCompleted) _cut.complete();
    await super.close();
  }
}

/// Opens a profile the way the real opener does, over [FakeClient]s.
final class FakeOpener implements ProfileOpener {
  FakeOpener(this.keys);
  final ProfileKeyStore keys;

  /// Every client made, in order; never two open at once.
  final clients = <FakeClient>[];
  final dbs = <Database>[];
  late OpenedStorage made;
  late FakeClient _first;

  /// Set: an opening of a client waits for it.
  Completer<void>? hold;

  /// Openings that fail before one works.
  int failures = 0;
  Object failure = const SessionLost('LoginPhone');

  FakeClient get now => clients.last;
  int get open => clients.where((c) => !c.closed).length;

  Future<void> make() async {
    _first = FakeClient(chatId: -11);
    made = await createStorage(
      crypto: crypto,
      channel: _first,
      password: pw(password),
      keysService: fastKeys(),
    );
    made.recoveryKey!.dispose();
  }

  Future<FakeClient> _client() async {
    await hold?.future;
    if (failures > 0) {
      failures--;
      throw failure;
    }
    if (open != 0) throw StateError('one client per TDLib folder');
    final c = (clients.isEmpty ? _first : clients.last).next();
    clients.add(c);
    return c;
  }

  @override
  Future<bool> checkStrict(ProfileRecord r, Uint8List password) async => false;

  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    required bool unattended,
    AcceptedKeys? loginKeys,
    StrictSecret? secret,
  }) async {
    if (r.strict && secret == null) throw ProfileLocked(r);
    final client = await _client();
    final KeyRing ring;
    if (r.strict) {
      final o = await openStorage(
        crypto: crypto,
        channel: client,
        password: secret!.password,
        keysService: fastKeys(),
      );
      ring = o.keys;
    } else {
      ring = (await keys.loadMasters(r.id))!;
    }
    final db = sqlite3.openInMemory();
    dbs.add(db);
    return ProfileConfig(
      id: r.id,
      db: db,
      sqlite: sqlite3,
      backend: ParkableBackend(client, _client),
      keys: ring,
      storageId: made.storageId,
      deviceId: r.deviceId,
      deviceName: 'test',
      sources: (_) => null,
      sinks: (k, {required resumeAt}) async => MemorySink(),
      batchDelay: Duration.zero,
      loginKeys: AcceptedKeys(
        hash: made.keysHash,
        keyVersion: made.keys.currentVersion,
      ),
    );
  }
}

ProfileRecord recordOf(String id, {bool strict = false}) => ProfileRecord(
  id: id,
  name: id,
  chatId: -11,
  storageId: Uint8List(16),
  deviceId: Uint8List(16),
  strict: strict,
);

const idA = 'p-0000000a';
const idB = 'p-0000000b';

void main() {
  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
    wizard.crypto = crypto;
  });

  group('ParkableBackend', () {
    late FakeClient first;
    late List<FakeClient> made;
    late ParkableBackend b;
    Completer<void>? hold;

    setUp(() {
      first = FakeClient();
      made = [first];
      hold = null;
      b = ParkableBackend(first, () async {
        expect(made.last.closed, isTrue, reason: 'never two at once');
        await hold?.future;
        made.add(made.last.next());
        return made.last;
      });
    });
    tearDown(() => b.close());

    test('parked: the client is closed, requests fail for good at once; '
        'woken: a new one, requests wait for it', () async {
      await b.park();
      expect(first.closed, isTrue);
      await expectLater(b.history(), throwsA(isA<ChannelError>()));
      await expectLater(b.checkChannel(), throwsA(isA<ChannelError>()));
      hold = Completer();
      final woken = b.wake();
      var answered = false;
      final read = b.history().then((_) => answered = true);
      await pumpEventQueue();
      expect(answered, isFalse);
      hold!.complete();
      await woken;
      await read;
      expect(made, hasLength(2));
    });

    test('a request the closing cuts is a ChannelError: the scheduler does '
        'not repeat it; a real network error stays one', () async {
      first.injectFailure(const NetworkError());
      await expectLater(b.topMessageId(), throwsA(isA<NetworkError>()));
      first.setOffline(on: true);
      final send = expectLater(b.sendText('a'), throwsA(isA<ChannelError>()));
      await pumpEventQueue();
      await b.park();
      await send;
    });

    test('SYNC-4.1-e: after a wake no record goes out before the channel is '
        'read to its end', () async {
      await b.sendText('before');
      await b.park();
      made.last.post('from another device');
      await b.wake();
      await expectLater(b.sendText('late'), throwsA(isA<ChannelError>()));
      final page = await b.history();
      expect(page.map((e) => e.text), ['before', 'from another device']);
      await expectLater(b.sendText('late'), throwsA(isA<ChannelError>()));
      expect(await b.history(afterId: page.last.id), isEmpty);
      await b.sendText('now');
      expect(made.last.messages.last.text, 'now');
    });

    test('the streams go on over the new client', () async {
      final texts = <String?>[];
      final account = <AccountStatus>[];
      final offline = <bool>[];
      final subs = [
        b.newMessages.listen((e) => texts.add(e.text)),
        b.accountSignals.listen((s) => account.add(s.status)),
        b.offlineChanges.listen(offline.add),
      ];
      await pumpEventQueue();
      first.post('one');
      await pumpEventQueue();
      await b.park();
      await b.wake();
      made.last
        ..post('two')
        ..setOffline(on: true)
        ..endSession();
      await pumpEventQueue();
      expect(texts, ['one', 'two']);
      expect(account, [AccountStatus.sessionEnded]);
      expect(offline, [true]);
      for (final s in subs) {
        await s.cancel();
      }
    });

    test('quick changes end in the last one, one client at a time', () async {
      unawaited(b.park());
      final w1 = b.wake();
      unawaited(w1.then((_) {}, onError: (_) {}));
      unawaited(b.park());
      unawaited(b.wake());
      unawaited(b.park());
      await b.wake();
      await b.history();
      expect(made.where((c) => !c.closed), hasLength(1));
      hold = Completer();
      unawaited(b.park());
      final w2 = b.wake();
      await pumpEventQueue();
      final parked = b.park();
      hold!.complete();
      await w2.then((_) {}, onError: (_) {});
      await parked;
      expect(made.where((c) => !c.closed), isEmpty);
    });

    for (final state in ['open', 'parked', 'closing', 'opening']) {
      test('close while $state leaves no client', () async {
        if (state != 'open') {
          final p = b.park();
          if (state != 'closing') await p;
        }
        if (state == 'opening') {
          hold = Completer();
          unawaited(b.wake());
          await pumpEventQueue();
        }
        final closing = b.close();
        hold?.complete();
        await closing;
        expect(made.where((c) => !c.closed), isEmpty);
        await b.wake();
        expect(made.where((c) => !c.closed), isEmpty);
        await expectLater(b.history(), throwsA(isA<ChannelError>()));
      });
    }

    test('a passing failure of the opening is tried once more', () async {
      var tries = 0;
      final c = ParkableBackend(FakeClient(), () async {
        if (tries++ == 0) throw const FileSystemException('busy');
        return FakeClient();
      });
      await c.park();
      await c.wake();
      expect(tries, 2);
      await c.close();
    });
  });

  group('sessions', () {
    late CoreHost host;
    late ProfileSessions sessions;
    late FakeOpener opener;
    late List<String> failed;
    late Profile p;
    Completer<void>? pause;

    setUp(() async {
      pause = null;
      opener = FakeOpener(ProfileKeyStore(MemoryKeyVault(), crypto));
      await opener.make();
      await opener.keys.saveMasters(idA, opener.made.keys, strict: false);
      host = CoreHost(crypto: crypto, sleep: (_) async => pause?.future);
      final store = SettingsStore(MemorySettingsFile());
      await store.load();
      failed = [];
      sessions = ProfileSessions(
        host: host,
        settings: store,
        onAccountState: (_) {},
        onWakeFailed: failed.add,
      );
      p = await sessions.openProfile(
        recordOf(idA),
        await opener.config(recordOf(idA), unattended: false),
        isDefault: true,
      );
      await p.flush();
      await pumpEventQueue();
      expect(p.isIdle, isTrue);
    });
    tearDown(() async {
      await sessions.closeAll(keysWait: Duration.zero);
      expect(opener.open, 0);
      sessions.dispose();
      await host.dispose();
      for (final d in opener.dbs) {
        d.close();
      }
    });

    Future<void> until(bool Function() done) async {
      for (var i = 0; i < 2000 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(done(), isTrue);
    }

    test('idle: closed at once, the profile stays open; back: a new client, '
        'what came meanwhile is read', () async {
      sessions.wentAway();
      await until(() => opener.open == 0);
      expect(sessions[idA]!.profile, same(p));
      // Another device renames a setting: one record in the channel.
      final other = await host.openProfile((ProfileConfig c) {
        return ProfileConfig(
          id: 'other',
          db: c.db,
          sqlite: c.sqlite,
          backend: c.backend,
          keys: c.keys,
          storageId: c.storageId,
          deviceId: crypto.randomBytes(16),
          deviceName: 'other',
          sources: c.sources,
          sinks: c.sinks,
          batchDelay: Duration.zero,
          loginKeys: c.loginKeys,
        );
      }(await opener.config(recordOf(idA), unattended: true)));
      other.mkdirs('с другого устройства');
      await other.flush();
      await host.closeProfile('other');
      sessions.cameBack();
      await until(
        () => p.list('').any((n) => n.name == 'с другого устройства'),
      );
      expect(opener.open, 1);
      expect(failed, isEmpty);
    });

    test('a task is waited for and the client closes right after it', () async {
      final gate = Completer<void>();
      opener.now
        ..latency = const Duration(milliseconds: 1)
        ..sleep = (_) => gate.future;
      p.mkdirs('папка');
      sessions.wentAway();
      await pumpEventQueue();
      expect(opener.open, 1);
      opener.now.latency = Duration.zero;
      gate.complete();
      await until(() => opener.open == 0);
      expect(p.isIdle, isTrue);
      expect(opener.now.log, contains('sendText'));
    });

    test('a task that began between the signal and the closing keeps the '
        'client', () async {
      final first = Completer<void>(), second = Completer<void>();
      var gate = first;
      opener.now
        ..latency = const Duration(milliseconds: 1)
        ..sleep = (_) => gate.future;
      unawaited(p.sync());
      // Told before the sessions are: the next task starts at once.
      unawaited(
        p.whenIdle().then((_) {
          gate = second;
          return p.sync();
        }),
      );
      sessions.wentAway();
      await pumpEventQueue();
      first.complete();
      await pumpEventQueue();
      expect(p.isIdle, isFalse);
      expect(opener.open, 1);
      second.complete();
      await until(() => opener.open == 0);
    });

    test('back while a task still runs: nothing closes', () async {
      final gate = Completer<void>();
      opener.now
        ..latency = const Duration(milliseconds: 1)
        ..sleep = (_) => gate.future;
      final sync = p.sync();
      sessions.wentAway();
      await pumpEventQueue();
      sessions.cameBack();
      gate.complete();
      await sync;
      await pumpEventQueue();
      expect(opener.clients, hasLength(1));
      expect(opener.open, 1);
    });

    for (final when in ['before', 'after']) {
      test('no connection, lost $when the minute is over: work that cannot '
          'go on is not waited for; its record goes out once after the '
          'return, after the channel is read', () async {
        if (when == 'before') opener.now.setOffline(on: true);
        final gate = Completer<void>();
        if (when == 'after') {
          opener.now
            ..latency = const Duration(milliseconds: 1)
            ..sleep = (_) => gate.future;
        }
        p.mkdirs('без сети');
        await pumpEventQueue();
        expect(p.isIdle, isFalse);
        sessions.wentAway();
        await pumpEventQueue();
        if (when == 'after') {
          expect(opener.open, 1);
          opener.now.setOffline(on: true);
          gate.complete();
        }
        await until(() => opener.open == 0 && p.isIdle);
        expect(p.hasPendingWork, isTrue);
        sessions.cameBack();
        await until(() => opener.open == 1 && !p.hasPendingWork);
        final log = opener.now.log;
        expect(log.where((e) => e == 'sendText'), hasLength(1));
        expect(log.indexOf('history'), lessThan(log.indexOf('sendText')));
        expect(p.list('').map((n) => n.name), contains('без сети'));
      });
    }

    for (final (seconds, closes) in [(3600, true), (5, false)]) {
      test('SYNC-13-f: a FLOOD_WAIT pause of $seconds s that begins when the '
          'app is away ${closes ? 'closes' : 'does not close'} the '
          'client', () async {
        pause = Completer<void>(); // the host's pauses last
        final gate = Completer<void>();
        opener.now
          ..latency = const Duration(milliseconds: 1)
          ..sleep = (_) => gate.future;
        unawaited(p.sync().then((_) {}, onError: (_) {}));
        sessions.wentAway();
        await pumpEventQueue();
        expect(opener.open, 1);
        opener.now
          ..injectFailure(FloodWait(seconds))
          ..latency = Duration.zero;
        gate.complete();
        await until(() => p.scheduler.floodRemainingMs > 0);
        if (closes) {
          await until(() => opener.open == 0);
        } else {
          await pumpEventQueue();
          expect(opener.open, 1);
        }
      });
    }

    test('a password change is waited for; offline it ends with an error '
        'and the profile goes on', () async {
      final gate = Completer<void>();
      opener.now
        ..latency = const Duration(milliseconds: 1)
        ..sleep = (_) => gate.future;
      final change = p.changePassword(
        pw('another good password'),
        keysService: fastKeys(),
      );
      sessions.wentAway();
      await pumpEventQueue();
      expect(opener.open, 1);
      opener.now.latency = Duration.zero;
      gate.complete();
      expect(await change, KeysUpdateResult.done);
      await until(() => opener.open == 0);

      sessions.cameBack();
      await until(() => opener.open == 1 && p.isIdle);
      opener.now.setOffline(on: true);
      final cut = expectLater(
        p.changePassword(pw('a third good password'), keysService: fastKeys()),
        throwsA(isA<ChannelException>()),
      );
      await pumpEventQueue();
      sessions.wentAway();
      await until(() => opener.open == 0);
      await cut;
      sessions.cameBack();
      await until(() => opener.open == 1 && p.isIdle);
      // The password in force is still the second one; a change works.
      expect(await p.checkPassword(pw('another good password')), isTrue);
      expect(
        await p.changePassword(
          pw('a third good password'),
          keysService: fastKeys(),
        ),
        KeysUpdateResult.done,
      );
    });

    test('a profile opened while the app is away closes its client too; the '
        'one left has none', () async {
      sessions.wentAway();
      await until(() => opener.open == 0);
      await sessions.closeProfile(idA);
      await opener.keys.saveMasters(idB, opener.made.keys, strict: false);
      await sessions.openProfile(
        recordOf(idB),
        await opener.config(recordOf(idB), unattended: true),
        isDefault: true,
      );
      await until(() => opener.open == 0);
      sessions.cameBack();
      await until(() => opener.open == 1);
    });

    test('back while it is closing: a new client after the old one is '
        'closed', () async {
      for (var i = 0; i < 5; i++) {
        sessions
          ..wentAway()
          ..cameBack();
      }
      await until(() => opener.open == 1 && p.isIdle);
      await p.sync();
      expect(failed, isEmpty);
    });

    test('a client that does not open again is told', () async {
      sessions.wentAway();
      await until(() => opener.open == 0);
      opener.failures = 2;
      sessions.cameBack();
      await until(() => failed.isNotEmpty);
      expect(failed, [idA]);
      expect(p.isIdle, isTrue);
    });

    test('the keys of a closed profile are wiped while its client is closed, '
        'and not before', () async {
      final ring = p.engine.keys;
      sessions.wentAway();
      await until(() => opener.open == 0);
      expect(() => ring.master(1), returnsNormally);
      await sessions.closeProfile(idA);
      expect(() => ring.master(1), throwsA(anything));
      sessions.cameBack();
      await pumpEventQueue();
      expect(opener.open, 0);
    });
  });

  group('the app', () {
    late FakeOpener opener;
    late ProviderContainer c;
    late ProfileSessions sessions;

    Future<void> until(WidgetTester tester, bool Function() done) async {
      for (var i = 0; i < 600 && !done(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 5));
      }
      expect(done(), isTrue);
      await tester.pumpAndSettle();
    }

    Future<void> start(
      WidgetTester tester, {
      bool strict = false,
      bool pin = false,
      bool second = false,
      UiPlatform platform = UiPlatform.android,
    }) async {
      final vault = MemoryKeyVault();
      opener = FakeOpener(ProfileKeyStore(vault, crypto));
      await tester.runAsync(() async {
        await opener.make();
        for (final id in [if (!strict) idA, if (second) idB]) {
          await opener.keys.saveMasters(id, opener.made.keys, strict: false);
        }
        if (pin) {
          final lock = AppLock(
            vault: vault,
            hasher: FakeHasher(),
            random: crypto.randomBytes,
          );
          await lock.load();
          await lock.setSecret(LockKind.pin, pw('123456'));
        }
      });
      await pumpApp(
        tester,
        platform: platform,
        vault: vault,
        profiles: MemoryProfilesFile(
          ProfileList([
            recordOf(idA, strict: strict),
            if (second) recordOf(idB),
          ], defaultId: idA),
        ),
        overrides: [
          cryptoProvider.overrideWith((ref) async => crypto),
          lockHasherProvider.overrideWith((ref) async => FakeHasher()),
          telegramBuildProvider.overrideWithValue(
            const TelegramBuild(apiId: 1, apiHash: 'test', testDc: true),
          ),
          profileOpenerProvider.overrideWith((ref) async => opener),
          supportDirProvider.overrideWithValue('no-support-dir'),
        ],
      );
      c = ProviderScope.containerOf(tester.element(find.byType(MnemosApp)));
      await until(tester, () => c.read(sessionsProvider).hasValue);
      sessions = c.read(sessionsProvider).value!;
      addTearDown(() {
        for (final d in opener.dbs) {
          d.close();
        }
      });
      if (pin) {
        await until(tester, () => c.read(appLockProvider).hasValue);
        await tester.runAsync(
          () => c.read(appLockProvider).value!.unlock(pw('123456')),
        );
        await tester.pumpAndSettle();
      }
      if (strict) {
        final field = find.byKey(const ValueKey('profile-unlock-field'));
        await until(tester, () => field.evaluate().isNotEmpty);
        await tester.enterText(field, password);
        await tester.tap(find.byKey(const ValueKey('profile-unlock')));
      }
      await until(tester, () => sessions[idA]?.profile.isIdle ?? false);
    }

    Future<void> end(WidgetTester tester) async {
      var closed = false;
      unawaited(
        sessions
            .closeAll(keysWait: Duration.zero)
            .whenComplete(() => closed = true),
      );
      await until(tester, () => closed);
      expect(opener.open, 0);
    }

    void go(WidgetTester tester, List<AppLifecycleState> states) {
      states.forEach(tester.binding.handleAppLifecycleStateChanged);
    }

    void hide(WidgetTester tester) => go(tester, const [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]);
    void show(WidgetTester tester) => go(tester, const [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);

    /// Away for the whole minute, until no client is open.
    Future<void> away(WidgetTester tester) async {
      hide(tester);
      await tester.pump(BackgroundClose.after);
      await until(tester, () => opener.open == 0);
    }

    final gate = find.byKey(const ValueKey('sec-current'));

    testWidgets('a minute away closes the client; back: the screen, the text '
        'typed in it and its place are as they were from the first frame', (
      tester,
    ) async {
      await start(tester);
      c.read(routerProvider).go('/more/settings/change-password');
      await tester.pumpAndSettle();
      await tester.enterText(gate, 'недописанный пар');
      final state = tester.state(gate);
      await away(tester);
      expect(sessions[idA], isNotNull);
      opener.hold = Completer<void>();
      show(tester);
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.state(gate), same(state));
        expect(
          tester.widget<TextField>(gate).controller!.text,
          'недописанный пар',
        );
        expect(find.byType(CircularProgressIndicator), findsNothing);
      }
      opener.hold!.complete();
      opener.hold = null;
      await until(tester, () => opener.open == 1);
      expect(tester.state(gate), same(state));
      // And it works over the new client.
      await tester.enterText(gate, password);
      await tester.tap(find.byKey(const ValueKey('sec-current-check')));
      await until(tester, () => gate.evaluate().isEmpty);
      await end(tester);
    });

    testWidgets('scrolling stays; the banner of the channel does not blink', (
      tester,
    ) async {
      await start(tester);
      c.read(routerProvider).go('/more/settings');
      await tester.pumpAndSettle();
      opener.now.setCheck(const ChannelCheck(autoDeleteSeconds: 60));
      final banner = find.byKey(const ValueKey('channel-notice'));
      await until(tester, () => banner.evaluate().isNotEmpty);
      await tester.drag(find.byType(Scrollable).last, const Offset(0, -300));
      await tester.pumpAndSettle();
      final at = tester
          .state<ScrollableState>(find.byType(Scrollable).last)
          .position
          .pixels;
      expect(at, greaterThan(0));
      await away(tester);
      show(tester);
      for (var i = 0; i < 100; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 2)),
        );
        await tester.pump(const Duration(milliseconds: 16));
        expect(banner, findsOneWidget);
      }
      expect(opener.open, 1);
      expect(
        tester
            .state<ScrollableState>(find.byType(Scrollable).last)
            .position
            .pixels,
        at,
      );
      await end(tester);
    });

    testWidgets('back before the minute is over, again and again: the same '
        'client', (tester) async {
      await start(tester);
      for (var i = 0; i < 5; i++) {
        hide(tester);
        await tester.pump(BackgroundClose.after - const Duration(seconds: 1));
        show(tester);
        await tester.pump(const Duration(seconds: 2));
      }
      await tester.pump(const Duration(minutes: 5));
      expect(opener.clients, hasLength(1));
      expect(opener.open, 1);
      await end(tester);
    });

    testWidgets('PC: a window that is not active, but visible, keeps the '
        'client; a minimised one does not', (tester) async {
      await start(tester, platform: UiPlatform.windows);
      go(tester, const [AppLifecycleState.inactive]);
      await tester.pump(const Duration(minutes: 3));
      expect(opener.open, 1);
      go(tester, const [AppLifecycleState.hidden]);
      await tester.pump(BackgroundClose.after);
      await until(tester, () => opener.open == 0);
      go(tester, const [AppLifecycleState.inactive, AppLifecycleState.resumed]);
      await until(tester, () => opener.open == 1);
      await end(tester);
    });

    testWidgets('CRYPTO_SPEC.md 10: a strict profile without an app lock asks '
        'no password on return; its key is the same one', (tester) async {
      await start(tester, strict: true);
      final ring = sessions[idA]!.profile.engine.keys;
      await away(tester);
      expect(() => ring.master(1), returnsNormally);
      show(tester);
      await until(tester, () => opener.open == 1);
      expect(find.byKey(const ValueKey('profile-locked')), findsNothing);
      expect(sessions[idA]!.profile.engine.keys, same(ring));
      await end(tester);
    });

    testWidgets('a strict profile locked while its client is closed: the key '
        'is wiped then, no client opens, the password is asked', (
      tester,
    ) async {
      await start(tester, strict: true, pin: true);
      final ring = sessions[idA]!.profile.engine.keys;
      await away(tester);
      c.read(appLockProvider).value!.lock();
      await until(tester, () => sessions[idA] == null);
      expect(() => ring.master(1), throwsA(anything));
      show(tester);
      for (var i = 0; i < 20; i++) {
        await until(tester, () => true);
        expect(opener.open, 0);
      }
      await tester.runAsync(
        () => c.read(appLockProvider).value!.unlock(pw('123456')),
      );
      final locked = find.byKey(const ValueKey('profile-locked'));
      await until(tester, () => locked.evaluate().isNotEmpty);
      await end(tester);
    });

    testWidgets('the current profile changed while its client is closed: the '
        'other opens, one client', (tester) async {
      await start(tester, second: true);
      await away(tester);
      unawaited(c.read(profilesProvider.notifier).setDefault(idB));
      await until(tester, () => sessions[idB] != null);
      expect(sessions[idA], isNull);
      // Away still: the client of the new one closes as well.
      await until(tester, () => opener.open == 0);
      show(tester);
      await until(tester, () => opener.open == 1);
      await end(tester);
    });

    testWidgets('the session ended meanwhile: «Войти снова», as at a start', (
      tester,
    ) async {
      await start(tester);
      await away(tester);
      opener.failures = 3;
      show(tester);
      final again = find.byKey(const ValueKey('startup-relogin'));
      await until(tester, () => again.evaluate().isNotEmpty);
      expect(sessions[idA], isNull);
      await end(tester);
    });

    testWidgets('the wizard: the user goes to Telegram for the code; its '
        'client is not closed', (tester) async {
      final w = await wizard.startWizard(tester);
      hide(tester);
      await tester.pump(const Duration(minutes: 10));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      final FakeSession tg = w.tg;
      expect(tg.closed, isFalse);
      show(tester);
      await tester.pumpAndSettle();
      expect(tg.closed, isFalse);
    });
  });
}
