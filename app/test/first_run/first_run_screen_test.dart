// The wizard's screens (requirements 8.4, 4.1): the router gate, login,
// the search, a new storage without a password, the password of an
// existing one, the second device, «Начать заново», and leaving midway
// (ПР-14).

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profile_opener.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/first_run/first_run_providers.dart';
import 'package:mnemos/src/first_run/first_run_screen.dart';
import 'package:mnemos/src/first_run/telegram_session.dart';
import 'package:mnemos/src/security/security_screens.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart'
    show
        CodeDelivery,
        FoundChannel,
        LoginEnded,
        LoginNeedsRegistration,
        LoginPassword,
        LoginPhone,
        LoginProblem,
        LoginProblemKind,
        LoginReady,
        LoginRefused,
        NewStorageCheck;
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:sqlite3/sqlite3.dart';

import '../support.dart';
import 'fakes.dart';

late CryptoPrimitives crypto;

/// Opens the new profile on the fake channel, with a memory database.
final class FakeOpener implements ProfileOpener {
  @override
  Future<bool> checkStrict(ProfileRecord r, Uint8List password) async => false;

  FakeOpener(this.channels);
  final Map<int, InMemoryChannelBackend> channels;
  late ProfileKeyStore keys;
  final opened = <String>[];
  final dbs = <Database>[];

  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    required bool unattended,
    AcceptedKeys? loginKeys,
    StrictSecret? secret,
  }) async {
    opened.add(r.id);
    final db = sqlite3.openInMemory();
    dbs.add(db);
    return ProfileConfig(
      id: r.id,
      db: db,
      sqlite: sqlite3,
      backend: channels[r.chatId]!,
      keys: (await keys.loadMasters(r.id))!,
      storageId: r.storageId,
      deviceId: r.deviceId,
      deviceName: 'test',
      sources: (_) => null,
      sinks: (k, {required resumeAt}) async => MemorySink(),
      batchDelay: Duration.zero,
      loginKeys: loginKeys,
    );
  }
}

typedef Wizard = ({
  FakeSession tg,
  FakeOpener opener,
  MemoryProfilesFile profiles,
  String support,
});

/// The app with no profile and a build that can log in.
/// The settings of the last [startWizard].
late SettingsStore wizardStore;

Future<Wizard> startWizard(
  WidgetTester tester, {
  Size size = phone,
  UiPlatform platform = UiPlatform.android,
}) async {
  final support = Directory.systemTemp.createTempSync('mnemos_fr_ui');
  addTearDown(() => support.deleteSync(recursive: true));
  final channels = <int, InMemoryChannelBackend>{};
  final tg = FakeSession(channels);
  final opener = FakeOpener(channels);
  final profiles = MemoryProfilesFile();
  wizardStore = await pumpApp(
    tester,
    size: size,
    platform: platform,
    profiles: profiles,
    overrides: wizardOverrides(tg, opener, support.path),
  );
  expect(find.byType(FirstRunScreen), findsOneWidget);
  // The wizard is made with real I/O (keys, the profiles folder). Wait for
  // it to end, not a fixed time: under CI load 200 ms was not always enough,
  // and the spinner of the unfinished load made the first pumpAndSettle of
  // the test time out (flaky 4d-2 on PR 91).
  for (var i = 0; i < 200; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 50));
    if (find.byType(CircularProgressIndicator).evaluate().isEmpty && i >= 3) {
      break;
    }
  }
  await tester.pumpAndSettle();
  return (tg: tg, opener: opener, profiles: profiles, support: support.path);
}

/// What [startWizard] puts in place of Telegram, the keys and the opener.
List<Override> wizardOverrides(
  FakeSession tg,
  FakeOpener opener,
  String support,
) => [
  telegramBuildProvider.overrideWithValue(
    const TelegramBuild(apiId: 1, apiHash: 'test', testDc: true),
  ),
  telegramSessionsProvider.overrideWithValue(FakeSessions(tg)),
  supportDirProvider.overrideWithValue(support),
  cryptoProvider.overrideWith((ref) async => crypto),
  firstRunKeysServiceProvider.overrideWithValue(fastKeys()),
  profileOpenerProvider.overrideWith((ref) async {
    opener.keys = await ref.watch(profileKeysProvider.future);
    return opener;
  }),
];

KeysService fastKeys() => KeysService(
  crypto,
  opsLimit: KeysFormat.minOpsLimit,
  memLimitKiB: KeysFormat.minMemLimitKiB,
);

/// Polls (real time and fake time) until [f] finds something.
Future<void> waitFor(WidgetTester tester, Finder f, {int tries = 100}) async {
  for (var i = 0; i < tries && f.evaluate().isEmpty; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(f, findsWidgets);
}

Future<void> tapIt(WidgetTester tester, Finder f) async {
  await tester.ensureVisible(f);
  await tester.pumpAndSettle();
  await tester.runAsync(() async {
    await tester.tap(f);
    await Future<void>.delayed(const Duration(milliseconds: 50));
  });
  await tester.pumpAndSettle();
}

Future<void> tapKey(WidgetTester tester, String key) =>
    tapIt(tester, find.byKey(ValueKey(key)));

/// A tap that starts work under a spinner: nothing settles until it ends.
Future<void> tapGo(WidgetTester tester, Finder f) async {
  await tester.ensureVisible(f);
  await tester.pumpAndSettle();
  await tester.runAsync(() async {
    await tester.tap(f);
    await Future<void>.delayed(const Duration(milliseconds: 50));
  });
  await tester.pump(const Duration(milliseconds: 100));
}

/// Welcome → «По номеру телефона» → the number → the code; the search runs
/// after it.
Future<void> logIn(WidgetTester tester) async {
  await tapKey(tester, 'fr-next');
  await tapKey(tester, 'fr-method-phone');
  await tester.enterText(find.byKey(const ValueKey('fr-field')), '+99966');
  await tester.pump();
  await tapKey(tester, 'fr-next');
  await tester.runAsync(() async {
    await tester.enterText(find.byKey(const ValueKey('fr-field')), '22222');
    await Future<void>.delayed(const Duration(milliseconds: 100));
  });
}

/// The keys the other (first) device keeps for a storage without a
/// password it made in a channel, for its «Защитить».
final _firstDevice = <int, NewStorage>{};

/// A storage made in [id] by another device: with [password], or without
/// one (CRYPTO-4.1-f).
Future<void> storageIn(
  WidgetTester tester,
  FakeSession tg,
  int id, {
  String? password,
}) => tester.runAsync(() async {
  final ch = tg.channels[id] = InMemoryChannelBackend(chatId: id);
  if (password == null) {
    final draft = _firstDevice[id] = prepareStorage(
      crypto: crypto,
      keysService: fastKeys(),
    );
    await createStorage(crypto: crypto, channel: ch, prepared: draft);
    return;
  }
  final made = await createStorage(
    crypto: crypto,
    channel: ch,
    password: Uint8List.fromList(utf8.encode(password)),
    keysService: fastKeys(),
  );
  made.recoveryKey?.dispose();
  made.keys.dispose();
});

/// The first device taps «Защитить» (CRYPTO-4.4-b): a new `keys.bin` of
/// the same storage without `pw_unset` is pinned in place of the old one
/// (CRYPTO-4.3-g).
Future<void> passwordSetElsewhere(
  WidgetTester tester,
  FakeSession tg,
  int id,
) => tester.runAsync(() async {
  final first = _firstDevice[id]!;
  final next = fastKeys().changePassword(
    first.keysFile,
    first.keyRing,
    Uint8List.fromList(utf8.encode('set on the first device')),
  );
  final ch = tg.channels[id]!;
  for (final m in [...ch.messages]) {
    if (m.fileName == keysFileName) await ch.setPinned(m.id, pinned: false);
  }
  final sent = await ch.sendDocumentMessage(keysFileName, next.encode());
  await ch.setPinned(sent.id, pinned: true);
});

FoundChannel channelOf(
  int id,
  String title, {
  StorageChannelKind kind = StorageChannelKind.storage,
  bool owner = true,
  ChannelCheck check = const ChannelCheck(),
}) => FoundChannel(
  chatId: id,
  title: title,
  kind: kind,
  isOwner: owner,
  check: check,
);

/// The wizard is over and the app opened the new profile: its core host
/// is closed for real before the next test (one host per process).
Future<void> appOpened(WidgetTester tester, FakeOpener opener) async {
  for (
    var i = 0;
    i < 100 &&
        (find.byType(FirstRunScreen).evaluate().isNotEmpty ||
            opener.opened.isEmpty);
    i++
  ) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 100));
  }
  expect(find.byType(FirstRunScreen), findsNothing);
  expect(find.byKey(const ValueKey('startup-error')), findsNothing);
}

