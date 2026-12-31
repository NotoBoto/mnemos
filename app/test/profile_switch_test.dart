// The profile switcher (requirements 3.6, PR 4d-1): the avatar in the
// section headers, the «Профили» sheet, switching, «Добавить профиль»;
// until stage 7 only the current profile is open.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/account/channel_notice.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/profile_opener.dart';
import 'package:mnemos/src/core/profile_switcher.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/core/sessions.dart';
import 'package:mnemos/src/first_run/first_run_providers.dart';
import 'package:mnemos/src/first_run/telegram_session.dart';
import 'package:mnemos/src/providers.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:sqlite3/sqlite3.dart';

import 'first_run/fakes.dart';
import 'support.dart';

late CryptoPrimitives crypto;

ProfileRecord record(String id, String name, int chatId) => ProfileRecord(
  id: id,
  name: name,
  chatId: chatId,
  storageId: Uint8List(16),
  deviceId: Uint8List(16),
);

/// Opens storages made in memory, one channel per profile.
final class MemoryOpener implements ProfileOpener {
  @override
  Future<bool> checkStrict(ProfileRecord r, Uint8List password) async => false;

  final channels = <int, InMemoryChannelBackend>{};
  final storages = <int, OpenedStorage>{};
  final dbs = <Database>[];
  final files = <String, MemorySource>{};

  /// The `loginKeys` each profile was opened with.
  final seen = <String, AcceptedKeys?>{};

  Future<void> make(int chatId) async {
    final ch = InMemoryChannelBackend(chatId: chatId);
    channels[chatId] = ch;
    storages[chatId] = await createStorage(
      crypto: crypto,
      channel: ch,
      password: Uint8List.fromList(utf8.encode('correct horse battery')),
      keysService: KeysService(
        crypto,
        opsLimit: KeysFormat.minOpsLimit,
        memLimitKiB: KeysFormat.minMemLimitKiB,
      ),
    );
    storages[chatId]!.recoveryKey?.dispose();
  }

  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    required bool unattended,
    AcceptedKeys? loginKeys,
    StrictSecret? secret,
  }) async {
    final s = storages[r.chatId]!;
    seen[r.id] = loginKeys;
    final db = sqlite3.openInMemory();
    dbs.add(db);
    return ProfileConfig(
      id: r.id,
      db: db,
      sqlite: sqlite3,
      backend: channels[r.chatId]!,
      keys: s.keys,
      storageId: s.storageId,
      deviceId: r.deviceId,
      deviceName: 'test',
      sources: (k) => files[k],
      sinks: (k, {required resumeAt}) async => MemorySink(),
      batchDelay: Duration.zero,
      loginKeys: AcceptedKeys(
        hash: s.keysHash,
        keyVersion: s.keys.currentVersion,
      ),
    );
  }
}

