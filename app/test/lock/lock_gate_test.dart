// The lock over the app: the lock screen hides it, Ctrl+L locks, the
// settings screen sets a PIN, wiping is turned on only with the PIN.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/lock/app_lock.dart';
import 'package:mnemos/src/lock/biometric.dart';
import 'package:mnemos/src/lock/lock_providers.dart';
import 'package:mnemos/src/lock/lock_screen.dart';
import 'package:mnemos/src/lock/outside_app.dart';
import 'package:mnemos/src/shell/shell.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:sodium/sodium_sumo.dart';

import '../support.dart';
import 'fake_bio.dart';
import 'fake_hasher.dart';

void main() {
  late CryptoPrimitives crypto;
  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  // A storage with a password, as its record keeps it: the lock and the
  // wipe need one (requirements 8.5, 4.1).
  final record = ProfileRecord(
    id: 'p-0000000a',
    name: 'Mnemos',
    chatId: -1,
    storageId: Uint8List(16),
    deviceId: Uint8List(16),
    passwordUnset: false,
  );

  Uint8List b(String s) => Uint8List.fromList(utf8.encode(s));

  /// How the lock screen's first prompt ends (see [pump]).
  BioFailureKind? bioNextAfterEnroll;

  Future<({MemoryKeyVault vault, SettingsStore store})> pump(
    WidgetTester tester, {
    String? pin,
    FakeBio? bio,
    bool bioOn = false,
  }) async {
    final vault = MemoryKeyVault();
    if (pin != null) {
      final lock = AppLock(
        vault: vault,
        hasher: FakeHasher(),
        random: crypto.randomBytes,
        bio: bio,
      );
      await lock.load();
      await lock.setSecret(LockKind.pin, b(pin));
      if (bioOn) {
        await lock.enableBio(b(pin), (title: 't', cancel: 'c'));
        bio!
          ..prompts = 0
          ..next = bioNextAfterEnroll;
        bioNextAfterEnroll = null;
      }
    }
    final store = await pumpApp(
      tester,
      size: bio == null ? desktop : phone,
      platform: bio == null ? UiPlatform.windows : UiPlatform.android,
      vault: vault,
      profiles: MemoryProfilesFile(ProfileList([record], defaultId: record.id)),
      overrides: [
        cryptoProvider.overrideWith((ref) async => crypto),
        lockHasherProvider.overrideWith((ref) async => FakeHasher()),
        if (bio != null) biometricProvider.overrideWithValue(bio),
      ],
    );
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pumpAndSettle();
    }
    return (vault: vault, store: store);
  }

  GoRouter router(WidgetTester tester) =>
      ProviderScope.containerOf(tester.element(find.byType(MnemosApp)))
          .read(routerProvider);

  AppLock lockOf(WidgetTester tester) =>
      ProviderScope.containerOf(tester.element(find.byType(MnemosApp)))
          .read(appLockProvider)
          .requireValue;

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pumpAndSettle();
    }
  }

  testWidgets('the pause after wrong PINs is «waiting», not red '
      '(requirements 8.1)', (tester) async {
    await pump(tester, pin: '246810');
    for (var i = 0; i < 5; i++) {
      await tester.enterText(
        find.byKey(const ValueKey('lock-field')),
        '111111',
      );
      await tester.tap(find.byKey(const ValueKey('lock-unlock')));
      await settle(tester);
    }
    final banner = tester.widget<SeverityBanner>(
      find.byKey(const ValueKey('lock-notice')),
    );
    expect(banner.severity, Severity.waiting);
    final field = tester.widget<TextField>(
      find.byKey(const ValueKey('lock-field')),
    );
    expect(field.decoration?.errorText, isNull);
    expect(field.enabled, isFalse);
  });

  Future<void> unlock(WidgetTester tester) async {
    await tester.enterText(find.byKey(const ValueKey('lock-field')), '246810');
    await tester.tap(find.byKey(const ValueKey('lock-unlock')));
    await settle(tester);
    expect(find.byType(AppShell), findsOneWidget);
  }

  void away(WidgetTester tester) => tester.binding
    ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
    ..handleAppLifecycleStateChanged(AppLifecycleState.hidden);

  void back(WidgetTester tester) => tester.binding
    ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
    ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);

  testWidgets('auto-lock: 1 minute by default; a file picker of Mnemos is '
      'not leaving the app (requirements 8.5)', (tester) async {
    final (:vault, :store) = await pump(tester, pin: '246810');
    expect(store.value('auto_lock_minutes'), 1);
    await unlock(tester);
    await store.set('auto_lock_minutes', 0);
    final picker = Completer<void>();
    final task = OutsideApp.run(() => picker.future);
    away(tester);
    back(tester);
    picker.complete();
    await task;
    await settle(tester);
    expect(lockOf(tester).locked, isFalse, reason: 'the picker is ours');
    // A picker left open for long is leaving after all (review).
    expect(autoLockAfter(Duration.zero, outside: true), LockGate.outsideGrace);
    expect(autoLockAfter(Duration.zero, outside: false), Duration.zero);
    expect(
      autoLockAfter(const Duration(hours: 1), outside: true),
      const Duration(hours: 1),
    );
    away(tester);
    back(tester);
    await settle(tester);
    expect(lockOf(tester).locked, isTrue, reason: 'really leaving');
  });

  testWidgets('PC: locks after 5 idle minutes by default; the mouse '
      'resets the count; «Не блокировать» never locks (requirements 8.5)', (
    tester,
  ) async {
    final (:vault, :store) = await pump(tester, pin: '246810');
    expect(store.value('idle_lock_minutes'), 5);
    await unlock(tester);
    await tester.pump(const Duration(minutes: 4));
    final g = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await g.addPointer(location: const Offset(10, 10));
    await g.moveTo(const Offset(40, 40));
    await tester.pump(const Duration(minutes: 4));
    expect(lockOf(tester).locked, isFalse);
    await tester.pump(const Duration(minutes: 2));
    expect(lockOf(tester).locked, isTrue);
    await g.removePointer();
    await unlock(tester);
    await store.set('idle_lock_minutes', 0);
    await tester.pump(const Duration(hours: 2));
    expect(lockOf(tester).locked, isFalse);
  });

  testWidgets('the last try before the wipe: the pause and the risk in one '
      'notice, the field disabled (designer package)', (tester) async {
    final (:vault, :store) = await pump(tester, pin: '246810');
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    await unlock(tester);
    await store.set('wipe_attempts', 6);
    await store.set('wipe_after_failures', true);
    expect(await lockOf(tester).armWipe(b('246810'), 6), isTrue);
    lockOf(tester).lock();
    await settle(tester);
    for (var i = 0; i < 5; i++) {
      await tester.enterText(
        find.byKey(const ValueKey('lock-field')),
        '111111',
      );
      await tester.tap(find.byKey(const ValueKey('lock-unlock')));
      await settle(tester);
    }
    expect(lockOf(tester).triesBeforeWipe, 1);
    final banner = tester.widget<SeverityBanner>(
      find.byKey(const ValueKey('lock-notice')),
    );
    expect(banner.severity, Severity.risk);
    expect(banner.text, startsWith(l.lkRetryLast('').split('·').first.trim()));
    expect(banner.text, contains('последняя попытка'));
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('lock-field')))
          .enabled,
      isFalse,
    );
  });

  testWidgets('Windows: the pause after wrong PINs is said once, not every '
      'second (requirements 8.7)', (tester) async {
    await pump(tester, pin: '246810');
    Future<void> wrong() async {
      await tester.enterText(
        find.byKey(const ValueKey('lock-field')),
        '111111',
      );
      await tester.tap(find.byKey(const ValueKey('lock-unlock')));
      await settle(tester);
    }

    for (var i = 0; i < 4; i++) {
      await wrong();
    }
    tester.takeAnnouncements();
    String notice() => tester
        .widget<SeverityBanner>(find.byKey(const ValueKey('lock-notice')))
        .text;
    await wrong();
    final first = notice();
    // The lock counts by the real clock, its screen by the test's.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1100)),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(notice(), isNot(first), reason: 'the time runs');
    expect([for (final a in tester.takeAnnouncements()) a.message], [first]);
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));

  testWidgets('wrong PIN: one notice, no error under the field', (
    tester,
  ) async {
    await pump(tester, pin: '246810');
    await tester.enterText(find.byKey(const ValueKey('lock-field')), '111111');
    await tester.tap(find.byKey(const ValueKey('lock-unlock')));
    await settle(tester);
    expect(find.byType(SeverityBanner), findsOneWidget);
    final banner = tester.widget<SeverityBanner>(find.byType(SeverityBanner));
    expect(banner.severity, Severity.error);
    final field = tester.widget<TextField>(
      find.byKey(const ValueKey('lock-field')),
    );
    expect(field.decoration?.errorText, isNull);
  });

  testWidgets('the screen going off (the Android «off» event of the screen '
      'channel) locks only with the setting on; another event does not', (
    tester,
  ) async {
    final env = await pump(tester, pin: '246810');
    await tester.enterText(find.byKey(const ValueKey('lock-field')), '246810');
    await tester.tap(find.byKey(const ValueKey('lock-unlock')));
    await settle(tester);
    expect(find.byKey(const ValueKey('lock-screen')), findsNothing);

    Future<void> screenOff() async {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'io.github.notoboto.mnemos/screen',
        const StandardMethodCodec().encodeMethodCall(const MethodCall('off')),
        (_) {},
      );
      await settle(tester);
    }

    await env.store.set('lock_on_screen_off', false);
    await screenOff();
    expect(find.byKey(const ValueKey('lock-screen')), findsNothing);
    await env.store.set('lock_on_screen_off', true);
    // Another call on the channel is not «off» (review: with the setting
    // on, so the method name is what keeps it open).
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'io.github.notoboto.mnemos/screen',
      const StandardMethodCodec().encodeMethodCall(const MethodCall('on')),
      (_) {},
    );
    await settle(tester);
    expect(find.byKey(const ValueKey('lock-screen')), findsNothing);
    await screenOff();
    expect(find.byKey(const ValueKey('lock-screen')), findsOneWidget);
  });

  testWidgets('a set lock: the app starts hidden behind the lock screen; a '
      'wrong PIN is counted; the right one opens; Ctrl+L locks again', (
    tester,
  ) async {
    await pump(tester, pin: '246810');
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    expect(find.byKey(const ValueKey('lock-screen')), findsOneWidget);
    // The app is there but offstage: not hit-testable, not in semantics.
    expect(find.byType(AppShell), findsNothing);
    expect(find.byType(AppShell, skipOffstage: false), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('lock-field')), '111111');
    await tester.tap(find.byKey(const ValueKey('lock-unlock')));
    await settle(tester);
    expect(find.text(l.lkWrong(1)), findsOneWidget);
    expect(find.byKey(const ValueKey('lock-screen')), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('lock-field')), '246810');
    await tester.tap(find.byKey(const ValueKey('lock-unlock')));
    await settle(tester);
    expect(find.byKey(const ValueKey('lock-screen')), findsNothing);
    expect(find.byType(AppShell), findsOneWidget);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(
      const LogicalKeyboardKey(0x0434), // «д» on the L key
      physicalKey: PhysicalKeyboardKey.keyL,
      platform: 'ios',
    );
    await tester.sendKeyUpEvent(
      const LogicalKeyboardKey(0x0434),
      physicalKey: PhysicalKeyboardKey.keyL,
      platform: 'ios',
    );
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('lock-screen')), findsOneWidget);
  });

  testWidgets('the settings screen sets a PIN; wiping after wrong tries is '
      'turned on only after a warning and the PIN', (tester) async {
    final env = await pump(tester);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    expect(find.byKey(const ValueKey('lock-screen')), findsNothing);

    // Wiping without a lock: refused with a line.
    router(tester).go('/more/settings/security');
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('setting-wipe_after_failures')));
    await settle(tester);
    expect(find.text(l.wpNeedsLock), findsOneWidget);
    expect(env.store.value('wipe_after_failures'), isFalse);

    router(tester).go('/more/settings/app-lock');
    await settle(tester);
    expect(find.text(l.alOff), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('al-set-pin')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('ns-a')), '123456');
    await tester.enterText(find.byKey(const ValueKey('ns-b')), '123457');
    await tester.pump();
    expect(find.text(l.alMismatch), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('ns-b')), '123456');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('ns-ok')));
    await settle(tester);
    expect(find.text(l.alOnPin), findsOneWidget);
    expect(env.vault.values.keys, contains(AppLock.hashName));

    router(tester).go('/more/settings/security');
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('setting-wipe_after_failures')));
    await settle(tester);
    expect(find.text(l.wpTitle), findsOneWidget);
    expect(
      tester.widget<SeverityBanner>(find.byKey(const ValueKey('wipe-risk'))),
      isA<SeverityBanner>().having(
        (b) => b.severity,
        'severity',
        Severity.risk,
      ),
    );
    await tester.enterText(find.byKey(const ValueKey('wipe-secret')), '000000');
    await tester.tap(find.byKey(const ValueKey('wipe-confirm')));
    await settle(tester);
    expect(find.text(l.wpWrong), findsOneWidget);
    // While asking, the setting is on but nothing is armed: no wipe.
    expect(lockOf(tester).triesBeforeWipe, isNull);
    await tester.enterText(find.byKey(const ValueKey('wipe-secret')), '123456');
    await tester.tap(find.byKey(const ValueKey('wipe-confirm')));
    await settle(tester);
    expect(env.store.value('wipe_after_failures'), isTrue);
    expect(lockOf(tester).wipeArmedLimit, 10);

    // A changed N drops the confirmation (an import cannot lower it).
    await env.store.set('wipe_attempts', 5);
    await settle(tester);
    expect(lockOf(tester).wipeArmed, isFalse);
    expect(env.store.value('wipe_after_failures'), isFalse);
    // Turning the setting back on (an import) does not arm it.
    await env.store.set('wipe_after_failures', true);
    await settle(tester);
    expect(lockOf(tester).wipeArmed, isFalse);
    expect(lockOf(tester).triesBeforeWipe, isNull);
    await env.store.set('wipe_after_failures', false);
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('setting-wipe_after_failures')));
    await settle(tester);
    await tester.enterText(find.byKey(const ValueKey('wipe-secret')), '123456');
    await tester.tap(find.byKey(const ValueKey('wipe-confirm')));
    await settle(tester);
    expect(lockOf(tester).wipeArmedLimit, 5);

    // Off at once, without asking.
    await tester.tap(find.byKey(const ValueKey('setting-wipe_after_failures')));
    await settle(tester);
    expect(env.store.value('wipe_after_failures'), isFalse);
    expect(lockOf(tester).wipeArmed, isFalse);
  });

  testWidgets('screens with secrets keep the window out of captures, '
      'whatever «Защита экрана» says; it is let go when they close', (
    tester,
  ) async {
    final told = <bool>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      windowChannel,
      (call) async {
        if (call.method == 'setSecure') told.add(call.arguments as bool);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        windowChannel,
        null,
      ),
    );
    await pump(tester, pin: '246810');
    expect(find.byKey(const ValueKey('lock-screen')), findsOneWidget);
    expect(told.last, isTrue, reason: 'the lock screen takes the PIN');
    await tester.enterText(find.byKey(const ValueKey('lock-field')), '246810');
    await tester.tap(find.byKey(const ValueKey('lock-unlock')));
    await settle(tester);
    expect(find.byType(AppShell), findsOneWidget);
    expect(told.last, isFalse);
  });

  testWidgets('«Забыли PIN?» took the lock off: a new PIN is offered at once; '
      '«Позже» opens the app without a lock', (tester) async {
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    await pump(tester, pin: '246810');
    final lock = lockOf(tester);
    await tester.runAsync(() => lock.unlockByStoragePassword(() async => true));
    await settle(tester);
    expect(find.byKey(const ValueKey('lock-reset')), findsOneWidget);
    expect(find.text(l.lkResetDone), findsOneWidget);
    expect(find.byType(AppShell), findsNothing, reason: 'not yet');

    await tester.tap(find.byKey(const ValueKey('lock-reset-pin')));
    await settle(tester);
    await tester.enterText(find.byKey(const ValueKey('ns-a')), '135792');
    await tester.enterText(find.byKey(const ValueKey('ns-b')), '135792');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('ns-ok')));
    await settle(tester);
    expect(lock.enabled, isTrue, reason: 'the new PIN');
    expect(lock.reset, isFalse);
    expect(find.byType(AppShell), findsOneWidget);

    lock.lock();
    await settle(tester);
    await tester.runAsync(() => lock.unlockByStoragePassword(() async => true));
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('lock-reset-later')));
    await settle(tester);
    expect(lock.enabled, isFalse);
    expect(find.byType(AppShell), findsOneWidget);
  });

  testWidgets('biometrics on the lock screen: one prompt by itself; after '
      '«Отмена» the PIN, and the prompt only by the button', (tester) async {
    final bio = FakeBio();
    // The prompt is set to be cancelled before the lock screen shows it.
    bioNextAfterEnroll = BioFailureKind.cancel;
    await pump(tester, pin: '246810', bio: bio, bioOn: true);
    await settle(tester);
    expect(bio.prompts, 1, reason: 'one prompt when the lock screen comes');
    expect(find.byKey(const ValueKey('lock-screen')), findsOneWidget);
    await settle(tester);
    expect(bio.prompts, 1, reason: 'no prompt in a loop');
    await tester.tap(find.byKey(const ValueKey('lock-bio')));
    await settle(tester);
    expect(bio.prompts, 2);
    expect(find.byKey(const ValueKey('lock-screen')), findsNothing);
    expect(find.byType(AppShell), findsOneWidget);
  });

  testWidgets('a lock while the app is away: the prompt waits for the '
      'return; «not now» from the system asks again on the next return', (
    tester,
  ) async {
    final bio = FakeBio();
    await pump(tester, pin: '246810', bio: bio, bioOn: true);
    await settle(tester);
    expect(find.byType(AppShell), findsOneWidget);
    final lock = lockOf(tester);
    final binding = tester.binding;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    lock.lock();
    await settle(tester);
    expect(bio.prompts, 1, reason: 'no prompt while away');
    bio.next = BioFailureKind.notNow;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle(tester);
    expect(bio.prompts, 2);
    expect(lock.locked, isTrue);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle(tester);
    expect(bio.prompts, 3);
    expect(lock.locked, isFalse);
  });

  testWidgets('biometrics on but the device lost it: the switch still turns '
      'it off', (tester) async {
    final bio = FakeBio();
    await pump(tester, pin: '246810', bio: bio, bioOn: true);
    await settle(tester);
    bio.state = BioStatus.none;
    router(tester).go('/more/settings/app-lock');
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('al-bio')));
    await settle(tester);
    expect(lockOf(tester).bioEnabled, isFalse);
  });

  testWidgets('a new fingerprint in the system: the lock screen says '
      'biometrics is off and asks the PIN', (tester) async {
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    final bio = FakeBio();
    await pump(tester, pin: '246810', bio: bio, bioOn: true);
    // The pump's first prompt already opened it; lock again with a new
    // fingerprint in the system.
    final lock = lockOf(tester);
    bio.key = null;
    lock.lock();
    await settle(tester);
    expect(find.text(l.lkBioInvalidated), findsOneWidget);
    expect(lock.bioEnabled, isFalse);
    expect(find.byKey(const ValueKey('lock-bio')), findsNothing);
  });

  testWidgets('no strong biometrics on the device: the setting cannot be '
      'turned on and says why', (tester) async {
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    final bio = FakeBio()..state = BioStatus.unsupported;
    await pump(tester, pin: '246810', bio: bio);
    await tester.enterText(find.byKey(const ValueKey('lock-field')), '246810');
    await tester.tap(find.byKey(const ValueKey('lock-unlock')));
    await settle(tester);
    router(tester).go('/more/settings/app-lock');
    await settle(tester);
    final tile = tester.widget<SwitchListTile>(
      find.byKey(const ValueKey('al-bio')),
    );
    expect(tile.onChanged, isNull);
    expect(find.text(l.alBioUnsupported), findsOneWidget);
  });

  testWidgets('turning biometrics on asks the PIN first, then the prompt', (
    tester,
  ) async {
    final bio = FakeBio();
    await pump(tester, pin: '246810', bio: bio);
    await tester.enterText(find.byKey(const ValueKey('lock-field')), '246810');
    await tester.tap(find.byKey(const ValueKey('lock-unlock')));
    await settle(tester);
    router(tester).go('/more/settings/app-lock');
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('al-bio')));
    await settle(tester);
    expect(bio.prompts, 0);
    await tester.enterText(find.byKey(const ValueKey('bio-secret')), '246810');
    await tester.tap(find.byKey(const ValueKey('bio-confirm')));
    await settle(tester);
    expect(bio.prompts, 1);
    expect(lockOf(tester).bioEnabled, isTrue);
  });

  testWidgets('while locked: the system Back does not reach the hidden '
      'app, its snack bars do not show over the lock', (tester) async {
    await pump(tester, pin: '246810');
    await tester.enterText(find.byKey(const ValueKey('lock-field')), '246810');
    await tester.tap(find.byKey(const ValueKey('lock-unlock')));
    await settle(tester);
    router(tester).go('/more/settings');
    await settle(tester);
    String at() =>
        router(tester).routerDelegate.currentConfiguration.uri.toString();
    expect(at(), '/more/settings');
    lockOf(tester).lock();
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(at(), '/more/settings', reason: 'Back stayed with the lock');
    expect(find.byKey(const ValueKey('lock-screen')), findsOneWidget);

    // A snack bar of the hidden app.
    ScaffoldMessenger.of(
      tester.element(find.byType(AppShell, skipOffstage: false)),
    ).showSnackBar(const SnackBar(content: Text('secret-name.jpg')));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('secret-name.jpg'), findsNothing);
  });

  testWidgets('leaving the screen with the lock on draws a cover (the app '
      'switcher picture); coming back removes it', (tester) async {
    await pump(tester, pin: '246810');
    await tester.enterText(find.byKey(const ValueKey('lock-field')), '246810');
    await tester.tap(find.byKey(const ValueKey('lock-unlock')));
    await settle(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(find.byKey(const ValueKey('lock-cover')), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(find.byKey(const ValueKey('lock-cover')), findsNothing);
  });
}