Future<void> closeHost(WidgetTester tester, FakeOpener opener) async {
  final container = ProviderScope.containerOf(
    tester.element(find.byType(MnemosApp)),
  );
  await tester.runAsync(
    () async => (await container.read(coreHostProvider.future)).dispose(),
  );
  for (final d in opener.dbs) {
    d.close();
  }
}

/// Profile folders left in [support] (a removed unfinished one is gone).
List<String> profileDirs(String support) {
  final d = Directory('$support${Platform.pathSeparator}profiles');
  if (!d.existsSync()) return const [];
  return [for (final e in d.listSync()) e.path];
}

void main() {
  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  testWidgets('without Telegram keys in the build there is no wizard', (
    tester,
  ) async {
    await pumpApp(tester);
    expect(find.byType(FirstRunScreen), findsNothing);
  });

  testWidgets('the identity on a phone: the splash on the welcome', (
    tester,
  ) async {
    await startWizard(tester);
    String asset(Finder f) =>
        ((tester.widget<Image>(
                  find.descendant(of: f, matching: find.byType(Image)).first,
                )).image
                as AssetImage)
            .assetName;
    expect(find.byKey(const ValueKey('fr-hero')), findsNothing);
    expect(asset(find.byKey(const ValueKey('fr-coin'))), contains('/splash'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('the identity on a PC: the splash in the panel beside, then '
      'the coin with «MNEMOS» and the phases', (tester) async {
    await startWizard(tester, size: desktop, platform: UiPlatform.windows);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    String asset(Finder f) =>
        ((tester.widget<Image>(
                  find.descendant(of: f, matching: find.byType(Image)).first,
                )).image
                as AssetImage)
            .assetName;
    final hero = find.byKey(const ValueKey('fr-hero'));
    expect(hero, findsOneWidget);
    // One splash: in the panel, not again above the text.
    expect(find.byKey(const ValueKey('fr-coin')), findsOneWidget);
    expect(
      find.descendant(
        of: hero,
        matching: find.byKey(const ValueKey('fr-coin')),
      ),
      findsOneWidget,
    );
    expect(
      tester.getTopLeft(hero).dx,
      lessThan(tester.getTopLeft(find.text(l.frWelcomeTitle)).dx),
    );
    // The QR comes next on a PC: it keeps refreshing, nothing settles.
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('fr-next')));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    for (var i = 0; i < 50 && !asset(hero).contains('/lockup'); i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(asset(hero), contains('/lockup'));
    final phase = tester.widget<Text>(
      find.descendant(of: hero, matching: find.text(l.frPhaseLogin)),
    );
    expect(
      phase.style?.color,
      Theme.of(tester.element(hero)).colorScheme.primary,
    );
    expect(
      find.descendant(of: hero, matching: find.text('✓ ${l.frPhaseIntro}')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('the PC panel on a short window: scaled down, no overflow', (
    tester,
  ) async {
    await startWizard(
      tester,
      size: const Size(1280, 300),
      platform: UiPlatform.windows,
    );
    expect(find.byKey(const ValueKey('fr-hero')), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('fr-next')));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('requirements 4.1, 8.4: no profile, nothing in the account: '
      'only the login, then a storage without a password made at once; the '
      'app opens with the red banner and the wipe off; the wizard is not in '
      'the history', (tester) async {
    final (:tg, :opener, :profiles, :support) = await startWizard(tester);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    // The wipe after wrong tries goes off with a storage without a password
    // (requirements 8.5, 4.1).
    await wizardStore.set('wipe_after_failures', true);
    expect(find.text(l.frWelcomeTitle), findsOneWidget);
    expect(find.byKey(const ValueKey('fr-phase')), findsNothing);
    expect(find.byKey(const ValueKey('fr-cancel')), findsNothing);

    // «использует Telegram API» on the screen itself (8.4).
    expect(find.text(l.frUsesApi), findsOneWidget);
    // «Как это устроено и чем рискую»: a bottom sheet with the risks.
    await tester.tap(find.byKey(const ValueKey('fr-how')));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.text(l.frTrustChannel), findsOneWidget);
    expect(find.text(l.frWelcomeRisks), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('help-close')));
    await tester.pumpAndSettle();

    await tapKey(tester, 'fr-next');
    expect(find.text(l.frPhoneTitle), findsWidgets);
    expect(find.byKey(const ValueKey('fr-cancel')), findsOneWidget);
    // The ways to log in are cards; on a phone the number comes first.
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('fr-method-phone'))).dy,
      lessThan(
        tester.getTopLeft(find.byKey(const ValueKey('fr-method-qr'))).dy,
      ),
    );
    await tapKey(tester, 'fr-method-phone');
    await tester.enterText(find.byKey(const ValueKey('fr-field')), '+99966');
    await tester.pump();
    await tapKey(tester, 'fr-next');
    expect(find.text(l.frCodeTitle), findsOneWidget);
    // The 5-digit code goes by itself.
    await tester.runAsync(() async {
      await tester.enterText(find.byKey(const ValueKey('fr-field')), '22222');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    expect(find.text(l.frSignedIn), findsOneWidget);
    // No password, no key, no mode, no «Настройка»: the storage is made
    // and the app opens (owner's decisions 17–18.12.2026).
    await appOpened(tester, opener);
    expect(tg.created, 1);
    expect(tg.closed, isTrue);
    expect(tg.loggedOut, isFalse, reason: 'the profile keeps the session');
    final list = await profiles.read();
    expect(list.profiles.single.chatId, -200);
    expect(list.defaultId, list.profiles.single.id);
    expect(opener.opened, [list.profiles.single.id]);
    expect(profileDirs(support), hasLength(1));
    expect(wizardStore.value('wipe_after_failures'), isFalse);

    // ПР-10: the red banner, no «Позже»; «Защитить» opens its screen.
    await waitFor(tester, find.byKey(const ValueKey('pw-unset')));
    expect(
      tester
          .widget<SeverityBanner>(find.byKey(const ValueKey('pw-unset')))
          .severity,
      Severity.error,
    );
    expect(find.byKey(const ValueKey('rk-later')), findsNothing);
    expect(find.byKey(const ValueKey('rk-unseen')), findsNothing);

    // After the wizard: the start section; the wizard is not in the
    // history, and Back from settings goes to «Ещё», not to the wizard.
    final router = ProviderScope.containerOf(
      tester.element(find.byType(MnemosApp)),
    ).read(routerProvider);
    String at() => router.routerDelegate.currentConfiguration.uri.toString();
    expect(at(), '/photos');
    final history = ProviderScope.containerOf(
      tester.element(find.byType(MnemosApp)),
    ).read(navigationHistoryProvider);
    expect(history.canGoBack, isFalse, reason: 'the wizard is not a place');
    router.go('/more');
    await tester.pumpAndSettle();
    router.go('/more/settings');
    await tester.pumpAndSettle();
    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pumpAndSettle();
    expect(at(), '/more');
    history.mouseBack();
    await tester.pumpAndSettle();
    expect(at(), '/more/settings');
    history
      ..mouseBack()
      ..mouseBack()
      ..mouseBack();
    await tester.pumpAndSettle();
    expect(at(), '/photos', reason: 'never back into the wizard');
    expect(find.byType(FirstRunScreen), findsNothing);
    await tapKey(tester, 'pw-protect');
    expect(find.byType(ProtectScreen), findsOneWidget);
    // Pushed over the main screen: «Готово» comes back here (owner's live
    // pass of PR 64).
    expect(at(), '/photos');
    await closeHost(tester, opener);
  });
  testWidgets('the phone number goes once: «OK» on the keyboard and '
      '«Далее» while it is on its way; a late refusal is not shown on the '
      'code step', (tester) async {
    final (:tg, :opener, :profiles, :support) = await startWizard(tester);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('fr-next')));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('fr-method-phone')));
    await tester.pumpAndSettle();
    final gate = tg.phoneGate = Completer<void>();
    await tester.enterText(find.byKey(const ValueKey('fr-field')), '+99966');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('fr-next')));
    await tester.pump();
    expect(tg.phoneCalls, 1);
    await tester.runAsync(() async {
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(find.text(l.frCodeTitle), findsOneWidget);
    expect(find.text(l.frOther), findsNothing);
    expect(
      find.text(l.frCodeNumber('+99966')),
      findsOneWidget,
      reason: 'the number Telegram sent the code to',
    );
  });

  testWidgets('a pause from Telegram is «waiting», not an error under the '
      'field (requirements 8.1)', (tester) async {
    final (:tg, :opener, :profiles, :support) = await startWizard(tester);
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('fr-next')));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('fr-method-phone')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('fr-field')), '+99966');
    await tester.pump();
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('fr-next')));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    tg.codeProblem = const LoginProblem(
      LoginProblemKind.tooManyAttempts,
      waitSeconds: 600,
    );
    // The 5-digit code goes by itself on its last digit (in fake time:
    // the pause is counted by a timer).
    await tester.enterText(find.byKey(const ValueKey('fr-field')), '12345');
    await tester.pump();
    expect(tg.codeCalls, 1, reason: 'sent without «Далее»');
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    final banner = tester.widget<SeverityBanner>(
      find.byKey(const ValueKey('fr-login-wait')),
    );
    expect(banner.severity, Severity.waiting);
    expect(banner.title, l.frWaitTitle);
    // The field is hidden during the pause; the exact time is shown.
    expect(find.byKey(const ValueKey('fr-field')), findsNothing);
    expect(find.byKey(const ValueKey('fr-wait-at')), findsOneWidget);
    expect(find.text(l.frWaitLeft('10:00')), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text(l.frWaitLeft('9:59')), findsOneWidget);
    // The pause ends: the field is back, the banner gone.
    tg.codeProblem = null;
    await tester.pump(const Duration(seconds: 600));
    await tester.pump();
    expect(find.byKey(const ValueKey('fr-login-wait')), findsNothing);
    expect(find.byKey(const ValueKey('fr-field')), findsOneWidget);
  });

  group('8.4 login screens', () {
    late MnemosL10n l;

    Future<FakeSession> toLogin(WidgetTester tester) async {
      final (:tg, :opener, :profiles, :support) = await startWizard(tester);
      l = await MnemosL10n.delegate.load(const Locale('ru'));
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const ValueKey('fr-next')));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();
      return tg;
    }

    Future<void> tapKey(WidgetTester tester, String key) async {
      await tester.ensureVisible(find.byKey(ValueKey(key)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey(key)));
      await tester.pumpAndSettle();
    }

    Future<void> phone(WidgetTester tester, String number) async {
      await tester.enterText(find.byKey(const ValueKey('fr-field')), number);
      await tester.pump();
      await tapKey(tester, 'fr-next');
    }

    testWidgets('8.4 «Страна»: a bottom sheet with a search by name or '
        'code; picking replaces only the code; typing a code shows its '
        'country; +7 keeps the one picked', (tester) async {
      final tg = await toLogin(tester);
      await tapKey(tester, 'fr-method-phone');
      expect(find.text(l.frCountryNone), findsOneWidget);
      // A button for a screen reader (review).
      expect(
        find.ancestor(
          of: find.byKey(const ValueKey('fr-country')),
          matching: find.byWidgetPredicate(
            (w) => w is Semantics && (w.properties.button ?? false),
          ),
        ),
        findsWidgets,
      );
      String field() => tester
          .widget<TextField>(find.byKey(const ValueKey('fr-field')))
          .controller!
          .text;

      await tapKey(tester, 'fr-country');
      expect(find.byKey(const ValueKey('fr-country-search')), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('fr-country-search')),
        'герм',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('fr-country-DE')), findsOneWidget);
      expect(find.byKey(const ValueKey('fr-country-RU')), findsNothing);
      await tapKey(tester, 'fr-country-DE');
      expect(field(), '+49 ');
      expect(find.text('Германия   +49'), findsOneWidget);

      // Typing another code shows its country.
      await tester.enterText(find.byKey(const ValueKey('fr-field')), '+7 900');
      await tester.pump();
      expect(find.text('Россия   +7'), findsOneWidget);

      // A shared code: the one picked stays.
      await tapKey(tester, 'fr-country');
      await tester.enterText(
        find.byKey(const ValueKey('fr-country-search')),
        'kazakh',
      );
      await tester.pumpAndSettle();
      await tapKey(tester, 'fr-country-KZ');
      expect(field(), '+7 900');
      expect(find.text('Казахстан   +7'), findsOneWidget);

      // Nothing found; closing the sheet changes nothing.
      await tapKey(tester, 'fr-country');
      await tester.enterText(
        find.byKey(const ValueKey('fr-country-search')),
        'zzzz',
      );
      await tester.pumpAndSettle();
      expect(find.text(l.frCountryEmpty), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(field(), '+7 900');

      // The test servers' numbers have no country and still go.
      await phone(tester, '+99966 1234');
      expect(find.text(l.frCountryNone), findsNothing);
      expect(tg.lastPhone, '+99966 1234');
    });

    testWidgets('the cards are the buttons; «Назад» from the number goes '
        'back to the cards', (tester) async {
      await toLogin(tester);
      expect(find.text(l.frLoginHow), findsOneWidget);
      expect(find.byKey(const ValueKey('fr-field')), findsNothing);
      expect(find.byKey(const ValueKey('fr-next')), findsNothing);
      await tapKey(tester, 'fr-method-phone');
      expect(find.byKey(const ValueKey('fr-field')), findsOneWidget);
      expect(find.text(l.frPhoneHint), findsOneWidget);
      FilledButton next() =>
          tester.widget<FilledButton>(find.byKey(const ValueKey('fr-next')));
      expect(next().onPressed, isNull, reason: 'an empty field');
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text(l.frLoginHow), findsOneWidget);
    });

    testWidgets('QR: three steps and the code; the cloud password after it '
        'says the code was scanned', (tester) async {
      final tg = await toLogin(tester);
      await tapKey(tester, 'fr-method-qr');
      expect(find.text(l.frQrTitle), findsOneWidget);
      expect(find.byType(QrView), findsOneWidget);
      for (final t in [l.frQrStep1, l.frQrStep2, l.frQrStep3]) {
        expect(find.text(t), findsOneWidget);
      }
      tg.emit(const LoginPassword(hint: 'pet', hasRecoveryEmail: false));
      await tester.pumpAndSettle();
      expect(find.text(l.frTwoFaTitle), findsWidgets);
      expect(find.byKey(const ValueKey('fr-qr-scanned')), findsOneWidget);
      expect(find.text(l.frHint('pet')), findsOneWidget);
      expect(find.text(l.frTwoFaProtocol), findsOneWidget);
      // «Забыли пароль?»: without a recovery e-mail, a risk.
      await tapKey(tester, 'fr-forgot');
      expect(find.text(l.frForgotNoEmail), findsOneWidget);
      final risk = tester.widget<SeverityBanner>(
        find.descendant(
          of: find.byKey(const ValueKey('fr-forgot-dialog')),
          matching: find.byType(SeverityBanner),
        ),
      );
      expect(risk.severity, Severity.risk);
      await tester.tap(find.text(l.frUnderstood));
      await tester.pumpAndSettle();
      // The eye shows the password.
      await tester.enterText(find.byKey(const ValueKey('fr-field')), 'x');
      await tester.tap(find.byTooltip(l.frShow));
      await tester.pump();
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('fr-field')))
            .obscureText,
        isFalse,
      );
    });

    testWidgets('the code: a warning, «Изменить» types the number again, '
        'the other way after its timer, named by the way', (tester) async {
      final tg = await toLogin(tester);
      tg
        ..codeNext = CodeDelivery.sms
        ..codeTimeout = 42;
      await tapKey(tester, 'fr-method-phone');
      await phone(tester, '+99966');
      expect(find.byKey(const ValueKey('fr-code-warn')), findsOneWidget);
      expect(find.text(l.frSendSmsIn('0:42')), findsOneWidget);
      expect(find.byKey(const ValueKey('fr-resend')), findsNothing);
      await tester.pump(const Duration(seconds: 42));
      expect(find.byKey(const ValueKey('fr-resend')), findsOneWidget);
      expect(find.text(l.frSendSms), findsOneWidget);
      await tapKey(tester, 'fr-resend');
      expect(tg.resends, 1);
      await tapKey(tester, 'fr-code-change');
      expect(find.text(l.frPhoneTitle), findsWidgets);
      await phone(tester, '+99977');
      expect(tg.lastPhone, '+99977');
      expect(find.text(l.frCodeNumber('+99977')), findsOneWidget);
    });

    testWidgets('a banned number: the error under the field and a line on '
        'appealing in Telegram', (tester) async {
      final tg = await toLogin(tester);
      tg.phoneProblem = const LoginProblem(LoginProblemKind.phoneBanned);
      await tapKey(tester, 'fr-method-phone');
      await phone(tester, '+99966');
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('fr-field')))
            .decoration
            ?.errorText,
        l.frPhoneBanned,
      );
      expect(find.byKey(const ValueKey('fr-banned')), findsOneWidget);
    });

    testWidgets('PHONE_NUMBER_FLOOD (stage 3 review, minor 4): a pause of '
        'unknown length is the wait banner without a time, never an error '
        'under the field; the number may be typed again later', (tester) async {
      final tg = await toLogin(tester);
      tg.phoneProblem = const LoginProblem(
        LoginProblemKind.tooManyAttempts,
        code: 'PHONE_NUMBER_FLOOD',
      );
      await tapKey(tester, 'fr-method-phone');
      await phone(tester, '+99966');
      final banner = tester.widget<SeverityBanner>(
        find.byKey(const ValueKey('fr-login-wait')),
      );
      expect(banner.severity, Severity.waiting);
      expect((banner.title, banner.text), (l.frWaitTitle, l.frWaitText));
      expect(find.byKey(const ValueKey('fr-wait-at')), findsNothing);
      expect(find.text(l.frOther), findsNothing);
      expect(find.text(l.frNetwork), findsNothing);
      // The pause has no end the app knows: the number is not locked out
      // for good, it may be typed again, and no error is under the field.
      final field = find.byKey(const ValueKey('fr-field'));
      expect(field, findsOneWidget);
      expect(tester.widget<TextField>(field).decoration?.errorText, isNull);
      await phone(tester, '+99966');
      expect(find.text(l.frCodeTitle), findsOneWidget);
    });

    testWidgets('an account the build never works with: «Начать заново» '
        'starts a new login, nothing logged out (stage 3 review, minor 5)', (
      tester,
    ) async {
      final tg = await toLogin(tester);
      tg.emit(const LoginRefused());
      await tester.pumpAndSettle();
      expect(find.text(l.frRefusedTitle), findsOneWidget);
      tg.step = const LoginPhone();
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const ValueKey('fr-start-over')));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pumpAndSettle();
      expect(tg.closed, isTrue);
      expect(tg.loggedOut, isFalse, reason: 'no request to that account');
      expect(find.text(l.frLoginHow), findsOneWidget);
    });

    testWidgets('no account: «Другой номер» types the number again', (
      tester,
    ) async {
      final tg = await toLogin(tester);
      tg.emit(const LoginNeedsRegistration());
      await tester.pumpAndSettle();
      expect(find.text(l.frNoAccountTitle), findsOneWidget);
      expect(find.byKey(const ValueKey('fr-open-telegram')), findsOneWidget);
      await tapKey(tester, 'fr-other-number');
      await phone(tester, '+99988');
      expect(tg.lastPhone, '+99988');
      expect(find.text(l.frCodeTitle), findsOneWidget);
    });

    testWidgets('«Сеанс завершён в Telegram»: «Начать заново» starts a new '
        'login', (tester) async {
      final tg = await toLogin(tester);
      tg.emit(const LoginEnded());
      await tester.pumpAndSettle();
      expect(find.text(l.frEndedTitle), findsOneWidget);
      tg.step = const LoginPhone();
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const ValueKey('fr-start-over')));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pumpAndSettle();
      expect(tg.closed, isTrue);
      expect(tg.loggedOut, isFalse, reason: 'nothing to log out');
      expect(find.text(l.frLoginHow), findsOneWidget);
    });
  });

  testWidgets('8.4: typing the key to connect: a paste from the printed '
      'list is read, a wrong count, a word not in the list with «Похоже '
      'на», a checksum; nothing is tried until the words add up', (
    tester,
  ) async {
    final (:tg, :opener, :profiles, :support) = await startWizard(tester);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    // One storage with a password: its password screen at once (8.4).
    await storageIn(tester, tg, -400, password: 'the password of -400');
    tg.found = [channelOf(-400, 'Mnemos')];
    await logIn(tester);
    await waitFor(tester, find.text(l.frUnlockTitle));
    // One storage: nothing to put off; a new one beside it is a small link
    // (requirements 8.4).
    expect(find.byKey(const ValueKey('fr-later')), findsNothing);
    expect(find.byKey(const ValueKey('fr-create')), findsOneWidget);
    await tester.tap(find.text(l.frKeyWords).first);
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey('fr-unlock'));
    expect(
      tester.widget<TextField>(field).keyboardType,
      TextInputType.visiblePassword,
    );
    Future<void> connectWith(String text) async {
      await tester.enterText(field, text);
      await tester.pump();
      await tapIt(tester, find.byKey(const ValueKey('fr-next')));
    }

    String problem() => tester
        .widget<SeverityBanner>(find.byKey(const ValueKey('fr-words-problem')))
        .text;

    final rk = RecoveryKey.generate(crypto);
    addTearDown(rk.dispose);
    final words = rk.toWords();
    await connectWith(words.sublist(1).join(' '));
    expect(problem(), l.frWordsCount(23));
    final typo = [...words]..[6] = 'abandn';
    // As pasted from the printed page: numbers and line breaks.
    await connectWith(
      [for (var i = 0; i < 24; i++) '${i + 1}. ${typo[i]}'].join('\n'),
    );
    expect(problem(), l.frWordUnknown(7, 'abandn'));
    await tester.tap(find.byKey(const ValueKey('fr-word-fix')));
    await tester.pump();
    expect(
      normalizeRecoveryWords(
        tester.widget<TextField>(field).controller!.text,
      )[6],
      'abandon',
    );
    // All words in the list, but out of order.
    final swapped = [...words];
    for (var i = 1; i < 24; i++) {
      if (words[i] == words[0]) continue;
      swapped
        ..[0] = words[i]
        ..[i] = words[0];
      if (checkRecoveryWords(crypto, swapped) is RecoveryChecksum) break;
      swapped
        ..[0] = words[0]
        ..[i] = words[i];
    }
    await connectWith(swapped.join(' '));
    expect(problem(), l.frWordsChecksum);
    // Autocomplete of the last word typed.
    await tester.enterText(field, 'abando');
    await tester.pump();
    expect(find.byKey(const ValueKey('fr-suggest-abandon')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('fr-suggest-abandon')));
    await tester.pump();
    expect(tester.widget<TextField>(field).controller!.text, 'abandon ');
  });

  testWidgets('4d-2: several storages: all checked, a password for each '
      'with «N из M»; the next one\'s own login with «Подключить позже»; '
      'the final screen shows the one put off with a clock', (tester) async {
    final (:tg, :opener, :profiles, :support) = await startWizard(tester);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    await storageIn(tester, tg, -401, password: 'password of -401!');
    await storageIn(tester, tg, -402, password: 'password of -402!');
    tg.found = [channelOf(-401, 'Личное'), channelOf(-402, 'Работа')];
    await logIn(tester);
    await waitFor(tester, find.byKey(const ValueKey('fr-connect')));
    bool checked(int id) => tester
        .widget<CheckboxListTile>(find.byKey(ValueKey('fr-ch-$id')))
        .value!;
    expect((checked(-401), checked(-402)), (true, true));
    expect(find.text(l.frConnectChosen(2)), findsOneWidget);
    expect(find.text(l.frChooseHint), findsOneWidget);
    await tapIt(tester, find.byKey(const ValueKey('fr-ch--402')));
    expect(find.text(l.frConnectChosen(1)), findsOneWidget);
    await tapIt(tester, find.byKey(const ValueKey('fr-ch--402')));
    await tapIt(tester, find.byKey(const ValueKey('fr-connect')));
    expect(find.text(l.frUnlockWhich('Личное', 1, 2)), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('fr-unlock')),
      'password of -401!',
    );
    // «Работаю…» spins: no settling until the storage is open.
    await tester.tap(find.byKey(const ValueKey('fr-next')));
    await waitFor(tester, find.text(l.frUnlockWhich('Работа', 2, 2)));
    await tester.pumpAndSettle();
    expect((await profiles.read()).profiles.single.name, 'Личное');
    await tester.enterText(
      find.byKey(const ValueKey('fr-unlock')),
      'password of -402!',
    );
    await tester.tap(find.byKey(const ValueKey('fr-next')));
    // Its own login, on the login screen (QR or number).
    await waitFor(tester, find.text(l.frExtraLoginTitle('Работа')));
    await tester.pumpAndSettle();
    expect(find.text(l.frExtraLoginText), findsOneWidget);
    expect(find.byKey(const ValueKey('fr-method-phone')), findsOneWidget);
    await tapIt(tester, find.byKey(const ValueKey('fr-later')));
    // Nothing more to ask: the app opens with «Личное»; «Работа» waits for
    // «Добавить профиль» (4d-2).
    await appOpened(tester, opener);
    expect((await profiles.read()).profiles.single.name, 'Личное');
    expect(find.byKey(const ValueKey('pw-unset')), findsNothing);
    await closeHost(tester, opener);
  });

  testWidgets('while the wizard is open, settings and «О программе» lead '
      'to it; Back there leaves the app', (tester) async {
    await startWizard(tester);
    final router = ProviderScope.containerOf(
      tester.element(find.byType(MnemosApp)),
    ).read(routerProvider);
    String at() => router.routerDelegate.currentConfiguration.uri.toString();
    for (final place in ['/more/settings', '/more/about', '/more']) {
      router.go(place);
      await tester.pumpAndSettle();
      expect(at(), '/welcome', reason: place);
    }
    expect(find.byType(FirstRunScreen), findsOneWidget);
    expect(await tester.binding.handlePopRoute(), isFalse);
  });

  testWidgets('the wizard at 200% font: no overflow, tap targets labelled', (
    tester,
  ) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final handle = tester.ensureSemantics();
    await startWizard(tester);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    expect(find.text(l.frWelcomeTitle), findsOneWidget);
    expect(tester.takeException(), isNull);
    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    await tester.ensureVisible(find.byKey(const ValueKey('fr-next')));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('fr-next')));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(find.text(l.frPhoneTitle), findsWidgets);
    expect(tester.takeException(), isNull);
    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    handle.dispose();
  });

  testWidgets('a lost Telegram session: a line with «Retry», no retries by '
      'itself, no wizard while a profile is listed', (tester) async {
    final record = ProfileRecord(
      id: 'p-0000000a',
      name: 'Mnemos',
      chatId: -1,
      storageId: Uint8List(16),
      deviceId: Uint8List(16),
    );
    final profiles = MemoryProfilesFile(
      ProfileList([record], defaultId: record.id),
    );
    final opener = _LostOpener();
    await pumpApp(
      tester,
      profiles: profiles,
      overrides: [
        telegramBuildProvider.overrideWithValue(
          const TelegramBuild(apiId: 1, apiHash: 'test'),
        ),
        cryptoProvider.overrideWith((ref) async => crypto),
        profileOpenerProvider.overrideWith((ref) async => opener),
      ],
    );
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(seconds: 5));
    }
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    expect(find.byType(FirstRunScreen), findsNothing);
    expect(find.text(l.frSessionLost), findsOneWidget);
    expect(opener.calls, 1, reason: 'no automatic retries');
    await tester.tap(find.text(l.frRetry));
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(opener.calls, 2);
  });

  testWidgets('requirements 8.4 «Сеанс завершён после входа»: «Войти снова» '
      'on the line opens the login of the same profile, in its own folder; '
      'logged in, the profile is opened again', (tester) async {
    final record = ProfileRecord(
      id: 'p-0000000a',
      name: 'Mnemos',
      chatId: -1,
      storageId: Uint8List(16),
      deviceId: Uint8List(16),
      userId: 777,
    );
    final profiles = MemoryProfilesFile(
      ProfileList([record], defaultId: record.id),
    );
    final vault = MemoryKeyVault();
    await ProfileKeyStore(vault, crypto).tdlibKey(record.id, create: true);
    final support = Directory.systemTemp.createTempSync('mnemos_relogin');
    addTearDown(() => support.deleteSync(recursive: true));
    final opener = _LostOpener();
    final session = FakeSession({});
    final tg = FakeSessions(session);
    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(seconds: 1));
      }
    }

    await pumpApp(
      tester,
      profiles: profiles,
      vault: vault,
      overrides: [
        telegramBuildProvider.overrideWithValue(
          const TelegramBuild(apiId: 1, apiHash: 'test'),
        ),
        telegramSessionsProvider.overrideWithValue(tg),
        supportDirProvider.overrideWithValue(support.path),
        cryptoProvider.overrideWith((ref) async => crypto),
        profileOpenerProvider.overrideWith((ref) async => opener),
      ],
    );
    await settle();
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    expect(find.text(l.frSessionLost), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('startup-relogin')));
    await settle();
    expect(find.text(l.accSessionTitle), findsOneWidget);
    expect(tg.dir, endsWith('p-0000000a${Platform.pathSeparator}tdlib'));
    // The wizard's login screen: the method cards first.
    await tapKey(tester, 'fr-method-phone');
    await tester.enterText(find.byKey(const ValueKey('fr-field')), '+99966');
    await tester.pump();
    await tapKey(tester, 'fr-next');
    await tester.runAsync(() async {
      await tester.enterText(find.byKey(const ValueKey('fr-field')), '22222');
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await settle();
    // The same account: the session stays, the profile is opened again.
    expect(session.closed, isTrue);
    expect(session.loggedOut, isFalse);
    expect(find.text(l.accSessionTitle), findsNothing);
    expect(opener.calls, 2);
    expect(find.byType(FirstRunScreen), findsNothing);
  });

  testWidgets('requirements 8.4: another account is refused on the screen '
      '(«Это другой аккаунт Telegram»), the login stays; leaving, the '
      'profile is tried again only once the login client is closed '
      '(review of this branch, 1, 3)', (tester) async {
    final record = ProfileRecord(
      id: 'p-0000000b',
      name: 'Mnemos',
      chatId: -1,
      storageId: Uint8List(16),
      deviceId: Uint8List(16),
      userId: 777,
    );
    final profiles = MemoryProfilesFile(
      ProfileList([record], defaultId: record.id),
    );
    final vault = MemoryKeyVault();
    await ProfileKeyStore(vault, crypto).tdlibKey(record.id, create: true);
    final support = Directory.systemTemp.createTempSync('mnemos_relogin');
    addTearDown(() => support.deleteSync(recursive: true));
    final tg = _ReloginSessions([555, 777]);
    final opener = _CheckingOpener(tg);
    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(seconds: 1));
      }
    }

    await pumpApp(
      tester,
      profiles: profiles,
      vault: vault,
      overrides: [
        telegramBuildProvider.overrideWithValue(
          const TelegramBuild(apiId: 1, apiHash: 'test'),
        ),
        telegramSessionsProvider.overrideWithValue(tg),
        supportDirProvider.overrideWithValue(support.path),
        cryptoProvider.overrideWith((ref) async => crypto),
        profileOpenerProvider.overrideWith((ref) async => opener),
      ],
    );
    await settle();
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    await tester.tap(find.byKey(const ValueKey('startup-relogin')));
    await settle();
    await tapKey(tester, 'fr-method-phone');
    await tester.enterText(find.byKey(const ValueKey('fr-field')), '+99966');
    await tester.pump();
    await tapKey(tester, 'fr-next');
    await tester.runAsync(() async {
      await tester.enterText(find.byKey(const ValueKey('fr-field')), '22222');
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await settle();
    // Refused: the words of requirements 8.4 over a new login.
    expect(find.byKey(const ValueKey('relogin-other-account')), findsOneWidget);
    expect(find.text(l.accOtherAccount), findsOneWidget);
    expect(find.byType(LoginForm), findsOneWidget);
    expect(tg.started, hasLength(2));
    expect(tg.started.first.logOuts, 1);
    expect(tg.started.last.closed, isFalse);
    expect(opener.closedAtOpen, [true]);
    // Leaving without a login: the client closes, then the profile.
    await tester.binding.handlePopRoute();
    await settle();
    expect(find.text(l.accOtherAccount), findsNothing);
    expect(tg.started.last.closed, isTrue);
    expect(tg.started.last.loggedOut, isFalse);
    expect(opener.closedAtOpen, [true, true]);
    expect(find.text(l.frSessionLost), findsOneWidget);
  });

  group('requirements 8.4, 4.1: after the login', () {
    late MnemosL10n l;
    setUp(() async {
      l = await MnemosL10n.delegate.load(const Locale('ru'));
    });

    String problem(WidgetTester tester) => tester
        .widget<SeverityBanner>(find.byKey(const ValueKey('fr-problem')))
        .text;

    testWidgets('В6: a search cut short is an error with «Повторить»; '
        'nothing is created until it finishes; then the storage is made', (
      tester,
    ) async {
      final (:tg, :opener, :profiles, :support) = await startWizard(tester);
      tg.findFails = const NetworkError('offline');
      await logIn(tester);
      await waitFor(tester, find.byKey(const ValueKey('fr-search-failed')));
      expect(find.text(l.frSearchFailedTitle), findsOneWidget);
      expect(problem(tester), l.frNetwork);
      expect(tg.created, 0, reason: 'never a second storage by mistake');
      expect(tg.closed, isFalse);
      await tapGo(tester, find.byKey(const ValueKey('fr-retry')));
      await appOpened(tester, opener);
      expect(tg.created, 1);
      expect((await profiles.read()).profiles.single.chatId, -200);
      await closeHost(tester, opener);
    });

    // The pause ends at «now + 10 min»: with the clock fixed the text no
    // longer depends on when the suite runs (it failed across midnight).
    for (final (name, start, withDate) in [
      ('the same day: only the time', DateTime(2026, 12, 20, 12, 0), false),
      ('the next day: with the date', DateTime(2026, 12, 20, 23, 55), true),
    ]) {
      testWidgets('FLOOD_WAIT after the login (stage 3 review, minor 3), '
          '$name: a wait with its time, not «no network»; «Повторить» goes '
          'on', (tester) async {
        await withClock(Clock.fixed(start), () async {
          final (:tg, :opener, :profiles, :support) = await startWizard(tester);
          tg.findFails = const FloodWait(600, 'searchChats');
          await logIn(tester);
          await waitFor(tester, find.byKey(const ValueKey('fr-search-failed')));
          final banner = tester.widget<SeverityBanner>(
            find.byKey(const ValueKey('fr-problem')),
          );
          expect(banner.severity, Severity.waiting);
          // Same day: just «HH:MM»; another day: «<date>, HH:MM».
          final when = withDate ? r'.+, \d{1,2}:\d{2}.*' : r'\d{1,2}:\d{2}.*';
          final text = RegExp.escape(l.frWaitAt('TIME'))
              .replaceFirst('TIME', when);
          expect(banner.text, matches(RegExp('^$text\$')));
          expect(banner.text.contains(','), withDate, reason: banner.text);
          expect(banner.text, isNot(l.frNetwork));
          tg.findFails = null;
          await tapGo(tester, find.byKey(const ValueKey('fr-retry')));
          await appOpened(tester, opener);
          expect((await profiles.read()).profiles.single.chatId, -200);
          await closeHost(tester, opener);
        });
      });
    }

    testWidgets('FLOOD_WAIT without a time (stage 3 review of PR 102, '
        'owner\'s text of 19.12.2026): «Telegram просит подождать», not «too '
        'many tries»', (tester) async {
      final (:tg, :opener, :profiles, :support) = await startWizard(tester);
      tg.findFails = const FloodWait(0, 'searchChats');
      await logIn(tester);
      await waitFor(tester, find.byKey(const ValueKey('fr-search-failed')));
      final banner = tester.widget<SeverityBanner>(
        find.byKey(const ValueKey('fr-problem')),
      );
      expect(banner.severity, Severity.waiting);
      expect(banner.text, l.frFloodWait);
      expect(banner.text, isNot(l.frWaitTitle));
      await closeHost(tester, opener);
    });

    testWidgets('ПР-14: creating fails midway: «Не удалось создать», '
        '«Повторить» goes on in the channel already made, not a new one', (
      tester,
    ) async {
      final (:tg, :opener, :profiles, :support) = await startWizard(tester);
      tg.failChannel = const NetworkError('offline');
      await logIn(tester);
      await waitFor(tester, find.byKey(const ValueKey('fr-search-failed')));
      expect(find.text(l.frCreateFailedTitle), findsOneWidget);
      expect(tg.created, 1);
      expect((await profiles.read()).profiles, isEmpty);
      tg.failChannel = null;
      await tapGo(tester, find.byKey(const ValueKey('fr-retry')));
      await appOpened(tester, opener);
      expect(tg.created, 1, reason: 'the channel made is used');
      expect((await profiles.read()).profiles.single.chatId, -200);
      await closeHost(tester, opener);
    });

    testWidgets('«Прервать» and Back ask first; «Остаться» keeps the step; '
        'leaving before the storage logs out and removes the unfinished '
        'profile; the wizard starts again (ПР-14)', (tester) async {
      final (:tg, :opener, :profiles, :support) = await startWizard(tester);
      tg.findFails = const NetworkError('offline');
      await logIn(tester);
      await waitFor(tester, find.byKey(const ValueKey('fr-search-failed')));
      expect(profileDirs(support), hasLength(1));
      // The system «Назад»: the same question as «Прервать».
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text(l.frCancelTitle), findsOneWidget);
      await tester.tap(find.text(l.frStay));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('fr-search-failed')), findsOneWidget);
      expect(tg.closed, isFalse);
      await tapKey(tester, 'fr-cancel');
      expect(find.text(l.frCancelTitle), findsOneWidget);
      await tapKey(tester, 'fr-cancel-yes');
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(find.text(l.frWelcomeTitle), findsOneWidget);
      expect((tg.closed, tg.loggedOut), (true, true));
      expect(profileDirs(support), isEmpty, reason: 'nothing half-made');
      expect(tg.created, 0);
      expect((await profiles.read()).profiles, isEmpty);
      // And again from the start.
      tg
        ..step = const LoginPhone()
        ..closed = false;
      await tapKey(tester, 'fr-next');
      expect(find.text(l.frLoginHow), findsOneWidget);
    });

    testWidgets('ПР-14: the window closed in the middle: the session is '
        'logged out, the unfinished profile removed; the next start is the '
        'wizard again', (tester) async {
      final (:tg, :opener, :profiles, :support) = await startWizard(tester);
      final gate = tg.findGate = Completer<void>();
      await logIn(tester);
      await waitFor(tester, find.text(l.frSignedIn));
      // «Вход выполнен» for a moment, then the search, held on its way.
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
      // The search is on its way: Back does nothing.
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(l.frCancelTitle), findsNothing);
      expect(profileDirs(support), hasLength(1));
      // The window closes.
      await tester.pumpWidget(const SizedBox());
      gate.complete();
      // The wizard's clean-up runs on (real I/O and microtasks).
      for (var i = 0; i < 60 && profileDirs(support).isNotEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect((tg.closed, tg.loggedOut), (true, true));
      expect(profileDirs(support), isEmpty);
      expect(tg.created, 0);
      // The next start: the wizard from the beginning.
      tg
        ..step = const LoginPhone()
        ..closed = false;
      await pumpApp(
        tester,
        profiles: profiles,
        overrides: wizardOverrides(tg, opener, support),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pumpAndSettle();
      expect(find.text(l.frWelcomeTitle), findsOneWidget);
    });

    testWidgets('requirements 4.1, second device: «Проверить снова» while '
        'there is no password; «Первого устройства больше нет» → Back; '
        '«Начать заново» needs the typed word and names the action; the '
        'own channel is deleted, a new storage made', (tester) async {
      final (:tg, :opener, :profiles, :support) = await startWizard(tester);
      await storageIn(tester, tg, -300);
      tg.found = [channelOf(-300, 'Mnemos')];
      await logIn(tester);
      await waitFor(tester, find.byKey(const ValueKey('fr-second-device')));
      expect(find.text(l.frSecondDeviceTitle), findsOneWidget);
      expect(find.text(l.frSecondDeviceText('Mnemos')), findsOneWidget);
      expect(tg.created, 0);
      await tapKey(tester, 'fr-check-again');
      expect(problem(tester), l.frStillNoPassword);
      // ПР-11: the rare ways are small links, not the main button.
      expect(
        find.ancestor(
          of: find.byKey(const ValueKey('fr-first-gone')),
          matching: find.byType(FilledButton),
        ),
        findsNothing,
      );
      await tapKey(tester, 'fr-first-gone');
      expect(find.text(l.frFirstDeviceGoneTitle), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('fr-second-device')), findsOneWidget);
      await tapKey(tester, 'fr-first-gone');
      await tapKey(tester, 'fr-to-start-over');
      expect(find.text(l.frStartOverText('Mnemos')), findsOneWidget);
      // ПР-11, ПР-12 (review of PR 64): the deletion is not the main
      // button; «Оставить» is next to it and goes back.
      ButtonStyleButton go() => tester.widget<ButtonStyleButton>(
        find.byKey(const ValueKey('fr-start-over-go')),
      );
      expect(go(), isNot(isA<FilledButton>()));
      expect(find.text(l.frStartOverButton), findsOneWidget);
      expect(go().onPressed, isNull);
      await tapKey(tester, 'fr-start-over-keep');
      expect(find.text(l.frFirstDeviceGoneTitle), findsOneWidget);
      await tapKey(tester, 'fr-to-start-over');
      // 200% font: the two buttons wrap, nothing overflows.
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('fr-start-over-keep')), findsOneWidget);
      tester.platformDispatcher.clearTextScaleFactorTestValue();
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('fr-start-over-word')),
        'удали',
      );
      await tester.pump();
      expect(go().onPressed, isNull);
      expect(tg.deletedStorages, isEmpty);
      await tester.enterText(
        find.byKey(const ValueKey('fr-start-over-word')),
        l.frStartOverWord.toUpperCase(),
      );
      await tester.pump();
      expect(go().onPressed, isNotNull);
      await tapGo(tester, find.byKey(const ValueKey('fr-start-over-go')));
      await appOpened(tester, opener);
      expect(tg.deletedStorages, [-300]);
      expect(tg.created, 1);
      expect((await profiles.read()).profiles.single.chatId, -200);
      await closeHost(tester, opener);
    });

    testWidgets('owner\'s decision 5б: a channel with posts of the user — the '
        'screen says only the messages of Mnemos go; Back and «Оставить» '
        'leave it (ПР-14); then only they are deleted, the posts and the '
        'channel stay, a new storage is made in a new channel', (tester) async {
      final (:tg, :opener, :profiles, :support) = await startWizard(tester);
      await storageIn(tester, tg, -300);
      final ch = tg.channels[-300]!;
      final post = ch.post('my own post');
      final photo = ch.post(null, service: false);
      ch.post('μj1:a journal record');
      tg.found = [channelOf(-300, 'Notes')];
      await logIn(tester);
      await waitFor(tester, find.byKey(const ValueKey('fr-second-device')));
      await tapKey(tester, 'fr-first-gone');
      await tapKey(tester, 'fr-to-start-over');
      expect(find.text(l.frStartOverTextKeep('Notes')), findsOneWidget);
      expect(find.text(l.frStartOverText('Notes')), findsNothing);
      // ПР-14: Back leaves it, nothing deleted.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text(l.frFirstDeviceGoneTitle), findsOneWidget);
      await tapKey(tester, 'fr-to-start-over');
      await tapKey(tester, 'fr-start-over-keep');
      expect(find.text(l.frFirstDeviceGoneTitle), findsOneWidget);
      expect(tg.keptStorages, isEmpty);
      expect(tg.deletedStorages, isEmpty);
      await tapKey(tester, 'fr-to-start-over');
      expect(find.text(l.frStartOverTextKeep('Notes')), findsOneWidget);
      final go = find.byKey(const ValueKey('fr-start-over-go'));
      expect(tester.widget<ButtonStyleButton>(go), isNot(isA<FilledButton>()));
      expect(tester.widget<ButtonStyleButton>(go).onPressed, isNull);
      await tester.enterText(
        find.byKey(const ValueKey('fr-start-over-word')),
        l.frStartOverWord,
      );
      await tester.pump();
      await tapGo(tester, go);
      await appOpened(tester, opener);
      expect(tg.deletedStorages, isEmpty);
      expect(tg.keptStorages, [-300]);
      expect(ch.messages.map((m) => m.id), [post, photo]);
      expect(tg.created, 1);
      expect((await profiles.read()).profiles.single.chatId, -200);
      await closeHost(tester, opener);
    });

    testWidgets('requirements 4.1, second device: a password set meanwhile '
        'opens its field — from «Проверить снова», and from «Начать '
        'заново» right before deleting (nothing deleted)', (tester) async {
      final (:tg, :opener, :profiles, :support) = await startWizard(tester);
      await storageIn(tester, tg, -300);
      tg.found = [channelOf(-300, 'Mnemos')];
      await logIn(tester);
      await waitFor(tester, find.byKey(const ValueKey('fr-second-device')));
      await tapKey(tester, 'fr-first-gone');
      await tapKey(tester, 'fr-to-start-over');
      await tester.enterText(
        find.byKey(const ValueKey('fr-start-over-word')),
        l.frStartOverWord,
      );
      await tester.pump();
      await passwordSetElsewhere(tester, tg, -300);
      await tapGo(tester, find.byKey(const ValueKey('fr-start-over-go')));
      await waitFor(tester, find.text(l.frUnlockTitle));
      expect(tg.deletedStorages, isEmpty);
      expect(tg.created, 0);
    });

    testWidgets('requirements 4.1, second device: «Проверить снова» after the '
        'password was set: the password field', (tester) async {
      final (:tg, :opener, :profiles, :support) = await startWizard(tester);
      await storageIn(tester, tg, -300);
      tg.found = [channelOf(-300, 'Mnemos')];
      await logIn(tester);
      await waitFor(tester, find.byKey(const ValueKey('fr-second-device')));
      await passwordSetElsewhere(tester, tg, -300);
      await tapKey(tester, 'fr-check-again');
      await waitFor(tester, find.text(l.frUnlockTitle));
      expect(find.byKey(const ValueKey('fr-problem')), findsNothing);
    });

    testWidgets('«Начать заново» in a channel of another owner: it is kept, '
        'the text says how to delete it, no word to type; a new storage is '
        'made', (tester) async {
      final (:tg, :opener, :profiles, :support) = await startWizard(tester);
      await storageIn(tester, tg, -310);
      tg.found = [
        channelOf(
          -310,
          'Shared',
          owner: false,
          check: const ChannelCheck(isOwner: false),
        ),
      ];
      await logIn(tester);
      await waitFor(tester, find.byKey(const ValueKey('fr-second-device')));
      await tapKey(tester, 'fr-first-gone');
      await tapKey(tester, 'fr-to-start-over');
      expect(find.text(l.frStartOverNotOwner('Shared')), findsOneWidget);
      expect(find.byKey(const ValueKey('fr-start-over-word')), findsNothing);
      await tapGo(tester, find.byKey(const ValueKey('fr-start-over-go')));
      await appOpened(tester, opener);
      expect(tg.deletedStorages, isEmpty);
      expect(tg.channels, contains(-310));
      expect(tg.created, 1);
      await closeHost(tester, opener);
    });

    testWidgets('the list: a storage without a password is marked and leads '
        'to the second-device screen (Back returns); an unfinished channel: '
        '«Удалить» asks first and deletes only the own one; «Достроить» makes '
        'the storage there', (tester) async {
      final (:tg, :opener, :profiles, :support) = await startWizard(tester);
      await storageIn(tester, tg, -401, password: 'password of -401!');
      await storageIn(tester, tg, -402);
      tg.found = [
        channelOf(-401, 'Личное'),
        channelOf(-402, 'Без пароля'),
        channelOf(-500, 'Mnemos (mine)', kind: StorageChannelKind.unfinished),
        channelOf(
          -501,
          'Mnemos (shared)',
          kind: StorageChannelKind.unfinished,
          owner: false,
          check: const ChannelCheck(isOwner: false),
        ),
      ];
      await logIn(tester);
      await waitFor(tester, find.byKey(const ValueKey('fr-ch--500')));
      Finder inRow(int id, String text) => find.descendant(
        of: find.byKey(ValueKey('fr-ch-$id')),
        matching: find.text(text),
      );
      expect(inRow(-402, l.frNoPasswordMark), findsOneWidget);
      expect(
        tester
            .widget<CheckboxListTile>(find.byKey(const ValueKey('fr-ch--401')))
            .value,
        isTrue,
      );
      expect(find.text(l.frConnect), findsOneWidget, reason: 'one to connect');
      expect(find.text(l.frStorageUnfinished), findsNWidgets(2));
      // Not the owner: nothing to delete (INVARIANTS #38).
      expect(inRow(-501, l.frDelete), findsNothing);
      expect(inRow(-501, l.frFinish), findsOneWidget);

      await tapKey(tester, 'fr-ch--402');
      expect(find.byKey(const ValueKey('fr-second-device')), findsOneWidget);
      expect(find.text(l.frSecondDeviceText('Без пароля')), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('fr-ch--500')), findsOneWidget);

      await tapIt(tester, inRow(-500, l.frDelete));
      expect(find.text(l.frDeleteText('Mnemos (mine)')), findsOneWidget);
      await tapIt(tester, find.text(l.frStay));
      expect(tg.deleted, isEmpty, reason: '«Остаться» deletes nothing');
      await tapIt(tester, inRow(-500, l.frDelete));
      // The search after the delete no longer finds it.
      tg.found = [
        for (final c in tg.found)
          if (c.chatId != -500) c,
      ];
      await tapIt(
        tester,
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text(l.frDelete),
        ),
      );
      await waitFor(tester, find.byKey(const ValueKey('fr-ch--501')));
      expect(tg.deleted, [-500]);
      expect(find.byKey(const ValueKey('fr-ch--500')), findsNothing);

      await tapGo(tester, inRow(-501, l.frFinish));
      await appOpened(tester, opener);
      expect(tg.created, 0);
      expect((await profiles.read()).profiles.single.chatId, -501);
      await closeHost(tester, opener);
    });

    testWidgets('requirements 8.4: an unfinished channel of the account, '
        'nothing else: finished silently, no list', (tester) async {
      final (:tg, :opener, :profiles, :support) = await startWizard(tester);
      tg.found = [
        channelOf(-500, 'Mnemos', kind: StorageChannelKind.unfinished),
      ];
      await logIn(tester);
      await appOpened(tester, opener);
      expect(tg.created, 0);
      expect((await profiles.read()).profiles.single.chatId, -500);
      await closeHost(tester, opener);
    });

    testWidgets('Telegram refuses a channel: the error and the empty '
        'channels; one of another owner warns that the owner can delete it; '
        'an unfit one cannot be used; a fit one becomes the storage', (
      tester,
    ) async {
      final (:tg, :opener, :profiles, :support) = await startWizard(tester);
      tg
        ..restricted = true
        ..found = [
          channelOf(-600, 'mine', kind: StorageChannelKind.other),
          channelOf(
            -601,
            'a friend\'s',
            kind: StorageChannelKind.other,
            owner: false,
            check: const ChannelCheck(isOwner: false),
          ),
          channelOf(
            -602,
            'auto-delete',
            kind: StorageChannelKind.other,
            check: const ChannelCheck(autoDeleteSeconds: 86400),
          ),
        ];
      await logIn(tester);
      await waitFor(tester, find.text(l.frRestrictedText));
      expect(problem(tester), l.frCannotCreate);
      Finder inRow(int id, String text) => find.descendant(
        of: find.byKey(ValueKey('fr-ch-$id')),
        matching: find.text(text),
      );
      expect(inRow(-600, l.frChannelEmpty), findsOneWidget);
      expect(inRow(-601, l.frNotOwner), findsOneWidget);
      expect(inRow(-602, l.frChannelUnfit), findsOneWidget);
      FilledButton use(int id) => tester.widget<FilledButton>(
        find.descendant(
          of: find.byKey(ValueKey('fr-ch-$id')),
          matching: find.byType(FilledButton),
        ),
      );
      expect(use(-600).onPressed, isNotNull);
      expect(use(-601).onPressed, isNotNull);
      expect(use(-602).onPressed, isNull);
      await tapGo(
        tester,
        find.descendant(
          of: find.byKey(const ValueKey('fr-ch--600')),
          matching: find.byType(FilledButton),
        ),
      );
      await appOpened(tester, opener);
      expect((await profiles.read()).profiles.single.chatId, -600);
      await closeHost(tester, opener);
    });

    testWidgets('SYNC-13-a (stage 3 review, В4): a public channel or one '
        'with posts of the user is not offered; one that got a post after '
        'the list is refused when used, and nothing is created in it', (
      tester,
    ) async {
      final (:tg, :opener, :profiles, :support) = await startWizard(tester);
      tg
        ..restricted = true
        ..found = [
          channelOf(-610, 'empty', kind: StorageChannelKind.other),
          channelOf(-611, 'public', kind: StorageChannelKind.other),
          channelOf(-612, 'with photos', kind: StorageChannelKind.other),
          channelOf(-613, 'gone', kind: StorageChannelKind.other),
        ]
        ..newStorageChecks.addAll({
          -611: const NewStorageCheck(
            check: ChannelCheck(),
            isPublic: true,
            isEmpty: true,
          ),
          -612: const NewStorageCheck(
            check: ChannelCheck(),
            isPublic: false,
            isEmpty: false,
          ),
          -613: null,
        });
      await logIn(tester);
      await waitFor(tester, find.text(l.frRestrictedText));
      expect(find.byKey(const ValueKey('fr-ch--610')), findsOneWidget);
      for (final id in [-611, -612, -613]) {
        expect(find.byKey(ValueKey('fr-ch-$id')), findsNothing);
      }
      // A post arrives in the listed channel before «use».
      tg
        ..newStorageChecks[-610] = const NewStorageCheck(
          check: ChannelCheck(),
          isPublic: false,
          isEmpty: false,
        )
        ..newStorageAsked.clear();
      await tapGo(
        tester,
        find.descendant(
          of: find.byKey(const ValueKey('fr-ch--610')),
          matching: find.byType(FilledButton),
        ),
      );
      await tester.pumpAndSettle();
      expect(tg.newStorageAsked, [-610]);
      expect(problem(tester), l.frChannelNotEmpty);
      expect(find.byKey(const ValueKey('fr-ch--610')), findsNothing);
      expect((await profiles.read()).profiles, isEmpty);
      await closeHost(tester, opener);
    });
  });

  testWidgets('a profile whose key is gone: the honest text, no promise of '
      'a password (CRYPTO_SPEC.md 10)', (tester) async {
    final record = ProfileRecord(
      id: 'p-0000000a',
      name: 'Mnemos',
      chatId: -1,
      storageId: Uint8List(16),
      deviceId: Uint8List(16),
    );
    await pumpApp(
      tester,
      profiles: MemoryProfilesFile(ProfileList([record], defaultId: record.id)),
      overrides: [
        telegramBuildProvider.overrideWithValue(
          const TelegramBuild(apiId: 1, apiHash: 'test'),
        ),
        cryptoProvider.overrideWith((ref) async => crypto),
        profileOpenerProvider.overrideWith((ref) async => _KeyGoneOpener()),
      ],
    );
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(seconds: 5));
    }
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    expect(find.byType(FirstRunScreen), findsNothing);
    expect(find.text(l.keyMissingNoPassword('Mnemos')), findsOneWidget);
    expect(find.text(l.frOpenFailed), findsNothing);
  });
}