void main() {
  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  final a = record('p-0000000a', 'Личное', -11);
  final b = record('p-0000000b', 'работа', -12);

  testWidgets('the avatar shows the current profile; the sheet switches '
      'with one tap', (tester) async {
    final file = MemoryProfilesFile(ProfileList([a, b], defaultId: a.id));
    await pumpApp(tester, profiles: file);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    final avatar = find.byKey(const ValueKey('profile-avatar'));
    expect(avatar, findsOneWidget);
    expect(
      find.descendant(of: avatar, matching: find.text('Л')),
      findsOneWidget,
    );
    await tester.tap(avatar);
    await tester.pumpAndSettle();
    expect(find.text(l.pfTitle), findsOneWidget);
    expect(find.text(l.pfOneOpen), findsOneWidget);
    // A build without Telegram keys cannot add one.
    expect(find.byKey(const ValueKey('profile-add')), findsNothing);
    await tester.tap(find.byKey(ValueKey('profile-${b.id}')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
    expect((await file.read()).defaultId, b.id);
    expect(
      find.descendant(of: avatar, matching: find.text('Р')),
      findsOneWidget,
    );
  });

  testWidgets('no profiles: no avatar', (tester) async {
    await pumpApp(tester);
    expect(find.byKey(const ValueKey('profile-avatar')), findsNothing);
  });

  testWidgets('«Добавить профиль» opens the wizard; its welcome leads back '
      'to the app', (tester) async {
    final file = MemoryProfilesFile(ProfileList([a], defaultId: a.id));
    final support = await tester.runAsync(
      () => Directory.systemTemp.createTemp('mnemos_pf'),
    );
    addTearDown(() => support!.deleteSync(recursive: true));
    await pumpApp(
      tester,
      profiles: file,
      overrides: [
        telegramBuildProvider.overrideWithValue(
          const TelegramBuild(apiId: 1, apiHash: 'test', testDc: true),
        ),
        telegramSessionsProvider.overrideWithValue(
          FakeSessions(FakeSession({})),
        ),
        supportDirProvider.overrideWithValue(support!.path),
        cryptoProvider.overrideWith((ref) async => crypto),
        // Nothing opens here: the switcher is under test.
        profileOpenerProvider.overrideWith((ref) async => null),
      ],
    );
    await tester.tap(find.byKey(const ValueKey('profile-avatar')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('profile-add')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('fr-back-to-app')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('fr-back-to-app')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('fr-back-to-app')), findsNothing);
    expect(find.byKey(const ValueKey('profile-avatar')), findsOneWidget);
    expect((await file.read()).profiles, [a], reason: 'nothing added');
  });

  test('switching: the profile switched away from closes, the new current '
      'one opens (one at a time until stage 7)', () async {
    final opener = MemoryOpener();
    await opener.make(-11);
    await opener.make(-12);
    final file = MemoryProfilesFile(ProfileList([a, b], defaultId: a.id));
    final store = await newStore();
    final support = await Directory.systemTemp.createTemp('mnemos_ps');
    addTearDown(() => support.deleteSync(recursive: true));
    final c = ProviderContainer(
      overrides: [
        settingsStoreProvider.overrideWithValue(store),
        supportDirProvider.overrideWithValue(support.path),
        profilesFileProvider.overrideWithValue(file),
        cryptoProvider.overrideWith((ref) async => crypto),
        telegramBuildProvider.overrideWithValue(
          const TelegramBuild(apiId: 1, apiHash: 'test', testDc: true),
        ),
        profileOpenerProvider.overrideWith((ref) async => opener),
      ],
    );
    addTearDown(() async {
      final s = await c.read(sessionsProvider.future);
      await s.closeAll();
      c.dispose();
      for (final d in opener.dbs) {
        d.close();
      }
    });
    final sub = c.listen(startupProvider, (_, _) {});
    addTearDown(sub.close);
    expect(await c.read(startupProvider.future), a.id);
    final sessions = await c.read(sessionsProvider.future);
    expect(sessions.open.map((o) => o.record.id), [a.id]);
    await c.read(profilesProvider.notifier).setDefault(b.id);
    expect(await c.read(startupProvider.future), b.id);
    expect(sessions.open.map((o) => o.record.id), [b.id]);
    expect(sessions[a.id], isNull);
    // Two quick switches, the second while the first is opening: the
    // last wins, one profile open (review of 4d-1).
    final notifier = c.read(profilesProvider.notifier);
    final first = notifier.setDefault(a.id);
    await Future<void>.delayed(Duration.zero);
    final second = notifier.setDefault(b.id);
    final third = notifier.setDefault(a.id);
    await Future.wait([first, second, third]);
    expect(await c.read(startupProvider.future), a.id);
    // Queued runs finish in order.
    await sessions.exclusive(() async {});
    expect(sessions.open.map((o) => o.record.id), [a.id]);
  });

  testWidgets('SYNC-13-g, SYNC-13-d (manual check of 20.12.2026): a public '
      'name given to the channel in another app, of which Telegram tells '
      'nothing, shows the red banner when the app is back on screen; made '
      'private again the same way, the banner goes', (tester) async {
    final opener = MemoryOpener();
    await tester.runAsync(() => opener.make(-11));
    final channel = opener.channels[-11]!;
    // Made outside the test's fake time: the core runs on real time.
    // Its clock can be moved on: a return to the screen asks again only
    // Profile.recheckMinMs after the last answered check.
    var ahead = 0;
    final host = (await tester.runAsync(
      () async => CoreHost(
        crypto: crypto,
        nowMs: () => DateTime.now().millisecondsSinceEpoch + ahead,
      ),
    ))!;
    addTearDown(() => tester.runAsync(host.dispose));
    // The app's own shell and wiring; the profile is opened by hand, with
    // the real core over the in-memory channel (not as the default one:
    // the synced settings of the test's store live in its fake time).
    await pumpApp(
      tester,
      profiles: MemoryProfilesFile(ProfileList([a], defaultId: a.id)),
      overrides: [
        cryptoProvider.overrideWith((ref) async => crypto),
        coreHostProvider.overrideWith((ref) async => host),
      ],
    );
    final c = ProviderScope.containerOf(tester.element(find.byType(MnemosApp)));
    late final ProfileSessions sessions;
    var opened = false;
    await tester.runAsync(() async {
      sessions = await c.read(sessionsProvider.future);
      final config = await opener.config(a, unattended: true);
      unawaited(
        sessions
            .openProfile(a, config, isDefault: false)
            .then((_) => opened = true),
      );
    });
    // The key store of the log is read partly in the test's fake time:
    // only its microtasks are run here, no frame is needed.
    for (var i = 0; i < 100 && !opened; i++) {
      await tester.idle();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
    }
    expect(opened, isTrue);
    addTearDown(() {
      for (final d in opener.dbs) {
        d.close();
      }
    });
    Future<void> until(bool Function() done) async {
      for (var i = 0; i < 100 && !done(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
    }

    Future<void> awayAndBack() async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
    }

    final banner = find.byKey(const ValueKey('channel-notice'));
    // Open and checked: fit.
    await until(() => c.read(channelCheckedProvider).contains(a.id));
    expect(banner, findsNothing);
    final asked = channel.calls['checkChannel']!;

    // Public in another app: no update comes, nothing changes by itself.
    channel.setCheck(const ChannelCheck(isPublic: true), signal: false);
    await until(() => false);
    expect(banner, findsNothing);
    expect(channel.calls['checkChannel'], asked);

    // Back at once (a system dialog closed): no request so soon after the
    // check of the opening.
    await awayAndBack();
    await until(() => false);
    expect(channel.calls['checkChannel'], asked);
    expect(banner, findsNothing);

    ahead += Profile.recheckMinMs;
    await awayAndBack();
    await until(() => c.read(channelNoticesProvider).isNotEmpty);
    expect(c.read(channelNoticesProvider), {a.id: ChannelNotice.public});
    expect(banner, findsOneWidget);
    expect(
      tester.widget<SeverityBanner>(banner).text,
      startsWith('Канал стал публичным'),
    );

    // Private again, not told either.
    channel.setCheck(ChannelCheck.fine, signal: false);
    ahead += Profile.recheckMinMs;
    await awayAndBack();
    await until(() => c.read(channelNoticesProvider).isEmpty);
    expect(banner, findsNothing);
    // Closed while the app's providers still live.
    await tester.runAsync(sessions.closeAll);
  });

  test('SYNC-13-b, SYNC-13-d, SYNC-13-e (review A of PR 106, 1, 4 and 5): the channel '
      'check of an open profile reaches the banner through the app\'s own '
      'wiring; public lifted, the next problem by priority is shown; the '
      'profile closed, its banner goes', () async {
    final opener = MemoryOpener();
    await opener.make(-11);
    await opener.make(-12);
    // Public when it is opened (connected while public).
    opener.channels[-11]!.setCheck(
      const ChannelCheck(isPublic: true, autoDeleteSeconds: 3600),
      signal: false,
    );
    final file = MemoryProfilesFile(ProfileList([a, b], defaultId: a.id));
    final c = ProviderContainer(
      overrides: [
        settingsStoreProvider.overrideWithValue(await newStore()),
        profilesFileProvider.overrideWithValue(file),
        cryptoProvider.overrideWith((ref) async => crypto),
        telegramBuildProvider.overrideWithValue(
          const TelegramBuild(apiId: 1, apiHash: 'test', testDc: true),
        ),
        profileOpenerProvider.overrideWith((ref) async => opener),
      ],
    );
    addTearDown(() async {
      final s = await c.read(sessionsProvider.future);
      await s.closeAll();
      c.dispose();
      for (final d in opener.dbs) {
        d.close();
      }
    });
    final sub = c.listen(startupProvider, (_, _) {});
    addTearDown(sub.close);
    await c.read(startupProvider.future);
    Future<Map<String, ChannelNotice>> notices(
      bool Function(Map<String, ChannelNotice>) until,
    ) async {
      for (var i = 0; i < 100; i++) {
        final n = c.read(channelNoticesProvider);
        if (until(n)) return n;
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      return c.read(channelNoticesProvider);
    }

    expect(await notices((n) => n.isNotEmpty), {a.id: ChannelNotice.public});
    // Its check answered (public): known, but no advice while public.
    expect(c.read(channelCheckedProvider), {a.id});
    // SYNC-13-e: remembered for the profile, with its main key's version.
    ProfileRecord? rec;
    for (var i = 0; i < 100; i++) {
      rec = (await file.read()).byId(a.id);
      if (rec?.publicSeenKeyVersion != null) break;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(rec!.publicSeenKeyVersion, 1);
    expect(rec.publicLaterAt, isNull);
    expect((await file.read()).byId(b.id)!.publicSeenKeyVersion, isNull);
    // Private again, auto-delete still on: the banner of auto-delete, so
    // «запись продолжится сама» is not left standing.
    opener.channels[-11]!.setCheck(const ChannelCheck(autoDeleteSeconds: 3600));
    expect(await notices((n) => n[a.id] != ChannelNotice.public), {
      a.id: ChannelNotice.autoDelete,
    });
    opener.channels[-11]!.setCheck(ChannelCheck.fine);
    expect(await notices((n) => n.isEmpty), isEmpty);
    // Public again, then the profile closes (another becomes the default):
    // its banner goes with it.
    opener.channels[-11]!.setCheck(const ChannelCheck(isPublic: true));
    expect(await notices((n) => n.isNotEmpty), {a.id: ChannelNotice.public});
    await c.read(profilesProvider.notifier).setDefault(b.id);
    expect(await c.read(startupProvider.future), b.id);
    expect(c.read(channelNoticesProvider), isEmpty);
    // SYNC-13-e (review A of PR 106, second look): the closed profile has
    // no check of its own any more; b, fit from the start, is confirmed by
    // its first check (no ChannelCheckChanged for it).
    Set<String> checked = {};
    for (var i = 0; i < 100; i++) {
      checked = c.read(channelCheckedProvider);
      if (checked.contains(b.id)) break;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(checked, {b.id});
  });

  test('4d-2: a storage connected along with another keeps the keys it '
      'logged in with in its record until its first opening', () async {
    final opener = MemoryOpener();
    await opener.make(-11);
    await opener.make(-12);
    final st = opener.storages[-12]!;
    final login = AcceptedKeys(
      hash: st.keysHash,
      keyVersion: st.keys.currentVersion,
    );
    final withKeys = ProfileRecord(
      id: b.id,
      name: b.name,
      chatId: b.chatId,
      storageId: b.storageId,
      deviceId: b.deviceId,
      loginKeys: login,
    );
    // Through profiles.json and back.
    final again = ProfileRecord.fromJson(
      jsonDecode(jsonEncode(withKeys.toJson())),
    )!;
    expect(again.loginKeys!.hash, login.hash);
    expect(again.loginKeys!.keyVersion, login.keyVersion);
    final file = MemoryProfilesFile(ProfileList([a, again], defaultId: a.id));
    final c = ProviderContainer(
      overrides: [
        settingsStoreProvider.overrideWithValue(await newStore()),
        profilesFileProvider.overrideWithValue(file),
        cryptoProvider.overrideWith((ref) async => crypto),
        telegramBuildProvider.overrideWithValue(
          const TelegramBuild(apiId: 1, apiHash: 'test', testDc: true),
        ),
        profileOpenerProvider.overrideWith((ref) async => opener),
      ],
    );
    addTearDown(() async {
      final s = await c.read(sessionsProvider.future);
      await s.closeAll();
      c.dispose();
      for (final d in opener.dbs) {
        d.close();
      }
    });
    final sub = c.listen(startupProvider, (_, _) {});
    addTearDown(sub.close);
    await c.read(startupProvider.future);
    expect(opener.seen[a.id], isNull);
    await c.read(profilesProvider.notifier).setDefault(b.id);
    expect(await c.read(startupProvider.future), b.id);
    expect(opener.seen[b.id]!.hash, login.hash);
    final sessions = await c.read(sessionsProvider.future);
    await sessions.exclusive(() async {});
    expect((await file.read()).byId(b.id)!.loginKeys, isNull);
  });

  test('a profile is busy while a main key change is not re-encrypted '
      'yet: switching asks first', () async {
    final opener = MemoryOpener();
    await opener.make(-11);
    final host = CoreHost(crypto: crypto, sleep: (_) async {});
    addTearDown(() async {
      await host.dispose();
      for (final d in opener.dbs) {
        d.close();
      }
    });
    final p = await host.openProfile(await opener.config(a, unattended: false));
    await p.flush();
    // The last timers of the profile run out.
    for (var i = 0; i < 50 && !p.isIdle; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(profileBusy(p), isFalse);
    opener.files['f'] = MemorySource(Uint8List.fromList(List.filled(700, 3)));
    p.putFile('f', 'f.bin');
    expect(await p.runTransfers(), 1);
    final r = await p.rotate(
      Uint8List.fromList(utf8.encode('another good password')),
    );
    r.recoveryKey?.dispose();
    expect(profileBusy(p), isTrue);
    while (!p.rotationStatus().reencrypted) {
      await p.reencrypt(limit: 1);
    }
    await p.flush();
    // The last timers of the profile run out.
    for (var i = 0; i < 50 && !p.isIdle; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(profileBusy(p), isFalse);
    // CRYPTO-4.5-g: the rotation known only from a snapshot: its end is
    // never known here, the profile is not busy for ever.
    p.engine.sql.exec('DELETE FROM key_rotations');
    expect(p.rotationStatus().progressKnown, isFalse);
    expect(p.rotationStatus().reencrypted, isFalse);
    expect(profileBusy(p), isFalse);
  });
}
