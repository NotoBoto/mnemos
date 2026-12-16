// The security screens (requirements 8.5 «Экраны безопасности профиля»)
// over a fake profile: the restriction says «ожидание» before anything is
// tried, each result has its banner, the new key is shown once out of
// captures, the rotation goes to its progress and re-encrypts only with
// the account free.
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/first_run/key_clipboard.dart';
import 'package:mnemos/src/lock/secret_screen.dart';
import 'package:mnemos/src/security/key_changes.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:sodium/sodium_sumo.dart';

import 'support.dart';

late CryptoPrimitives crypto;

final class _Clip implements SecretClipboard {
  final secret = <String>[];
  @override
  Future<void> copySecret(String text) async => secret.add(text);
  @override
  Future<String?> read() async => secret.isEmpty ? null : secret.last;
  @override
  Future<void> clear() async => secret.clear();
}

final class FakeKeys implements KeyChanges {
  @override
  AccountStatus accountStatus = AccountStatus.ok;
  KeysUpdateResult result = KeysUpdateResult.done;
  Object? throwing;
  final passwords = <String>[];
  int newKeys = 0;
  RotationResult Function()? rotation;
  int total = 5;
  int remaining = 5;
  int reencryptCalls = 0;

  @override
  Future<KeysUpdateResult> changePassword(Uint8List password) async {
    if (throwing case final e?) throw e;
    passwords.add(String.fromCharCodes(password));
    return result;
  }

  @override
  Future<(KeysUpdateResult, RecoveryKey)> newRecoveryKey() async {
    newKeys++;
    return (result, RecoveryKey.generate(crypto));
  }

  @override
  Future<RotationResult> rotate(Uint8List password) async {
    passwords.add(String.fromCharCodes(password));
    return rotation?.call() ??
        RotationResult.won(RecoveryKey.generate(crypto), verified: true);
  }

  @override
  bool get rotationPending => false;

  @override
  Future<int> reencrypt({int limit = 1 << 30}) async {
    reencryptCalls++;
    final n = remaining < limit ? remaining : limit;
    remaining -= n;
    return n;
  }

  @override
  RotationStatus rotationStatus() => RotationStatus(
    total: total,
    remaining: remaining,
    skipped: const [],
    oldAwaitingGc: total - remaining,
    compacted: false,
  );
}