final class _KeyGoneOpener implements ProfileOpener {
  @override
  Future<bool> checkStrict(ProfileRecord r, Uint8List password) async => false;

  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    required bool unattended,
    AcceptedKeys? loginKeys,
    StrictSecret? secret,
  }) async => throw const ProfileKeyMissing('mk');
}

/// Each start is a new client whose code logs in as the next of [users].
final class _ReloginSessions implements TelegramSessions {
  _ReloginSessions(this.users);
  final List<int> users;
  final started = <_UserSession>[];

  @override
  Future<TelegramSession> start(String dir, Uint8List dbKey) async {
    final s = _UserSession(users[started.length]);
    started.add(s);
    return s;
  }
}

class _UserSession extends FakeSession {
  _UserSession(this.user) : super({});
  final int user;
  @override
  Future<void> submitCode(String code) async => emit(LoginReady(user));
}

/// [SessionLost] every time; notes whether every login client was closed
/// when the profile was opened (rule 31: one client per folder).
final class _CheckingOpener implements ProfileOpener {
  _CheckingOpener(this.tg);
  final _ReloginSessions tg;
  final closedAtOpen = <bool>[];

  @override
  Future<bool> checkStrict(ProfileRecord r, Uint8List password) async => false;

  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    required bool unattended,
    AcceptedKeys? loginKeys,
    StrictSecret? secret,
  }) async {
    closedAtOpen.add(tg.started.every((s) => s.closed));
    throw const SessionLost('LoginPhone');
  }
}

final class _LostOpener implements ProfileOpener {
  @override
  Future<bool> checkStrict(ProfileRecord r, Uint8List password) async => false;

  int calls = 0;
  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    required bool unattended,
    AcceptedKeys? loginKeys,
    StrictSecret? secret,
  }) async {
    calls++;
    throw const SessionLost('LoginPhone');
  }
}
