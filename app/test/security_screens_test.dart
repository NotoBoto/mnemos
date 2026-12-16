// The security screens (requirements 8.5 «Экраны безопасности профиля»)
// over a fake profile: the restriction says «ожидание» before anything is
// tried, each result has its banner, the new key is shown once out of
// captures, the rotation goes to its progress and re-encrypts only with
// the account free.
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/account/account_state.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/first_run/key_clipboard.dart';
import 'package:mnemos/src/lock/secret_screen.dart';
import 'package:mnemos/src/security/key_changes.dart';
import 'package:mnemos/src/security/security_screens.dart';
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

const currentPassword = 'the current storage password';

final class FakeKeys implements KeyChanges {
  @override
  AccountStatus accountStatus = AccountStatus.ok;
  KeysUpdateResult result = KeysUpdateResult.done;
  Object? throwing;
  Object? reencryptThrows;
  final passwords = <String>[];
  final checked = <String>[];
  List<String> recoveryWords = const [];
  int newKeys = 0;
  RotationResult Function()? rotation;
  @override
  bool rotationPending = false;
  bool rotated = false;
  bool complete = false;
  int? lastReencryptDate;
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
    final r =
        rotation?.call() ??
        RotationResult.won(RecoveryKey.generate(crypto), verified: true);
    if (r.won) rotated = true;
    if (r.pending) rotationPending = true;
    return r;
  }

  @override
  Future<int> reencrypt({int limit = 1 << 30}) async {
    reencryptCalls++;
    if (reencryptThrows case final e?) throw e;
    final n = remaining < limit ? remaining : limit;
    remaining -= n;
    if (n > 0) {
      lastReencryptDate = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    }
    return n;
  }

  @override
  RotationStatus rotationStatus() => !rotated
      ? const RotationStatus.none()
      : RotationStatus(
          total: total,
          remaining: remaining,
          skipped: const [],
          oldAwaitingGc: complete ? 0 : total - remaining,
          compacted: complete,
          lastReencryptDate: lastReencryptDate,
        );

  @override
  Future<bool> checkPassword(Uint8List password) async {
    final p = String.fromCharCodes(password);
    checked.add(p);
    return p == currentPassword;
  }

  @override
  Future<bool> checkRecoveryKey(List<String> words) async {
    checked.add(words.join(' '));
    return words.join(' ') == recoveryWords.join(' ');
  }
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
  late MemoryProfilesFile profilesFile;
  RecoveryKeyState stored() => profilesFile.list.profiles.single.recoveryKey;

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pumpAndSettle();
    }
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

  Future<void> passGate(
    WidgetTester tester, [
    String p = currentPassword,
  ]) async {
    await tester.enterText(find.byKey(const ValueKey('sec-current')), p);
    await tap(tester, 'sec-current-check');
  }

  void go(WidgetTester tester, String path) =>
      ProviderScope.containerOf(tester.element(find.byType(MnemosApp)))
          .read(routerProvider)
          .go(path);

  FilledButton button(WidgetTester tester, String key) =>
      tester.widget<FilledButton>(find.byKey(ValueKey(key)));

  Future<void> open(
    WidgetTester tester,
    FakeKeys keys,
    String path, {
    Size size = const Size(420, 2400),
    bool pass = true,
    RecoveryKeyState keyState = RecoveryKeyState.saved,
  }) async {
    clip = _Clip();
    l = await MnemosL10n.delegate.load(const Locale('ru'));
    await pumpApp(
      tester,
      size: size,
      profiles: profilesFile = MemoryProfilesFile(
        ProfileList([
          record.copyWith(recoveryKey: keyState),
        ], defaultId: record.id),
      ),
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
    if (pass &&
        find.byKey(const ValueKey('sec-current')).evaluate().isNotEmpty) {
      await passGate(tester);
    }
  }

  testWidgets('CRYPTO-4.2-e: a key never saved: the banner stays, with no '
      '«Позже»; «Сохранить ключ» makes and shows a new one without the «old '
      'key» warning; «Я записал» leaves it «не проверен», a banner with '
      '«Позже»', (tester) async {
    final keys = FakeKeys();
    await open(
      tester,
      keys,
      '/more/settings/security',
      keyState: RecoveryKeyState.unsaved,
    );
    expect(find.byKey(const ValueKey('rk-unsaved')), findsOneWidget);
    expect(find.text(l.rkUnsavedBanner), findsOneWidget);
    expect(find.byKey(const ValueKey('rk-later')), findsNothing);
    await tap(tester, 'rk-save');
    // The storage password first, as before any key change (8.5).
    expect(find.byKey(const ValueKey('sec-current')), findsOneWidget);
    await passGate(tester);
    expect(find.text(l.secNewKeyUnsaved), findsOneWidget);
    await tap(tester, 'sec-new-key');
    expect(find.text(l.secNewKeyConfirm), findsNothing);
    expect(keys.newKeys, 1);
    expect(find.byType(RecoveryWordsGrid), findsOneWidget);
    expect(stored(), RecoveryKeyState.unsaved);
    await tap(tester, 'sec-key-done');
    expect(stored(), RecoveryKeyState.unverified);
    expect(find.byKey(const ValueKey('rk-unsaved')), findsNothing);
    expect(find.byKey(const ValueKey('rk-unverified')), findsOneWidget);
    await tap(tester, 'rk-later');
    expect(find.byKey(const ValueKey('rk-unverified')), findsNothing);
    expect(stored(), RecoveryKeyState.unverified, reason: 'only hidden');
  });

  testWidgets('a new key over a saved one: the warning, then «не сохранён» '
      'while shown', (tester) async {
    final keys = FakeKeys();
    await open(tester, keys, '/more/settings/new-recovery-key');
    expect(find.byKey(const ValueKey('rk-unsaved')), findsNothing);
    await tap(tester, 'sec-new-key');
    await tap(tester, 'sec-new-key-confirm');
    expect(stored(), RecoveryKeyState.unsaved);
    expect(find.byKey(const ValueKey('rk-unsaved')), findsOneWidget);
  });

  testWidgets('«Проверить ключ восстановления»: no password asked; the '
      'words are checked first, then against the storage; a fit makes it '
      '«сохранён»', (tester) async {
    final key = RecoveryKey.generate(crypto);
    final keys = FakeKeys()..recoveryWords = key.toWords();
    key.dispose();
    await open(
      tester,
      keys,
      '/more/settings/security',
      keyState: RecoveryKeyState.unverified,
    );
    final tile = find.byKey(const ValueKey('setting-verify_recovery_key'));
    await tester.ensureVisible(tile);
    await tester.pumpAndSettle();
    await tester.tap(tile);
    await settle(tester);
    expect(find.byKey(const ValueKey('sec-current')), findsNothing);
    expect(find.byType(SecretScreen), findsOneWidget);
    Future<void> check(String text) async {
      await tester.enterText(
        find.byKey(const ValueKey('sec-verify-words')),
        text,
      );
      await tap(tester, 'sec-verify-check');
    }

    await check('abandon ability');
    expect(find.text(l.frWordsCount(2)), findsOneWidget);
    expect(keys.checked, isEmpty, reason: 'not 24 words: not tried');
    final other = RecoveryKey.generate(crypto);
    await check(other.toWords().join(' '));
    other.dispose();
    expect(find.byKey(const ValueKey('sec-verify-wrong')), findsOneWidget);
    expect(stored(), RecoveryKeyState.unverified);
    // A paste from the printed page: numbers and dots go.
    final w = keys.recoveryWords;
    await check([for (var i = 0; i < 24; i++) '${i + 1}. ${w[i]}'].join('\n'));
    expect(find.byKey(const ValueKey('sec-verify-ok')), findsOneWidget);
    expect(stored(), RecoveryKeyState.saved);
    expect(find.byKey(const ValueKey('rk-unverified')), findsNothing);
  });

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
      // Not without the current storage password (requirements 8.5).
      expect(find.text(text), findsNothing, reason: title);
      expect(find.byKey(const ValueKey('sec-current')), findsOneWidget);
      await passGate(tester);
      expect(find.text(text), findsOneWidget, reason: title);
      go(tester, '/more/settings/security');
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
    await passGate(tester);
    expect(find.text(l.secRotateWhat), findsOneWidget);
  });

  testWidgets('password: the suggested phrase shown is out of captures, '
      'with its line; the repeat field counts too (question 8)', (
    tester,
  ) async {
    await open(tester, FakeKeys(), '/more/settings/change-password');
    expect(SecureWindow.instance.held, isFalse);
    await tap(tester, 'sec-suggest');
    expect(SecureWindow.instance.held, isTrue);
    expect(find.text(l.frSuggestedHint), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('sec-pw')), '');
    await tester.pump();
    expect(find.text(l.frSuggestedHint), findsNothing);
    expect(
      SecureWindow.instance.held,
      isTrue,
      reason: 'the phrase is still shown in the repeat field',
    );
    await tester.tap(find.byTooltip(l.frHide));
    await tester.pumpAndSettle();
    expect(SecureWindow.instance.held, isFalse);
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
    go(tester, '/more/settings/new-recovery-key');
    await settle(tester);
    await passGate(tester);
    expect(find.byKey(const ValueKey('sec-restricted')), findsOneWidget);
    expect(button(tester, 'sec-new-key').onPressed, isNull);
    go(tester, '/more/settings/rotation');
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
    // «Старый ключ перестанет работать» first; nothing changed yet.
    expect(find.text(l.secNewKeyConfirm), findsOneWidget);
    expect(keys.newKeys, 0);
    await tap(tester, 'sec-new-key-confirm');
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
    await tap(tester, 'sec-new-key-confirm');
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
    // 30 days after the last re-encryption (CRYPTO_SPEC.md 4.5, item 6).
    expect(find.byKey(const ValueKey('sec-until')), findsOneWidget);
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
      ..rotated = true
      ..total = 10
      ..remaining = 10
      ..accountStatus = AccountStatus.spam;
    await open(tester, keys, '/more/settings/rotation');
    // An account event, as the host sends it (SYNC-13-c).
    void event(AccountStatus s) =>
        ProviderScope.containerOf(tester.element(find.byType(MnemosApp)))
            .read(accountNoticesProvider.notifier)
            .onEvent(AccountStateChanged(record.id, s));
    expect(find.text(l.secProgress(0, 10)), findsOneWidget);
    expect(find.byKey(const ValueKey('sec-until')), findsOneWidget);
    expect(keys.reencryptCalls, 0);
    // The restriction is lifted: re-encryption starts by itself.
    keys.accountStatus = AccountStatus.ok;
    event(AccountStatus.ok);
    await settle(tester);
    expect(keys.remaining, 0);
    expect(find.text(l.secProgress(10, 10)), findsOneWidget);
    // Another rebuild while nothing is left: no more steps.
    final calls = keys.reencryptCalls;
    event(AccountStatus.ok);
    await settle(tester);
    expect(keys.reencryptCalls, calls);
  });

  testWidgets('the gate: a wrong password is refused and counted like a '
      'wrong PIN, with the same pause; the recovery key opens it too', (
    tester,
  ) async {
    final keys = FakeKeys()..recoveryWords = List.filled(24, 'abandon');
    await open(tester, keys, '/more/settings/change-password', pass: false);
    expect(find.text(l.secPasswordText), findsNothing);
    for (var i = 0; i < 5; i++) {
      await passGate(tester, 'wrong password $i');
      expect(find.text(l.secPasswordText), findsNothing);
    }
    expect(keys.checked, hasLength(5));
    // After 5 wrong tries: 30 seconds, without asking the profile.
    await passGate(tester);
    expect(find.textContaining(l.lkWait('').trim()), findsOneWidget);
    expect(keys.checked, hasLength(5));
    expect(find.text(l.secPasswordText), findsNothing);
    // The recovery key, typed out of captures.
    await tap(tester, 'sec-current-mode');
    expect(SecureWindow.instance.held, isTrue);
    expect(find.text(l.secGateKey), findsOneWidget);
  });

  testWidgets('the gate: the recovery key instead of the password', (
    tester,
  ) async {
    final keys = FakeKeys()..recoveryWords = List.filled(24, 'abandon');
    await open(tester, keys, '/more/settings/new-recovery-key', pass: false);
    await tap(tester, 'sec-current-mode');
    await passGate(tester, List.filled(23, 'abandon').join(' '));
    expect(find.text(l.secNewKeyText), findsNothing);
    expect(find.text(l.secGateWrong), findsOneWidget);
    await passGate(tester, ' ${List.filled(24, 'abandon').join('  ')} ');
    expect(find.text(l.secNewKeyText), findsOneWidget);
    expect(SecureWindow.instance.held, isFalse);
  });

  testWidgets('a rotation being decided: no new change, the progress says '
      'it waits and never «complete»', (tester) async {
    final keys = FakeKeys()
      ..rotationPending = true
      ..rotated = true
      ..complete = true
      ..total = 0
      ..remaining = 0;
    await open(tester, keys, '/more/settings/rotate-key', pass: false);
    // Without the password: the link to the progress.
    expect(find.byKey(const ValueKey('sec-rotation-going')), findsOneWidget);
    await passGate(tester);
    expect(find.byKey(const ValueKey('sec-rotate')), findsNothing);
    await tap(tester, 'sec-open-progress');
    expect(find.byKey(const ValueKey('sec-rotate-pending')), findsOneWidget);
    expect(find.byKey(const ValueKey('sec-complete')), findsNothing);
    expect(keys.reencryptCalls, 0);
  });

  testWidgets('a rotation going on: the settings lead back to its progress; '
      'none at all: «не меняли», never «complete»', (tester) async {
    final keys = FakeKeys()
      ..rotated = true
      ..accountStatus = AccountStatus.frozen;
    await open(tester, keys, '/more/settings/security');
    await tap(tester, 'setting-rotate_main_key');
    expect(find.byKey(const ValueKey('sec-rotation-going')), findsOneWidget);
    await tap(tester, 'sec-open-progress');
    expect(find.text(l.secProgress(0, 5)), findsOneWidget);
    keys.rotated = false;
    go(tester, '/more/settings/security');
    await settle(tester);
    go(tester, '/more/settings/rotation');
    await settle(tester);
    expect(find.byKey(const ValueKey('sec-none')), findsOneWidget);
    expect(find.byKey(const ValueKey('sec-complete')), findsNothing);
  });

  testWidgets('a won rotation not read back yet says so; an account problem '
      'while re-encrypting is «ожидание»', (tester) async {
    final keys = FakeKeys()
      ..rotation = (() =>
          RotationResult.won(RecoveryKey.generate(crypto), verified: false))
      ..reencryptThrows = const AccountRestricted(RestrictionKind.spam);
    await open(tester, keys, '/more/settings/rotate-key');
    await password(tester, 'another good password');
    await tap(tester, 'sec-rotate');
    expect(
      find.byKey(const ValueKey('sec-rotate-not-verified')),
      findsOneWidget,
    );
    await tap(tester, 'sec-key-done');
    expect(find.byKey(const ValueKey('sec-restricted')), findsOneWidget);
    expect(find.byKey(const ValueKey('sec-failed')), findsNothing);
  });

  testWidgets('a new key superseded by another device does not name the '
      'password; one sent later is shown with «ожидание»', (tester) async {
    final keys = FakeKeys()..result = KeysUpdateResult.superseded;
    await open(tester, keys, '/more/settings/new-recovery-key');
    await tap(tester, 'sec-new-key');
    await tap(tester, 'sec-new-key-confirm');
    expect(find.text(l.secSupersededKeys), findsOneWidget);
    expect(find.byType(RecoveryWordsGrid), findsNothing);
    keys.result = KeysUpdateResult.pending;
    await tap(tester, 'sec-new-key');
    await tap(tester, 'sec-new-key-confirm');
    expect(find.byKey(const ValueKey('sec-offline')), findsOneWidget);
    expect(find.byType(RecoveryWordsGrid), findsOneWidget);
  });

  test('the date of the old copies: 30 days after the last re-encryption, '
      'not before 30 days from now while objects remain', () {
    final now = DateTime(2026, 12, 16);
    final last = DateTime(2026, 12, 20).millisecondsSinceEpoch ~/ 1000;
    RotationStatus st({required int remaining, int? lastAt}) => RotationStatus(
      total: 10,
      remaining: remaining,
      skipped: const [],
      oldAwaitingGc: 10,
      compacted: false,
      lastReencryptDate: lastAt,
    );
    expect(oldCopiesUntil(st(remaining: 3), now), DateTime(2027, 1, 15));
    expect(
      oldCopiesUntil(st(remaining: 3, lastAt: last), now),
      DateTime(2027, 1, 19),
    );
    expect(
      oldCopiesUntil(st(remaining: 0, lastAt: last), now),
      DateTime(2027, 1, 19),
    );
    expect(oldCopiesUntil(st(remaining: 0), now), isNull);
    expect(oldCopiesUntil(const RotationStatus.none(), now), isNull);
  });
}