void main() {
  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  final record = ProfileRecord(
    id: 'p-0000000a',
    name: 'Mnemos',
    chatId: -1,
    storageId: Uint8List(16),
    deviceId: Uint8List(16),
  );

  late MnemosL10n l;
  late _Clip clip;

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pumpAndSettle();
    }
  }

  Future<void> open(
    WidgetTester tester,
    FakeKeys keys,
    String path, {
    Size size = const Size(420, 2400),
  }) async {
    clip = _Clip();
    l = await MnemosL10n.delegate.load(const Locale('ru'));
    await pumpApp(
      tester,
      size: size,
      profiles: MemoryProfilesFile(ProfileList([record], defaultId: record.id)),
      overrides: [
        cryptoProvider.overrideWith((ref) async => crypto),
        keyChangesProvider.overrideWithValue(keys),
        keyClipboardProvider.overrideWithValue(KeyClipboard(clip)),
      ],
    );
    ProviderScope.containerOf(tester.element(find.byType(MnemosApp)))
        .read(routerProvider)
        .go(path);
    await settle(tester);
  }

  Future<void> tap(WidgetTester tester, String key) async {
    final f = find.byKey(ValueKey(key));
    await tester.ensureVisible(f);
    await tester.pumpAndSettle();
    await tester.tap(f);
    await settle(tester);
  }

  Future<void> password(WidgetTester tester, String p) async {
    await tester.enterText(find.byKey(const ValueKey('sec-pw')), p);
    await tester.enterText(find.byKey(const ValueKey('sec-pw2')), p);
    await tester.pump();
  }

  FilledButton button(WidgetTester tester, String key) =>
      tester.widget<FilledButton>(find.byKey(ValueKey(key)));

  testWidgets('the settings open the three screens', (tester) async {
    final keys = FakeKeys();
    await open(tester, keys, '/more/settings/security');
    for (final (title, text) in [
      ('change_password', l.secPasswordText),
      ('new_recovery_key', l.secNewKeyText),
      ('rotate_main_key', l.secRotateWhat),
    ]) {
      final tile = find.byKey(ValueKey('setting-$title'));
      await tester.ensureVisible(tile);
      await tester.pumpAndSettle();
      await tester.tap(tile);
      await settle(tester);
      expect(find.text(text), findsOneWidget, reason: title);
      ProviderScope.containerOf(tester.element(find.byType(MnemosApp)))
          .read(routerProvider)
          .go('/more/settings/security');
      await settle(tester);
    }
  });

  testWidgets('password: 12 characters and the same twice; done empties the '
      'fields; the leak line leads to the main key', (tester) async {
    final keys = FakeKeys();
    await open(tester, keys, '/more/settings/change-password');
    expect(find.text(l.secLeakNote), findsOneWidget);
    expect(button(tester, 'sec-change').onPressed, isNull);
    await password(tester, 'short');
    expect(button(tester, 'sec-change').onPressed, isNull);
    await tester.enterText(
      find.byKey(const ValueKey('sec-pw')),
      'a brand new long password',
    );
    await tester.enterText(find.byKey(const ValueKey('sec-pw2')), 'other');
    await tester.pump();
    expect(find.text(l.frPasswordsDiffer), findsOneWidget);
    expect(button(tester, 'sec-change').onPressed, isNull);
    await password(tester, 'a brand new long password');
    await tap(tester, 'sec-change');
    expect(keys.passwords, ['a brand new long password']);
    expect(find.byKey(const ValueKey('sec-password-done')), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('sec-pw')))
          .controller!
          .text,
      isEmpty,
    );
    await tap(tester, 'sec-to-rotate');
    expect(find.text(l.secRotateWhat), findsOneWidget);
  });

  testWidgets('password: each result has its banner', (tester) async {
    final keys = FakeKeys();
    await open(tester, keys, '/more/settings/change-password');
    for (final (r, key) in [
      (KeysUpdateResult.pending, 'sec-offline'),
      (KeysUpdateResult.superseded, 'sec-superseded'),
      (KeysUpdateResult.verifyFailed, 'sec-verify-failed'),
    ]) {
      keys.result = r;
      await password(tester, 'a brand new long password');
      await tap(tester, 'sec-change');
      expect(find.byKey(ValueKey(key)), findsOneWidget, reason: '$r');
    }
    // Restricted during the change: «ожидание», nothing changed.
    keys.throwing = const AccountRestricted(RestrictionKind.spam);
    await password(tester, 'a brand new long password');
    await tap(tester, 'sec-change');
    expect(find.byKey(const ValueKey('sec-restricted')), findsOneWidget);
    keys.throwing = StateError('no connection');
    await tap(tester, 'sec-change');
    expect(find.byKey(const ValueKey('sec-failed')), findsOneWidget);
  });

  testWidgets('a restricted account: «ожидание» at once and nothing can '
      'start, on all three screens', (tester) async {
    final keys = FakeKeys()..accountStatus = AccountStatus.frozen;
    await open(tester, keys, '/more/settings/change-password');
    expect(find.byKey(const ValueKey('sec-restricted')), findsOneWidget);
    await password(tester, 'a brand new long password');
    expect(button(tester, 'sec-change').onPressed, isNull);
    ProviderScope.containerOf(tester.element(find.byType(MnemosApp)))
        .read(routerProvider)
        .go('/more/settings/new-recovery-key');
    await settle(tester);
    expect(find.byKey(const ValueKey('sec-restricted')), findsOneWidget);
    expect(button(tester, 'sec-new-key').onPressed, isNull);
    ProviderScope.containerOf(tester.element(find.byType(MnemosApp)))
        .read(routerProvider)
        .go('/more/settings/rotation');
    await settle(tester);
    expect(find.byKey(const ValueKey('sec-restricted')), findsOneWidget);
    expect(keys.reencryptCalls, 0, reason: 'only with the account free');
    expect(find.byKey(const ValueKey('sec-resume')), findsNothing);
  });

  testWidgets('a new recovery key: shown once out of captures, copied as a '
      'secret; «Я записал» leaves', (tester) async {
    final keys = FakeKeys();
    await open(tester, keys, '/more/settings/new-recovery-key');
    expect(find.text(l.secNewKeyText), findsOneWidget);
    await tap(tester, 'sec-new-key');
    expect(keys.newKeys, 1);
    expect(find.byType(SecretScreen), findsOneWidget);
    expect(SecureWindow.instance.held, isTrue);
    final words = tester
        .widget<RecoveryWordsGrid>(find.byType(RecoveryWordsGrid))
        .words;
    expect(words, hasLength(24));
    await tap(tester, 'sec-key-copy');
    expect(clip.secret, [words.join(' ')]);
    await tap(tester, 'sec-key-done');
    expect(find.byType(RecoveryWordsGrid), findsNothing);
    expect(SecureWindow.instance.held, isFalse);
    // The copy is cleared after 5 minutes, still ours.
    await tester.pump(const Duration(minutes: 5));
    await settle(tester);
    expect(clip.secret, isEmpty);
  });

  testWidgets('a new key that did not go out is not shown', (tester) async {
    final keys = FakeKeys()..result = KeysUpdateResult.verifyFailed;
    await open(tester, keys, '/more/settings/new-recovery-key');
    await tap(tester, 'sec-new-key');
    expect(find.byType(RecoveryWordsGrid), findsNothing);
    expect(find.byKey(const ValueKey('sec-verify-failed')), findsOneWidget);
  });

  testWidgets('the main key: password, the new key, then the progress that '
      're-encrypts to the end', (tester) async {
    final keys = FakeKeys()
      ..total = 45
      ..remaining = 45;
    await open(tester, keys, '/more/settings/rotate-key');
    expect(find.text(l.secRotateShare), findsOneWidget);
    expect(button(tester, 'sec-rotate').onPressed, isNull);
    await password(tester, 'another good password');
    await tap(tester, 'sec-rotate');
    expect(keys.passwords, ['another good password']);
    expect(find.byType(RecoveryWordsGrid), findsOneWidget);
    await tap(tester, 'sec-key-done');
    await settle(tester);
    expect(keys.remaining, 0);
    expect(keys.reencryptCalls, greaterThanOrEqualTo(3), reason: 'by steps');
    expect(find.text(l.secProgress(45, 45)), findsOneWidget);
    expect(find.byKey(const ValueKey('sec-until')), findsNothing);
    expect(find.text(l.secOldAwaiting(45)), findsOneWidget);
    expect(find.byKey(const ValueKey('sec-complete')), findsNothing);
  });

  testWidgets('the main key: lost to another device, or not decided yet', (
    tester,
  ) async {
    final keys = FakeKeys()..rotation = () => const RotationResult.lost();
    await open(tester, keys, '/more/settings/rotate-key');
    await password(tester, 'another good password');
    await tap(tester, 'sec-rotate');
    expect(find.byKey(const ValueKey('sec-rotate-lost')), findsOneWidget);
    expect(find.byType(RecoveryWordsGrid), findsNothing);
    keys.rotation = () => RotationResult.pending(RecoveryKey.generate(crypto));
    await password(tester, 'another good password');
    await tap(tester, 'sec-rotate');
    expect(find.byKey(const ValueKey('sec-rotate-pending')), findsOneWidget);
    expect(find.byType(RecoveryWordsGrid), findsOneWidget);
  });

  testWidgets('the progress while re-encrypting: the date, the button when '
      'stopped', (tester) async {
    final keys = FakeKeys()
      ..total = 10
      ..remaining = 10
      ..accountStatus = AccountStatus.spam;
    await open(tester, keys, '/more/settings/rotation');
    expect(find.text(l.secProgress(0, 10)), findsOneWidget);
    expect(find.byKey(const ValueKey('sec-until')), findsOneWidget);
    expect(keys.reencryptCalls, 0);
  });
}
