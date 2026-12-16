// The wizard's screens: the router gate, login, the storage, the answers.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profile_opener.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/first_run/first_run_providers.dart';
import 'package:mnemos/src/first_run/key_printer.dart';
import 'package:mnemos/src/first_run/first_run_screen.dart';
import 'package:mnemos/src/first_run/telegram_session.dart';
import 'package:mnemos/src/lock/secret_screen.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart'
    show LoginProblem, LoginProblemKind;
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:sqlite3/sqlite3.dart';

import '../support.dart';
import 'fakes.dart';

late CryptoPrimitives crypto;

/// Opens the new profile on the fake channel, with a memory database.
final class FakeOpener implements ProfileOpener {
  FakeOpener(this.channels);
  final Map<int, InMemoryChannelBackend> channels;
  late ProfileKeyStore keys;
  final opened = <String>[];
  final dbs = <Database>[];

  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    AcceptedKeys? loginKeys,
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

class _FakePrinter implements KeyPrinter {
  @override
  Future<bool> print(Uint8List page) async {
    printed.add(utf8.decode(page));
    return true;
  }
}

/// The app with no profile and a build that can log in.
Future<Wizard> startWizard(WidgetTester tester) async {
  final support = Directory.systemTemp.createTempSync('mnemos_fr_ui');
  addTearDown(() => support.deleteSync(recursive: true));
  final channels = <int, InMemoryChannelBackend>{};
  final tg = FakeSession(channels);
  final opener = FakeOpener(channels);
  final profiles = MemoryProfilesFile();
  await pumpApp(
    tester,
    profiles: profiles,
    overrides: [
      telegramBuildProvider.overrideWithValue(
        const TelegramBuild(apiId: 1, apiHash: 'test', testDc: true),
      ),
      telegramSessionsProvider.overrideWithValue(FakeSessions(tg)),
      supportDirProvider.overrideWithValue(support.path),
      keyPrinterProvider.overrideWithValue(_FakePrinter()),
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

    // «Как это устроено и чем рискую»: a bottom sheet.
    await tester.tap(find.byKey(const ValueKey('fr-how')));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.text(l.frTrustChannel), findsOneWidget);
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
    await type(const ValueKey('fr-field'), '+99966');
    await tap(const ValueKey('fr-next'));
    expect(find.text(l.frCodeTitle), findsOneWidget);
    await type(const ValueKey('fr-field'), '22222');
    await tap(const ValueKey('fr-next'));
    expect(find.text(l.frSignedIn), findsOneWidget);
    // Nothing found in the account: a new storage at once.
    await waitFor(find.text(l.frPasswordTitle));
    expect(find.text(l.frPhaseStorage(1, 4)), findsOneWidget);
    expect(find.byKey(const ValueKey('fr-cancel')), findsOneWidget);
    // Passwords are not kept out of captures; the key is (8.5).
    expect(SecureWindow.instance.held, isFalse);

    await type(const ValueKey('fr-pw'), 'short');
    await type(const ValueKey('fr-pw2'), 'short');
    FilledButton next() =>
        tester.widget<FilledButton>(find.byKey(const ValueKey('fr-next')));
    expect(next().onPressed, isNull, reason: 'under 12 characters');
    await tap(const ValueKey('fr-suggest'));
    expect(next().onPressed, isNotNull);
    expect(find.text(l.frStrength(l.frStrength4)), findsOneWidget);
    await tap(const ValueKey('fr-next'));

    expect(find.text(l.frKeyTitle), findsOneWidget);
    expect(SecureWindow.instance.held, isTrue);
    expect(find.byType(QrView), findsOneWidget);
    expect(find.byType(Chip), findsNWidgets(24));
    final words = [
      for (final c in tester.widgetList<Chip>(find.byType(Chip)))
        ((c.label as Text).data!).split(' ').last,
    ];
    printed.clear();
    await tap(const ValueKey('fr-key-print'));
    expect(printed, hasLength(1), reason: 'the phone prints the key');
    for (final w in words) {
      expect(printed.single, contains('<li>$w</li>'));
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

    await type(const ValueKey('fr-w1'), wordFor(const ValueKey('fr-w1')));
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
      find.text(l.frCodeSentTo('+99966')),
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
    await tester.enterText(find.byKey(const ValueKey('fr-field')), '+99966');
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('fr-next')));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    tg.codeProblem = const LoginProblem(
      LoginProblemKind.tooManyAttempts,
      waitSeconds: 600,
    );
    await tester.enterText(find.byKey(const ValueKey('fr-field')), '12345');
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('fr-next')));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    final banner = tester.widget<SeverityBanner>(
      find.byKey(const ValueKey('fr-login-wait')),
    );
    expect(banner.severity, Severity.waiting);
    final field = tester.widget<TextField>(
      find.byKey(const ValueKey('fr-field')),
    );
    expect(field.decoration?.errorText, isNull);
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
}

final class _LostOpener implements ProfileOpener {
  int calls = 0;
  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    AcceptedKeys? loginKeys,
  }) async {
    calls++;
    throw const SessionLost('LoginPhone');
  }
}
