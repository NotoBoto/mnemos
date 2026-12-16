// The wizard's screens: the router gate, login, the storage, the answers.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profile_opener.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/first_run/first_run_providers.dart';
import 'package:mnemos/src/first_run/key_clipboard.dart';
import 'package:mnemos/src/first_run/key_printer.dart';
import 'package:mnemos/src/first_run/first_run_screen.dart';
import 'package:mnemos/src/first_run/telegram_session.dart';
import 'package:mnemos/src/lock/secret_screen.dart';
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
        LoginProblemKind;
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
});

/// Pages sent to print, as text.
final printed = <String>[];

/// The clipboard of the tests: what was copied as a secret.
final class _Clip implements SecretClipboard {
  final secret = <String>[];
  @override
  Future<void> copySecret(String text) async => secret.add(text);
  @override
  Future<String?> read() async => secret.isEmpty ? null : secret.last;
  @override
  Future<void> clear() async => secret.clear();
}

final clip = _Clip();

class _FakePrinter implements KeyPrinter {
  @override
  Future<bool> print(Uint8List page) async {
    printed.add(utf8.decode(page));
    return true;
  }
}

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
    overrides: [
      telegramBuildProvider.overrideWithValue(
        const TelegramBuild(apiId: 1, apiHash: 'test', testDc: true),
      ),
      telegramSessionsProvider.overrideWithValue(FakeSessions(tg)),
      supportDirProvider.overrideWithValue(support.path),
      keyPrinterProvider.overrideWithValue(_FakePrinter()),
      keyClipboardProvider.overrideWithValue(KeyClipboard(clip)),
      cryptoProvider.overrideWith((ref) async => crypto),
      firstRunKeysServiceProvider.overrideWithValue(
        KeysService(
          crypto,
          opsLimit: KeysFormat.minOpsLimit,
          memLimitKiB: KeysFormat.minMemLimitKiB,
        ),
      ),
      profileOpenerProvider.overrideWith((ref) async {
        opener.keys = await ref.watch(profileKeysProvider.future);
        return opener;
      }),
    ],
  );
  expect(find.byType(FirstRunScreen), findsOneWidget);
  // The wizard is made with real I/O (keys, the profiles folder).
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 200)),
  );
  await tester.pumpAndSettle();
  return (tg: tg, opener: opener, profiles: profiles);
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

  testWidgets('no profile: the wizard in four phases; login, «Вход '
      'выполнен», password strength, the recovery key with its QR, two '
      'words, account security; the profile is listed; the final screen', (
    tester,
  ) async {
    final (:tg, :opener, :profiles) = await startWizard(tester);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    expect(find.text(l.frWelcomeTitle), findsOneWidget);
    expect(find.byKey(const ValueKey('fr-phase')), findsNothing);
    expect(find.byKey(const ValueKey('fr-cancel')), findsNothing);

    Future<void> waitFor(Finder f) async {
      for (var i = 0; i < 100 && f.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(f, findsOneWidget);
    }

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

    Future<void> tap(Key k) async {
      await tester.ensureVisible(find.byKey(k));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.byKey(k));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();
    }

    Future<void> type(Key k, String text) async {
      await tester.enterText(find.byKey(k), text);
      await tester.pump();
    }

    await tap(const ValueKey('fr-next'));
    expect(find.text(l.frPhoneTitle), findsWidgets);
    // The ways to log in are cards; on a phone the number comes first.
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('fr-method-phone'))).dy,
      lessThan(
        tester.getTopLeft(find.byKey(const ValueKey('fr-method-qr'))).dy,
      ),
    );
    await tap(const ValueKey('fr-method-phone'));
    await type(const ValueKey('fr-field'), '+99966');
    await tap(const ValueKey('fr-next'));
    expect(find.text(l.frCodeTitle), findsOneWidget);
    // The 5-digit code goes by itself.
    await tester.runAsync(() async {
      await tester.enterText(find.byKey(const ValueKey('fr-field')), '22222');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    expect(find.text(l.frSignedIn), findsOneWidget);
    // Nothing found in the account: a new storage at once, quick or
    // detailed (8.4); the quick one first.
    await waitFor(find.text(l.frModeTitle));
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('fr-mode-quick'))).dy,
      lessThan(
        tester.getTopLeft(find.byKey(const ValueKey('fr-mode-detailed'))).dy,
      ),
    );
    await tap(const ValueKey('fr-mode-detailed'));
    await waitFor(find.text(l.frPasswordTitle));
    expect(find.text(l.frPhaseStorage(1, 4)), findsOneWidget);
    expect(find.byKey(const ValueKey('fr-cancel')), findsOneWidget);

    // Empty by default (owner's decision 17.12.2026, replaces the phrase
    // of #49): hidden by dots, captures allowed, nothing to go on with.
    String text(String k) =>
        tester.widget<TextField>(find.byKey(ValueKey(k))).controller!.text;
    FilledButton next() =>
        tester.widget<FilledButton>(find.byKey(const ValueKey('fr-next')));
    await waitFor(find.byKey(const ValueKey('fr-pw')));
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
    }
    expect(text('fr-pw'), isEmpty);
    expect(text('fr-pw2'), isEmpty);
    expect(
      tester.widget<TextField>(find.byKey(const ValueKey('fr-pw'))).obscureText,
      isTrue,
    );
    expect(next().onPressed, isNull);
    expect(SecureWindow.instance.held, isFalse);
    expect(find.text(l.frSuggestedHint), findsNothing);
    // «Предложить фразу»: a phrase of English words, shown, in both fields.
    await tap(const ValueKey('fr-suggest'));
    final phrase = text('fr-pw');
    expect(phrase.split(' ').length, inInclusiveRange(5, 6));
    expect(RegExp(r'^[a-z ]+$').hasMatch(phrase), isTrue);
    expect(text('fr-pw2'), phrase);
    expect(
      tester.widget<TextField>(find.byKey(const ValueKey('fr-pw'))).obscureText,
      isFalse,
    );
    expect(next().onPressed, isNotNull);
    // Question 8 (17.12.2026): the phrase shown is out of captures, with
    // a line under the field.
    expect(SecureWindow.instance.held, isTrue);
    expect(find.text(l.frSuggestedHint), findsOneWidget);
    // One's own password: the phrase leaves the second field as well.
    await type(const ValueKey('fr-pw'), 'short');
    expect(text('fr-pw2'), isEmpty);
    expect(find.text(l.frSuggestedHint), findsNothing);
    // Hidden by dots: captures allowed again.
    await tester.tap(find.byTooltip(l.frHide));
    await tester.pumpAndSettle();
    expect(SecureWindow.instance.held, isFalse);
    await type(const ValueKey('fr-pw2'), 'short');
    expect(next().onPressed, isNull, reason: 'under 12 characters');
    await tap(const ValueKey('fr-suggest'));
    expect(next().onPressed, isNotNull);
    expect(find.text(l.frStrength(l.frStrength4)), findsOneWidget);
    await tap(const ValueKey('fr-next'));

    expect(find.text(l.frKeyTitle), findsOneWidget);
    expect(SecureWindow.instance.held, isTrue);
    expect(find.byType(QrView), findsOneWidget);
    final words = tester
        .widget<RecoveryWordsGrid>(find.byType(RecoveryWordsGrid))
        .words;
    expect(words, hasLength(24));
    expect(find.text(words[23]), findsOneWidget);
    // «Скопировать»: as a secret, with the 5-minute line (8.4).
    clip.secret.clear();
    await tap(const ValueKey('fr-key-copy'));
    expect(clip.secret, [words.join(' ')]);
    expect(find.text(l.frKeyCopied), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    printed.clear();
    await tap(const ValueKey('fr-key-print'));
    expect(printed, hasLength(1), reason: 'the phone prints the key');
    for (final w in words) {
      expect(printed.single, contains('<td>$w</td>'));
    }
    expect(find.byKey(const ValueKey('fr-key-save')), findsNothing);
    await tap(const ValueKey('fr-next'));
    expect(find.text(l.frVerifyTitle), findsOneWidget);
    String wordFor(Key k) {
      final label = tester
          .widget<TextField>(find.byKey(k))
          .decoration!
          .labelText!;
      final n = int.parse(RegExp(r'\d+').firstMatch(label)!.group(0)!);
      return words[n - 1];
    }

    // The fields keep the words out of the keyboard's dictionary.
    final f1 = tester.widget<TextField>(find.byKey(const ValueKey('fr-w1')));
    expect(
      (f1.autocorrect, f1.enableSuggestions, f1.keyboardType),
      (false, false, TextInputType.visiblePassword),
    );
    // Autocomplete: four letters name the word; a tap puts it in.
    final first = wordFor(const ValueKey('fr-w1'));
    if (first.length > 4) {
      await type(const ValueKey('fr-w1'), first.substring(0, 4));
      await tap(ValueKey('fr-suggest-$first'));
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('fr-w1')))
            .controller!
            .text,
        first,
      );
    } else {
      await type(const ValueKey('fr-w1'), first);
    }
    await type(const ValueKey('fr-w2'), wordFor(const ValueKey('fr-w2')));
    await tester.tap(find.byKey(const ValueKey('fr-next')));
    // Real work (keys, the channel) under a spinner, then «Настройка».
    await waitFor(find.text(l.frSecurityTitle));
    expect(find.text(l.frPhaseSetup), findsOneWidget);
    expect(find.byKey(const ValueKey('fr-cancel')), findsNothing);
    expect(find.byKey(const ValueKey('fr-finish-later')), findsOneWidget);
    expect(find.text(l.frTwoFaOff), findsOneWidget);
    await tap(const ValueKey('fr-ttl'));
    expect(tg.ttl, 730, reason: 'only on the tap (rule 23)');
    // The profile is written now (a spinner runs: no settling).
    await tester.tap(find.byKey(const ValueKey('fr-next')));
    await waitFor(find.text(l.frProtectTitle));
    await tester.pumpAndSettle();
    final list = await profiles.read();
    expect(list.profiles.single.chatId, -200);
    expect(list.defaultId, list.profiles.single.id);
    expect(opener.opened, isEmpty, reason: 'opened by the start-up path');
    await tap(const ValueKey('fr-protect-skip'));
    expect(find.text(l.frBackupTitle), findsOneWidget);
    await tap(const ValueKey('fr-yes'));
    expect(find.text(l.frMirrorTitle), findsOneWidget);
    // The system «Назад» goes one step back inside the wizard.
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text(l.frBackupTitle), findsOneWidget);
    await tap(const ValueKey('fr-yes'));
    await tap(const ValueKey('fr-later'));
    // The answers are kept (stage 5 and stage 7 ask the ones who agreed).
    expect(wizardStore.value('first_run_backup'), 'yes');
    expect(wizardStore.value('first_run_mirror'), 'later');
    // The final screen: what is done and what is left.
    expect(find.text(l.frReadyTitle), findsOneWidget);
    expect(find.text(l.frReadyBackup), findsOneWidget);
    expect(find.text(l.frDoneLater(l.frDoneMirror)), findsOneWidget);
    expect(find.text(l.frDoneLater(l.frDoneLock)), findsOneWidget);
    await tap(const ValueKey('fr-open'));
    expect(find.byType(FirstRunScreen), findsNothing);
    for (var i = 0; i < 40 && opener.opened.isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
    }
    expect(opener.opened, [list.profiles.single.id]);
    expect(find.byKey(const ValueKey('startup-error')), findsNothing);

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
    // One host per process: closed for real before the next test.
    final container = ProviderScope.containerOf(
      tester.element(find.byType(Scaffold).first),
    );
    await tester.runAsync(
      () async => (await container.read(coreHostProvider.future)).dispose(),
    );
    for (final d in opener.dbs) {
      d.close();
    }
  });

  testWidgets('the phone number goes once: «OK» on the keyboard and '
      '«Далее» while it is on its way; a late refusal is not shown on the '
      'code step', (tester) async {
    final (:tg, :opener, :profiles) = await startWizard(tester);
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
    final (:tg, :opener, :profiles) = await startWizard(tester);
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
      final (:tg, :opener, :profiles) = await startWizard(tester);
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
    final (:tg, :opener, :profiles) = await startWizard(tester);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    tg.found = [
      const FoundChannel(
        chatId: -400,
        title: 'Mnemos',
        kind: StorageChannelKind.storage,
        isOwner: true,
        check: ChannelCheck(),
      ),
    ];
    Future<void> tapIt(Finder f) async {
      await tester.ensureVisible(f);
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(f);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();
    }

    await tapIt(find.byKey(const ValueKey('fr-next')));
    await tapIt(find.byKey(const ValueKey('fr-method-phone')));
    await tester.enterText(find.byKey(const ValueKey('fr-field')), '+99966');
    await tester.pump();
    await tapIt(find.byKey(const ValueKey('fr-next')));
    await tester.runAsync(() async {
      await tester.enterText(find.byKey(const ValueKey('fr-field')), '22222');
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    for (
      var i = 0;
      i < 100 && find.byKey(const ValueKey('fr-ch--400')).evaluate().isEmpty;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    // Checked already: one storage, one button.
    expect(
      tester
          .widget<CheckboxListTile>(find.byKey(const ValueKey('fr-ch--400')))
          .value,
      isTrue,
    );
    await tapIt(find.byKey(const ValueKey('fr-connect')));
    expect(find.text(l.frUnlockTitle), findsOneWidget);
    // One storage: nothing to put off.
    expect(find.byKey(const ValueKey('fr-later')), findsNothing);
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
      await tapIt(find.byKey(const ValueKey('fr-next')));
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
    final (:tg, :opener, :profiles) = await startWizard(tester);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    await tester.runAsync(() async {
      for (final id in [-401, -402]) {
        final ch = tg.channels[id] = InMemoryChannelBackend(chatId: id);
        final made = await createStorage(
          crypto: crypto,
          channel: ch,
          password: Uint8List.fromList(utf8.encode('password of $id!')),
          keysService: KeysService(
            crypto,
            opsLimit: KeysFormat.minOpsLimit,
            memLimitKiB: KeysFormat.minMemLimitKiB,
          ),
        );
        made.recoveryKey?.dispose();
        made.keys.dispose();
      }
    });
    tg.found = [
      for (final (id, t) in [(-401, 'Личное'), (-402, 'Работа')])
        FoundChannel(
          chatId: id,
          title: t,
          kind: StorageChannelKind.storage,
          isOwner: true,
          check: const ChannelCheck(),
        ),
    ];
    Future<void> tapIt(Finder f) async {
      await tester.ensureVisible(f);
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(f);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();
    }

    Future<void> waitFor(Finder f) async {
      for (var i = 0; i < 100 && f.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(f, findsOneWidget);
    }

    await tapIt(find.byKey(const ValueKey('fr-next')));
    await tapIt(find.byKey(const ValueKey('fr-method-phone')));
    await tester.enterText(find.byKey(const ValueKey('fr-field')), '+99966');
    await tester.pump();
    await tapIt(find.byKey(const ValueKey('fr-next')));
    await tester.runAsync(() async {
      await tester.enterText(find.byKey(const ValueKey('fr-field')), '22222');
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await waitFor(find.byKey(const ValueKey('fr-connect')));
    bool checked(int id) => tester
        .widget<CheckboxListTile>(find.byKey(ValueKey('fr-ch-$id')))
        .value!;
    expect((checked(-401), checked(-402)), (true, true));
    expect(find.text(l.frConnectChosen(2)), findsOneWidget);
    expect(find.text(l.frChooseHint), findsOneWidget);
    await tapIt(find.byKey(const ValueKey('fr-ch--402')));
    expect(find.text(l.frConnectChosen(1)), findsOneWidget);
    await tapIt(find.byKey(const ValueKey('fr-ch--402')));
    await tapIt(find.byKey(const ValueKey('fr-connect')));
    expect(find.text(l.frUnlockWhich('Личное', 1, 2)), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('fr-unlock')),
      'password of -401!',
    );
    // «Работаю…» spins: no settling until the storage is open.
    await tester.tap(find.byKey(const ValueKey('fr-next')));
    await waitFor(find.text(l.frUnlockWhich('Работа', 2, 2)));
    await tester.pumpAndSettle();
    expect((await profiles.read()).profiles.single.name, 'Личное');
    await tester.enterText(
      find.byKey(const ValueKey('fr-unlock')),
      'password of -402!',
    );
    await tester.tap(find.byKey(const ValueKey('fr-next')));
    // Its own login, on the login screen (QR or number).
    await waitFor(find.text(l.frExtraLoginTitle('Работа')));
    await tester.pumpAndSettle();
    expect(find.text(l.frExtraLoginText), findsOneWidget);
    expect(find.byKey(const ValueKey('fr-method-phone')), findsOneWidget);
    await tapIt(find.byKey(const ValueKey('fr-later')));
    await waitFor(find.text(l.frSecurityTitle));
    await tester.pumpAndSettle();
    await tapIt(find.byKey(const ValueKey('fr-finish-later')));
    await tapIt(find.byKey(const ValueKey('fr-later-yes')));
    await waitFor(find.byKey(const ValueKey('fr-ready')));
    expect(find.text(l.frDoneStorage('Личное')), findsOneWidget);
    expect(find.text(l.frDoneLater(l.frDoneStorage('Работа'))), findsOneWidget);
    expect(find.byKey(const ValueKey('fr-later-hint')), findsOneWidget);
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

  group('3b checklist: parts with no test before (STAGE_03 «Сверка»)', () {
    late MnemosL10n l;

    Future<void> tapIt(WidgetTester tester, Finder f) async {
      await tester.ensureVisible(f);
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(f);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();
    }

    Future<void> waitFor(WidgetTester tester, Finder f) async {
      for (var i = 0; i < 100 && f.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(f, findsWidgets);
    }

    /// Welcome → phone → code; the search runs after it.
    Future<void> login(WidgetTester tester) async {
      l = await MnemosL10n.delegate.load(const Locale('ru'));
      await tapIt(tester, find.byKey(const ValueKey('fr-next')));
      await tapIt(tester, find.byKey(const ValueKey('fr-method-phone')));
      await tester.enterText(find.byKey(const ValueKey('fr-field')), '+99966');
      await tester.pump();
      await tapIt(tester, find.byKey(const ValueKey('fr-next')));
      await tester.runAsync(() async {
        await tester.enterText(find.byKey(const ValueKey('fr-field')), '22222');
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
    }

    /// Password (the suggested phrase) → the key; returns its words.
    Future<List<String>> toKey(WidgetTester tester) async {
      await waitFor(tester, find.text(l.frModeTitle));
      await tapIt(tester, find.byKey(const ValueKey('fr-mode-detailed')));
      await waitFor(tester, find.text(l.frPasswordTitle));
      await tapIt(tester, find.byKey(const ValueKey('fr-suggest')));
      await tapIt(tester, find.byKey(const ValueKey('fr-next')));
      expect(find.text(l.frKeyTitle), findsOneWidget);
      return tester
          .widget<RecoveryWordsGrid>(find.byType(RecoveryWordsGrid))
          .words;
    }

    testWidgets('an unfinished channel: «Удалить» asks first and deletes '
        'only the own one; «Достроить» goes on to the password', (
      tester,
    ) async {
      final (:tg, :opener, :profiles) = await startWizard(tester);
      tg.found = [
        const FoundChannel(
          chatId: -500,
          title: 'Mnemos (mine)',
          kind: StorageChannelKind.unfinished,
          isOwner: true,
          check: ChannelCheck(),
        ),
        const FoundChannel(
          chatId: -501,
          title: 'Mnemos (shared)',
          kind: StorageChannelKind.unfinished,
          isOwner: false,
          check: ChannelCheck(isOwner: false),
        ),
      ];
      await login(tester);
      await waitFor(tester, find.byKey(const ValueKey('fr-ch--500')));
      expect(find.text(l.frStorageUnfinished), findsNWidgets(2));
      Finder inRow(int id, String text) => find.descendant(
        of: find.byKey(ValueKey('fr-ch-$id')),
        matching: find.text(text),
      );
      // Not the owner: nothing to delete (INVARIANTS #38).
      expect(inRow(-501, l.frDelete), findsNothing);
      expect(inRow(-501, l.frFinish), findsOneWidget);

      await tapIt(tester, inRow(-500, l.frDelete));
      expect(find.text(l.frDeleteText('Mnemos (mine)')), findsOneWidget);
      await tapIt(tester, find.text(l.frStay));
      expect(tg.deleted, isEmpty, reason: '«Остаться» deletes nothing');
      await tapIt(tester, inRow(-500, l.frDelete));
      // The search after the delete no longer finds it.
      tg.found = [tg.found[1]];
      await tapIt(
        tester,
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text(l.frDelete),
        ),
      );
      expect(tg.deleted, [-500]);
      expect(find.byKey(const ValueKey('fr-ch--500')), findsNothing);

      await tapIt(tester, inRow(-501, l.frFinish));
      await waitFor(tester, find.text(l.frModeTitle));
    });

    testWidgets('Telegram refuses a channel: the empty channels are listed; '
        'one of another owner warns that the owner can delete it; an unfit '
        'one cannot be used', (tester) async {
      final (:tg, :opener, :profiles) = await startWizard(tester);
      tg.restricted = true;
      await login(tester);
      final words = await toKey(tester);
      await tapIt(tester, find.byKey(const ValueKey('fr-next')));
      String wordFor(Key k) {
        final label = tester
            .widget<TextField>(find.byKey(k))
            .decoration!
            .labelText!;
        return words[int.parse(RegExp(r'\d+').firstMatch(label)![0]!) - 1];
      }

      tg.found = [
        const FoundChannel(
          chatId: -600,
          title: 'mine',
          kind: StorageChannelKind.other,
          isOwner: true,
          check: ChannelCheck(),
        ),
        const FoundChannel(
          chatId: -601,
          title: 'a friend\'s',
          kind: StorageChannelKind.other,
          isOwner: false,
          check: ChannelCheck(isOwner: false),
        ),
        const FoundChannel(
          chatId: -602,
          title: 'auto-delete',
          kind: StorageChannelKind.other,
          isOwner: true,
          check: ChannelCheck(autoDeleteSeconds: 86400),
        ),
      ];
      await tester.enterText(
        find.byKey(const ValueKey('fr-w1')),
        wordFor(const ValueKey('fr-w1')),
      );
      await tester.enterText(
        find.byKey(const ValueKey('fr-w2')),
        wordFor(const ValueKey('fr-w2')),
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('fr-next')));
      await waitFor(tester, find.text(l.frRestrictedText));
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
    });

    testWidgets('8.4 quick setup (the default, first): the password, then '
        'the final screen; no key shown, «Настройка» skipped; the key is '
        '«не сохранён» and the main screen says so', (tester) async {
      final (:tg, :opener, :profiles) = await startWizard(tester);
      await login(tester);
      await waitFor(tester, find.text(l.frModeTitle));
      expect(find.text(l.frModeQuickText), findsOneWidget);
      await tapIt(tester, find.byKey(const ValueKey('fr-mode-quick')));
      await waitFor(tester, find.text(l.frPasswordTitle));
      expect(find.text(l.frPhaseStorage(1, 2)), findsOneWidget);
      await tapIt(tester, find.byKey(const ValueKey('fr-suggest')));
      // The storage is made at once: a spinner, no settling.
      await tester.tap(find.byKey(const ValueKey('fr-next')));
      await waitFor(tester, find.byKey(const ValueKey('fr-ready')));
      expect(find.byType(RecoveryWordsGrid), findsNothing);
      expect(find.byKey(const ValueKey('fr-done-key-unsaved')), findsOneWidget);
      expect(find.text(l.frDoneKeys), findsNothing);
      expect(find.text(l.frDonePassword), findsOneWidget);
      expect(
        profiles.list.profiles.single.recoveryKey,
        RecoveryKeyState.unsaved,
      );
      expect(wizardStore.value('first_run_backup'), 'yes');
      expect(wizardStore.value('first_run_mirror'), 'later');
      expect(tg.closed, isTrue);
      await tapIt(tester, find.byKey(const ValueKey('fr-open')));
      await waitFor(tester, find.byKey(const ValueKey('rk-unsaved')));
    });

    testWidgets('8.4 detailed: «Проверить позже» creates the storage; '
        '«Пропустить всё, настроить потом» goes to the final screen, which '
        'says the key is not checked', (tester) async {
      final (:tg, :opener, :profiles) = await startWizard(tester);
      await login(tester);
      await toKey(tester);
      await tapIt(tester, find.byKey(const ValueKey('fr-next')));
      await tester.ensureVisible(find.byKey(const ValueKey('fr-verify-later')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('fr-verify-later')));
      await waitFor(tester, find.byKey(const ValueKey('fr-skip-setup')));
      expect(
        profiles.list.profiles.single.recoveryKey,
        RecoveryKeyState.unverified,
      );
      await tapIt(tester, find.byKey(const ValueKey('fr-skip-setup')));
      await waitFor(tester, find.byKey(const ValueKey('fr-ready')));
      expect(
        find.byKey(const ValueKey('fr-done-key-unverified')),
        findsOneWidget,
      );
      expect(find.text(l.frDoneLater(l.frDoneLock)), findsOneWidget);
      expect(tg.closed, isTrue);
    });

    testWidgets('account TTL: 365 days is not the longest, 730 is offered; '
        'when Telegram keeps 365 the offer is not shown again', (tester) async {
      final (:tg, :opener, :profiles) = await startWizard(tester);
      tg
        ..ttl = 365
        ..lengthenTo = 365;
      await login(tester);
      final words = await toKey(tester);
      await tapIt(tester, find.byKey(const ValueKey('fr-next')));
      for (final k in const ['fr-w1', 'fr-w2']) {
        final label = tester
            .widget<TextField>(find.byKey(ValueKey(k)))
            .decoration!
            .labelText!;
        await tester.enterText(
          find.byKey(ValueKey(k)),
          words[int.parse(RegExp(r'\d+').firstMatch(label)![0]!) - 1],
        );
      }
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('fr-next')));
      await waitFor(tester, find.text(l.frSecurityTitle));
      expect(find.text(l.frTtlText(365)), findsOneWidget);
      expect(find.byKey(const ValueKey('fr-ttl')), findsOneWidget);
      await tapIt(tester, find.byKey(const ValueKey('fr-ttl')));
      expect(tg.ttl, 365);
      expect(find.text(l.frTtlText(365)), findsOneWidget);
      expect(find.byKey(const ValueKey('fr-ttl')), findsNothing);
    });

    testWidgets('PC: «Сохранить в файл» writes the numbered words where the '
        'user chose; a failed write says so', (tester) async {
      final dir = Directory.systemTemp.createTempSync('mnemos_key_save');
      addTearDown(() => dir.deleteSync(recursive: true));
      var target = '${dir.path}${Platform.pathSeparator}key.txt';
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/file_selector'),
        (call) async => call.method == 'getSavePath' ? target : null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/file_selector'),
          null,
        ),
      );
      await startWizard(tester, size: desktop, platform: UiPlatform.windows);
      await login(tester);
      final words = await toKey(tester);
      await tapIt(tester, find.byKey(const ValueKey('fr-key-save')));
      // The whole file, not only its creation (review: slow CI).
      bool written() =>
          File(target).existsSync() &&
          File(target).readAsStringSync().contains('24. ${words[23]}');
      for (var i = 0; i < 100 && !written(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
      }
      final lines = File(target).readAsLinesSync();
      expect(lines.first, l.frKeyFileHeader);
      for (var i = 0; i < 24; i++) {
        expect(lines, contains('${i + 1}. ${words[i]}'));
      }
      expect(find.text(l.frKeyFileWarning), findsOneWidget);

      // A folder that does not exist: the write fails, the user is told.
      target =
          '${dir.path}${Platform.pathSeparator}no${Platform.pathSeparator}key.txt';
      await tapIt(tester, find.byKey(const ValueKey('fr-key-save')));
      for (
        var i = 0;
        i < 40 && find.text(l.frKeySaveFailed).evaluate().isEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }
      expect(find.text(l.frKeySaveFailed), findsOneWidget);
    });
  });
}

final class _LostOpener implements ProfileOpener {
  @override
  Future<bool> checkStrict(ProfileRecord r, Uint8List password) async => false;

  int calls = 0;
  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    AcceptedKeys? loginKeys,
    StrictSecret? secret,
  }) async {
    calls++;
    throw const SessionLost('LoginPhone');
  }
}
