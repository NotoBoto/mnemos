// The security screens (requirements 8.5 «Экраны безопасности профиля»)
// over a fake profile: the restriction says «ожидание» before anything is
// tried, each result has its banner, the new key is shown once out of
// captures, the rotation goes to its progress and re-encrypts only with
// the account free.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/system_ui.dart';
import 'package:mnemos/src/account/account_state.dart';
import 'package:mnemos/src/account/channel_notice.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/first_run/key_clipboard.dart';
import 'package:mnemos/src/lock/app_lock.dart' hide minPasswordLength;
import 'package:mnemos/src/lock/lock_providers.dart';
import 'package:mnemos/src/first_run/key_printer.dart';
import 'package:mnemos/src/lock/secret_screen.dart';
import 'package:mnemos/src/security/key_changes.dart';
import 'package:mnemos/src/lock/app_lock_screen.dart' show AppLockScreen;
import 'package:mnemos/src/security/recovery_key_state.dart' show clockProvider;
import 'package:mnemos/src/security/security_screens.dart';
import 'package:mnemos/src/security/storage_unlock_screen.dart'
    show keysCopyStuckProvider;
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:sodium/sodium_sumo.dart';

import 'lock/fake_hasher.dart';
import 'support.dart';

late CryptoPrimitives crypto;

final class _Printer implements KeyPrinter {
  final pages = <KeyPage>[];
  bool ok = true;
  @override
  Future<bool> print(KeyPage page) async {
    pages.add(page);
    return ok;
  }
}

var printer = _Printer();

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

  /// The bytes given to the core, copied (the screens zero theirs).
  final sentBytes = <Uint8List>[];
  final checked = <String>[];
  List<String> recoveryWords = const [];
  int newKeys = 0;
  RotationResult Function()? rotation;
  @override
  bool rotationPending = false;
  @override
  int keyVersion = 1;
  @override
  int? wonRotation;

  /// No storage password yet (CRYPTO-4.1-f): a password change clears it.
  @override
  bool passwordUnset = false;

  /// The recovery key was never shown (CRYPTO-4.2-e): a new key shown
  /// clears it.
  @override
  bool recoveryKeyUnseen = false;

  /// CRYPTO-4.4-a (М2): no more republication of the new copy.
  @override
  bool keysCopyStuck = false;

  /// SYNC-13-b: what the storage channel's check says now.
  @override
  List<ChannelProblem> channelProblems = const [];
  bool rotated = false;
  bool complete = false;

  /// What the host's `KeysFlagsChanged` does in the app: the sessions
  /// notify and [keyChangesProvider] is made anew.
  void Function()? flagsChanged;
  int? lastReencryptDate;
  int total = 5;
  int remaining = 5;
  int reencryptCalls = 0;

  /// Holds a password change or a new recovery key until completed: the
  /// operation is on its way (finding В4 of the PR 64 review).
  Completer<void>? hold;

  @override
  Future<KeysUpdateResult> changePassword(Uint8List password) async {
    if (throwing case final e?) throw e;
    await hold?.future;
    sentBytes.add(Uint8List.fromList(password));
    passwords.add(String.fromCharCodes(password));
    // The new keys.bin has no `pw_unset` (CRYPTO-4.4-b).
    if (result == KeysUpdateResult.done && passwordUnset) {
      passwordUnset = false;
      flagsChanged?.call();
    }
    return result;
  }

  /// The next new recovery key fails so before its keys.bin is sent (a
  /// network error in the sync before it), or after (the outcome unknown).
  Object? failBeforeSend;
  Object? failAfterSend;

  @override
  Future<(KeysUpdateResult, RecoveryKey)> newRecoveryKey({
    void Function()? beforeSend,
  }) async {
    newKeys++;
    await hold?.future;
    final before = failBeforeSend;
    failBeforeSend = null;
    if (before != null) throw before;
    beforeSend?.call();
    final after = failAfterSend;
    failAfterSend = null;
    if (after != null) throw after;
    if (result == KeysUpdateResult.done && recoveryKeyUnseen) {
      recoveryKeyUnseen = false;
      flagsChanged?.call();
    }
    return (result, RecoveryKey.generate(crypto));
  }

  @override
  Future<RotationResult> rotate(Uint8List password) async {
    sentBytes.add(Uint8List.fromList(password));
    if (throwing case final e?) throw e;
    await hold?.future;
    passwords.add(String.fromCharCodes(password));
    final r =
        rotation?.call() ??
        RotationResult.won(RecoveryKey.generate(crypto), verified: true);
    if (r.won) {
      rotated = true;
      keyVersion++;
      wonRotation = keyVersion;
    }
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
      : unknownProgress
      ? RotationStatus.unknown(remaining: remaining, skipped: const [])
      : RotationStatus(
          total: total,
          remaining: remaining,
          skipped: const [],
          oldAwaitingGc: complete ? 0 : total - remaining,
          compacted: complete,
          lastReencryptDate: lastReencryptDate,
          held: held,
        );

  /// The rotation came inside a snapshot (CRYPTO-4.5-g).
  bool unknownProgress = false;
  Map<HoldReason, int> held = const {};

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

/// A new view of [FakeKeys] each time [keyChangesProvider] is made, as
/// the app makes a new [ProfileKeyChanges] when the sessions notify.
final class _View implements KeyChanges {
  _View(this.k);
  final FakeKeys k;
  @override
  AccountStatus get accountStatus => k.accountStatus;
  @override
  bool get passwordUnset => k.passwordUnset;
  @override
  bool get recoveryKeyUnseen => k.recoveryKeyUnseen;
  @override
  bool get keysCopyStuck => k.keysCopyStuck;
  @override
  List<ChannelProblem> get channelProblems => k.channelProblems;
  @override
  bool get rotationPending => k.rotationPending;
  @override
  int get keyVersion => k.keyVersion;
  @override
  int? get wonRotation => k.wonRotation;
  @override
  Future<KeysUpdateResult> changePassword(Uint8List p) => k.changePassword(p);
  @override
  Future<(KeysUpdateResult, RecoveryKey)> newRecoveryKey({
    void Function()? beforeSend,
  }) => k.newRecoveryKey(beforeSend: beforeSend);
  @override
  Future<RotationResult> rotate(Uint8List p) => k.rotate(p);
  @override
  Future<int> reencrypt({int limit = 1 << 30}) => k.reencrypt(limit: limit);
  @override
  RotationStatus rotationStatus() => k.rotationStatus();
  @override
  Future<bool> checkPassword(Uint8List p) => k.checkPassword(p);
  @override
  Future<bool> checkRecoveryKey(List<String> w) => k.checkRecoveryKey(w);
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
  late SettingsStore store;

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
    UiPlatform platform = UiPlatform.android,
    MemoryKeyVault? vault,
    MemoryProfilesFile? profiles,
    SettingsStore? settings,
    DateTime Function()? clock,
  }) async {
    clip = _Clip();
    printer = _Printer();
    l = await MnemosL10n.delegate.load(const Locale('ru'));
    store = await pumpApp(
      tester,
      size: size,
      platform: platform,
      vault: vault,
      store: settings,
      profiles:
          profiles ??
          MemoryProfilesFile(ProfileList([record], defaultId: record.id)),
      overrides: [
        if (clock != null) clockProvider.overrideWithValue(clock),
        lockHasherProvider.overrideWith((ref) async => FakeHasher()),
        cryptoProvider.overrideWith((ref) async => crypto),
        keyChangesProvider.overrideWith((ref) {
          keys.flagsChanged = ref.invalidateSelf;
          return _View(keys);
        }),
        keyClipboardProvider.overrideWithValue(KeyClipboard(clip)),
        keyPrinterProvider.overrideWithValue(printer),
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

  /// The main screen (the start section) of the open profile.
  Future<void> home(WidgetTester tester) async {
    go(tester, '/photos');
    await settle(tester);
  }

  testWidgets('ПР-10, CRYPTO-4.2-e: the key never shown: the yellow banner '
      'on the main screen; «Позже» hides it on this device; «Сохранить» '
      'shows a new key without the «old key» warning, and the banner goes', (
    tester,
  ) async {
    final keys = FakeKeys()..recoveryKeyUnseen = true;
    await open(tester, keys, '/photos');
    expect(find.byKey(const ValueKey('pw-unset')), findsNothing);
    final banner = tester.widget<SeverityBanner>(
      find.byKey(const ValueKey('rk-unseen')),
    );
    expect(banner.severity, Severity.risk);
    expect(find.text(l.rkUnseenBanner), findsOneWidget);
    await tap(tester, 'rk-later');
    expect(find.byKey(const ValueKey('rk-unseen')), findsNothing);
    expect(keys.recoveryKeyUnseen, isTrue, reason: 'only hidden');
    // Hidden on this device only: the screen of the new key still says the
    // key was never shown.
    go(tester, '/more/settings/new-recovery-key');
    await settle(tester);
    // The storage password first, as before any key change (8.5).
    expect(find.byKey(const ValueKey('sec-current')), findsOneWidget);
    await passGate(tester);
    expect(find.text(l.secNewKeyUnsaved), findsOneWidget);
    await tap(tester, 'sec-new-key');
    expect(find.text(l.secNewKeyConfirm), findsNothing);
    expect(keys.newKeys, 1);
    expect(find.byType(RecoveryWordsGrid), findsOneWidget);
    expect(keys.recoveryKeyUnseen, isFalse);
    await tap(tester, 'sec-key-done');
    await home(tester);
    expect(find.byKey(const ValueKey('rk-unseen')), findsNothing);
  });

  testWidgets('requirements 4.1: «Позже» hides the yellow banner on this '
      'device across restarts; it comes back after the reminder period '
      '(recovery_key_reminder_months), never with the reminder off', (
    tester,
  ) async {
    final keys = FakeKeys()..recoveryKeyUnseen = true;
    final file = MemoryProfilesFile(
      ProfileList([record], defaultId: record.id),
    );
    var now = DateTime(2027, 1, 10);
    await open(tester, keys, '/photos', profiles: file, clock: () => now);
    await tap(tester, 'rk-later');
    expect(find.byKey(const ValueKey('rk-unseen')), findsNothing);
    expect(
      file.list.byId(record.id)!.recoveryLaterAt,
      now.millisecondsSinceEpoch ~/ 1000,
    );
    // A restart: still hidden (the default period is 6 months).
    now = DateTime(2027, 6, 1);
    await tester.pumpWidget(const SizedBox()); // the app restarts
    await open(tester, keys, '/photos', profiles: file, clock: () => now);
    expect(find.byKey(const ValueKey('rk-unseen')), findsNothing);
    // Past the period: the reminder brings it back.
    now = DateTime(2027, 7, 15);
    await tester.pumpWidget(const SizedBox()); // the app restarts
    await open(tester, keys, '/photos', profiles: file, clock: () => now);
    expect(find.byKey(const ValueKey('rk-unseen')), findsOneWidget);
    // The reminder turned off: «Позже» is for good.
    await tester.pumpWidget(const SizedBox()); // the app restarts
    final off = await newStore(platform: UiPlatform.android);
    await off.set('recovery_key_reminder_months', 0);
    await open(
      tester,
      keys,
      '/photos',
      profiles: file,
      settings: off,
      clock: () => now,
    );
    expect(find.byKey(const ValueKey('rk-unseen')), findsNothing);
  });

  testWidgets('ПР-10: «Сохранить» on the yellow banner leads to the new '
      'key', (tester) async {
    final keys = FakeKeys()..recoveryKeyUnseen = true;
    await open(tester, keys, '/photos');
    await tap(tester, 'rk-save');
    expect(find.byKey(const ValueKey('sec-current')), findsOneWidget);
    await passGate(tester);
    expect(find.text(l.secNewKeyUnsaved), findsOneWidget);
  });

  group('finding В4 of the PR 64 review: «Сохранить ключ» keeps the '
      'banner until «Записал»', () {
    Future<void> back(WidgetTester tester) async {
      await tester.binding.handlePopRoute();
      await tester.pump();
    }

    MemoryProfilesFile profiles() =>
        MemoryProfilesFile(ProfileList([record], defaultId: record.id));

    test('the mark goes through profiles.json and back; «Позже» is '
        'cleared with it', () {
      final marked = record
          .copyWith(recoveryLaterAt: 5)
          .copyWith(recoveryKeyPending: true, clearRecoveryLater: true);
      final again = ProfileRecord.fromJson(
        jsonDecode(jsonEncode(marked.toJson())),
      )!;
      expect(again.recoveryKeyPending, isTrue);
      expect(again.recoveryLaterAt, isNull);
      final cleared = again.copyWith(recoveryKeyPending: false);
      expect(cleared.toJson().containsKey('recovery_key_pending'), isFalse);
      expect(
        ProfileRecord.fromJson(cleared.toJson())!.recoveryKeyPending,
        isFalse,
      );
    });

    testWidgets('ПР-14: «Назад» does nothing while the key is made or its '
        'words are shown; «Записал» clears the mark and the banner', (
      tester,
    ) async {
      final file = profiles();
      final keys = FakeKeys()
        ..recoveryKeyUnseen = true
        ..hold = Completer<void>();
      await open(
        tester,
        keys,
        '/more/settings/new-recovery-key',
        profiles: file,
      );
      await tester.tap(find.byKey(const ValueKey('sec-new-key')));
      await settle(tester);
      expect(keys.newKeys, 1);
      expect(file.list.byId(record.id)!.recoveryKeyPending, isTrue);
      await back(tester);
      expect(find.byType(NewRecoveryKeyScreen), findsOneWidget);
      keys.hold!.complete();
      await settle(tester);
      expect(find.byType(RecoveryWordsGrid), findsOneWidget);
      // The flag is off in keys.bin, the words not confirmed yet.
      expect(keys.recoveryKeyUnseen, isFalse);
      await back(tester);
      expect(find.byType(RecoveryWordsGrid), findsOneWidget);
      expect(file.list.byId(record.id)!.recoveryKeyPending, isTrue);
      await tap(tester, 'sec-key-done');
      expect(find.byType(NewRecoveryKeyScreen), findsNothing);
      expect(file.list.byId(record.id)!.recoveryKeyPending, isFalse);
      await home(tester);
      expect(find.byKey(const ValueKey('rk-unseen')), findsNothing);
    });

    testWidgets('ПР-14 on a PC: the side mouse button «back» does nothing '
        'while the key is made or its words are shown either; after '
        '«Записал» it goes back again', (tester) async {
      final file = profiles();
      final keys = FakeKeys()
        ..recoveryKeyUnseen = true
        ..hold = Completer<void>();
      await open(
        tester,
        keys,
        '/more/settings/new-recovery-key',
        profiles: file,
        platform: UiPlatform.windows,
        size: const Size(1280, 2400),
      );
      Future<void> mouseBack() async {
        final g = await tester.createGesture(
          kind: PointerDeviceKind.mouse,
          buttons: kBackMouseButton,
        );
        await g.down(tester.getCenter(find.byType(Scaffold).last));
        await g.up();
        await g.removePointer();
        await settle(tester);
      }

      String at() =>
          ProviderScope.containerOf(tester.element(find.byType(MnemosApp)))
              .read(routerProvider)
              .routerDelegate
              .currentConfiguration
              .uri
              .toString();

      await tester.tap(find.byKey(const ValueKey('sec-new-key')));
      await settle(tester);
      await mouseBack();
      expect(find.byType(NewRecoveryKeyScreen), findsOneWidget);
      expect(at(), '/more/settings/new-recovery-key');
      keys.hold!.complete();
      await settle(tester);
      expect(find.byType(RecoveryWordsGrid), findsOneWidget);
      await mouseBack();
      expect(find.byType(RecoveryWordsGrid), findsOneWidget);
      expect(at(), '/more/settings/new-recovery-key');
      expect(file.list.byId(record.id)!.recoveryKeyPending, isTrue);
      await tap(tester, 'sec-key-done');
      expect(find.byType(NewRecoveryKeyScreen), findsNothing);
      // Nothing holds the pages now: the side button goes back as before.
      final before = at();
      go(tester, '/more/about');
      await settle(tester);
      await mouseBack();
      expect(at(), before);
    });

    testWidgets('ПР-14: the app killed while the key is made: after the '
        'restart the yellow banner is there (also after «Позже»), its new '
        'key asks no «old key» question; «Записал» ends it', (tester) async {
      final now = DateTime(2027, 1, 10);
      final file = MemoryProfilesFile(
        ProfileList([
          record.copyWith(recoveryLaterAt: now.millisecondsSinceEpoch ~/ 1000),
        ], defaultId: record.id),
      );
      final keys = FakeKeys()
        ..recoveryKeyUnseen = true
        ..hold = Completer<void>();
      await open(
        tester,
        keys,
        '/more/settings/new-recovery-key',
        profiles: file,
        clock: () => now,
      );
      await tester.tap(find.byKey(const ValueKey('sec-new-key')));
      await settle(tester);
      expect(file.list.byId(record.id)!.recoveryLaterAt, isNull);
      // Killed: the change went out (the flag is off), the words are lost.
      await tester.pumpWidget(const SizedBox());
      keys.hold!.complete();
      keys.hold = null;
      await settle(tester);
      expect(keys.recoveryKeyUnseen, isFalse);
      await open(tester, keys, '/photos', profiles: file, clock: () => now);
      expect(find.byKey(const ValueKey('rk-unseen')), findsOneWidget);
      await tap(tester, 'rk-save');
      await passGate(tester);
      expect(find.text(l.secNewKeyUnsaved), findsOneWidget);
      await tap(tester, 'sec-new-key');
      expect(find.text(l.secNewKeyConfirm), findsNothing);
      expect(keys.newKeys, 2);
      expect(find.byType(RecoveryWordsGrid), findsOneWidget);
      await tap(tester, 'sec-key-done');
      expect(file.list.byId(record.id)!.recoveryKeyPending, isFalse);
      await home(tester);
      expect(find.byKey(const ValueKey('rk-unseen')), findsNothing);
    });
  });

  testWidgets('a new key over a shown one: the warning first', (tester) async {
    final keys = FakeKeys();
    await open(tester, keys, '/more/settings/new-recovery-key');
    expect(find.byKey(const ValueKey('rk-unseen')), findsNothing);
    await tap(tester, 'sec-new-key');
    expect(find.text(l.secNewKeyConfirm), findsOneWidget);
    expect(keys.newKeys, 0);
    await tap(tester, 'sec-new-key-confirm');
    expect(keys.newKeys, 1);
    expect(find.byType(RecoveryWordsGrid), findsOneWidget);
  });

  testWidgets('«Проверить ключ восстановления»: no password asked; the '
      'words are checked first, then against the storage', (tester) async {
    final key = RecoveryKey.generate(crypto);
    final keys = FakeKeys()..recoveryWords = key.toWords();
    key.dispose();
    await open(tester, keys, '/more/settings/security');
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
    // A paste from the printed page: numbers and dots go.
    final w = keys.recoveryWords;
    await check([for (var i = 0; i < 24; i++) '${i + 1}. ${w[i]}'].join('\n'));
    expect(find.byKey(const ValueKey('sec-verify-ok')), findsOneWidget);
  });

  group('requirements 4.1: a storage without a password', () {
    testWidgets('ПР-10: the red banner on the main screen, no «Позже», over '
        'the yellow one; «Подробнее» tells the risk and leads to «Защитить»', (
      tester,
    ) async {
      final keys = FakeKeys()
        ..passwordUnset = true
        ..recoveryKeyUnseen = true;
      await open(tester, keys, '/photos');
      final banner = tester.widget<SeverityBanner>(
        find.byKey(const ValueKey('pw-unset')),
      );
      expect(banner.severity, Severity.error);
      expect(find.text(l.pwUnsetBanner), findsOneWidget);
      expect(find.byKey(const ValueKey('rk-later')), findsNothing);
      expect(find.byKey(const ValueKey('rk-unseen')), findsNothing);
      // One button (ПР-10, requirements 4.1): the details open by a tap on
      // the text; a screen reader gets it as the banner's action.
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('pw-unset')),
          matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
        ),
        findsOneWidget,
      );
      final semantics = tester.ensureSemantics();
      expect(
        tester.getSemantics(find.byKey(const ValueKey('pw-details'))),
        matchesSemantics(
          hasTapAction: true,
          onTapHint: l.accDetails,
          isLiveRegion: true,
          label: l.pwUnsetBanner,
        ),
      );
      semantics.dispose();
      await tester.tap(find.text(l.pwUnsetBanner));
      await settle(tester);
      expect(find.text(l.pwUnsetDetails), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text(l.protectAction),
        ),
      );
      await settle(tester);
      expect(find.byType(ProtectScreen), findsOneWidget);
    });

    testWidgets('requirements 8.5 (the user\'s decision of 20.12.2026): '
        '«Защитить» in an unfit channel says «Пароль не задать, пока …»; '
        'nothing is sent', (tester) async {
      final keys = FakeKeys()
        ..passwordUnset = true
        ..recoveryKeyUnseen = true
        ..channelProblems = const [ChannelProblem.public];
      await open(tester, keys, '/photos');
      await tap(tester, 'pw-protect');
      await password(tester, 'a brand new long password');
      await tap(tester, 'protect-go');
      expect(
        find.byKey(const ValueKey('sec-channel-setPassword-public')),
        findsOneWidget,
      );
      expect(
        find.text(
          'Пароль не задать, пока канал публичный: новый файл ключей '
          'увидели бы все. Сделайте канал частным в\u00a0его настройках '
          'в\u00a0Telegram.',
        ),
        findsOneWidget,
      );
      expect(find.text(l.channelPublicBanner), findsNothing);
      expect(keys.passwords, isEmpty);
      expect(keys.passwordUnset, isTrue);
    });

    testWidgets('«Защитить» (ПР-13): the password twice, hidden, no '
        'suggested phrase; «Ещё N символов» and «Пароли не совпадают» while '
        'typing; done: the red banner goes, the yellow one comes; the photo '
        'question on a phone', (tester) async {
      final keys = FakeKeys()
        ..passwordUnset = true
        ..recoveryKeyUnseen = true;
      await open(tester, keys, '/photos');
      await tap(tester, 'pw-protect');
      expect(find.byType(ProtectScreen), findsOneWidget);
      // No current password to ask: nothing gates it.
      expect(find.byKey(const ValueKey('sec-current')), findsNothing);
      expect(find.byKey(const ValueKey('protect-lock')), findsNothing);
      expect(find.text(l.protectText), findsOneWidget);
      expect(find.byKey(const ValueKey('sec-suggest')), findsNothing);
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('sec-pw')))
            .obscureText,
        isTrue,
      );
      expect(button(tester, 'protect-go').onPressed, isNull);
      await tester.enterText(find.byKey(const ValueKey('sec-pw')), 'short');
      await tester.pump();
      expect(find.text(l.pwMoreChars(12 - 5)), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('sec-pw')),
        'a brand new long password',
      );
      await tester.enterText(find.byKey(const ValueKey('sec-pw2')), 'other');
      await tester.pump();
      expect(find.byKey(const ValueKey('sec-pw-short')), findsNothing);
      expect(find.text(l.frPasswordsDiffer), findsOneWidget);
      expect(button(tester, 'protect-go').onPressed, isNull);
      expect(keys.passwords, isEmpty);
      await password(tester, 'a brand new long password');
      expect(find.text(l.frPasswordsDiffer), findsNothing);
      await tap(tester, 'protect-go');
      expect(keys.passwords, ['a brand new long password']);
      expect(keys.passwordUnset, isFalse);
      expect(find.byKey(const ValueKey('protect-done')), findsOneWidget);
      expect(find.text(l.photosQuestionTitle), findsOneWidget);
      await tap(tester, 'photos-later');
      expect(store.value('first_run_backup'), 'later');
      await home(tester);
      expect(find.byKey(const ValueKey('pw-unset')), findsNothing);
      expect(find.byKey(const ValueKey('rk-unseen')), findsOneWidget);
    });

    testWidgets('owner\'s live pass of PR 64: after «Защитить» on a phone '
        'the user is back on the main screen, where the banner was tapped', (
      tester,
    ) async {
      String at() =>
          ProviderScope.containerOf(tester.element(find.byType(MnemosApp)))
              .read(routerProvider)
              .routerDelegate
              .currentConfiguration
              .uri
              .toString();
      Future<void> protect() async {
        expect(find.byType(ProtectScreen), findsOneWidget);
        await password(tester, 'a brand new long password');
        await tap(tester, 'protect-go');
        expect(find.byKey(const ValueKey('protect-done')), findsOneWidget);
      }

      // Phone, from the banner on the main screen.
      final keys = FakeKeys()..passwordUnset = true;
      await open(tester, keys, '/photos');
      await tap(tester, 'pw-protect');
      await protect();
      await tap(tester, 'photos-later');
      expect(at(), '/photos');
      expect(find.byType(ProtectScreen), findsNothing);
    });

    testWidgets('owner\'s live pass of PR 64, PC: «Готово» after «Защитить» '
        'opened through «Подробнее» goes back to the main screen; opened '
        'in the settings, back to the settings', (tester) async {
      String at() =>
          ProviderScope.containerOf(tester.element(find.byType(MnemosApp)))
              .read(routerProvider)
              .routerDelegate
              .currentConfiguration
              .uri
              .toString();
      Future<void> protect() async {
        expect(find.byType(ProtectScreen), findsOneWidget);
        await password(tester, 'a brand new long password');
        await tap(tester, 'protect-go');
        expect(find.byKey(const ValueKey('protect-done')), findsOneWidget);
      }

      final keys = FakeKeys()..passwordUnset = true;
      await open(tester, keys, '/photos', platform: UiPlatform.windows);
      await tester.tap(find.text(l.pwUnsetBanner));
      await settle(tester);
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text(l.protectAction),
        ),
      );
      await settle(tester);
      await protect();
      await tap(tester, 'protect-close');
      expect(at(), '/photos');
    });

    testWidgets('owner\'s live pass of PR 64: «Задать пароль» in the '
        'settings opens «Защитить»; «Готово» goes back to the settings (the '
        'gate on «Замок приложения»: the test «…ProtectFirst… on a PC»)', (
      tester,
    ) async {
      final keys = FakeKeys()..passwordUnset = true;
      await open(
        tester,
        keys,
        '/more/settings/change-password',
        platform: UiPlatform.windows,
      );
      expect(find.byType(ProtectScreen), findsOneWidget);
      await password(tester, 'a brand new long password');
      await tap(tester, 'protect-go');
      await tap(tester, 'protect-close');
      expect(
        ProviderScope.containerOf(tester.element(find.byType(MnemosApp)))
            .read(routerProvider)
            .routerDelegate
            .currentConfiguration
            .uri
            .toString(),
        '/more/settings',
      );
    });

    testWidgets('review of PR 64: «Защитить» keeps its name for a screen '
        'reader while the progress replaces the text; the red banner at '
        '200% font: one labelled button, nothing overflows', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final handle = tester.ensureSemantics();
      final keys = FakeKeys()
        ..passwordUnset = true
        ..hold = Completer<void>();
      await open(tester, keys, '/photos');
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('pw-unset')), findsOneWidget);
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
      await tap(tester, 'pw-protect');
      await password(tester, 'a brand new long password');
      await tester.ensureVisible(find.byKey(const ValueKey('protect-go')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('protect-go')));
      await tester.pump();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('protect-go')),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      expect(
        tester.getSemantics(find.byKey(const ValueKey('protect-go'))),
        matchesSemantics(
          label: l.protectAction,
          isButton: true,
          hasEnabledState: true,
          isFocusable: true,
          hasFocusAction: true,
        ),
      );
      keys.hold!.complete();
      await settle(tester);
      expect(find.byKey(const ValueKey('protect-done')), findsOneWidget);
      handle.dispose();
    });

    testWidgets('review of stage 3, Б6 and Б7: a weak password of 12 '
        'characters and more is refused with «Слишком простой — добавьте ещё '
        'слово» (CRYPTO-4.1-d); the length counts after NFKC (CRYPTO-4.1-c); '
        'the core gets the NFKC bytes (CRYPTO-4.1-a)', (tester) async {
      final keys = FakeKeys()
        ..passwordUnset = true
        ..recoveryKeyUnseen = true;
      await open(tester, keys, '/photos');
      await tap(tester, 'pw-protect');
      for (final weak in ['aaaaaaaaaaaa', 'пароль123456', 'qwertyuiop123']) {
        await password(tester, weak);
        expect(find.byKey(const ValueKey('sec-pw-short')), findsNothing);
        expect(find.text(l.pwTooSimple), findsOneWidget, reason: weak);
        expect(button(tester, 'protect-go').onPressed, isNull, reason: weak);
      }
      // «ﬃ» is one code point and three after NFKC: 3 × 3 = 9, 3 more.
      await password(tester, 'ﬃﬃﬃ');
      expect(find.text(l.pwMoreChars(3)), findsOneWidget);
      // «й» decomposed (и + U+0306) and full-width Latin: what another
      // keyboard may give; the core gets one form only.
      const typed = 'Ｍｎｅｍｏｓ тихи\u0438\u0306 вечер над рекой';
      await password(tester, typed);
      expect(find.text(l.pwTooSimple), findsNothing);
      await tap(tester, 'protect-go');
      expect(keys.sentBytes, hasLength(1));
      expect(keys.sentBytes.single, passwordBytes(typed));
      expect(
        utf8.decode(keys.sentBytes.single),
        'Mnemos тихий вечер над рекой',
      );
    });

    testWidgets('review of #100: the two fields are compared after NFKC; '
        'the same password typed in another Unicode form agrees', (
      tester,
    ) async {
      final keys = FakeKeys()
        ..passwordUnset = true
        ..recoveryKeyUnseen = true;
      await open(tester, keys, '/photos');
      await tap(tester, 'pw-protect');
      const composed = 'тихий вечер над рекой';
      const decomposed = 'тихи\u0438\u0306 вечер над рекой';
      await tester.enterText(find.byKey(const ValueKey('sec-pw')), composed);
      await tester.enterText(find.byKey(const ValueKey('sec-pw2')), decomposed);
      await tester.pump();
      expect(find.text(l.frPasswordsDiffer), findsNothing);
      expect(button(tester, 'protect-go').onPressed, isNotNull);
      await tester.enterText(
        find.byKey(const ValueKey('sec-pw2')),
        'тихий вечер над рекою',
      );
      await tester.pump();
      expect(find.text(l.frPasswordsDiffer), findsOneWidget);
      expect(button(tester, 'protect-go').onPressed, isNull);
    });

    test('Б6: a weak new password never reaches the core, whatever the '
        'screen let through (CRYPTO-4.1-c, CRYPTO-4.1-d)', () {
      Uint8List b(String s) => Uint8List.fromList(utf8.encode(s));
      final weak = throwsA(isA<WeakPasswordException>());
      expect(() => requireStrongPassword(b('aaaaaaaaaaaa')), weak);
      expect(() => requireStrongPassword(b('short')), weak);
      expect(
        () => requireStrongPassword(Uint8List.fromList([0xff, 0x41])),
        weak,
      );
      // A leading BOM goes to the core but is invisible: not counted
      // (CRYPTO-4.1-c); 11 + BOM is too short.
      expect(checkPassword('\ufeffxk9vbz2mqtr').length, 11);
      expect(() => requireStrongPassword(b('\ufeffxk9vbz2mqtr')), weak);
      requireStrongPassword(b('a brand new long password'));
    });

    testWidgets('«Защитить» on a PC: no photo question; a copy that did not '
        'verify says the password is in force (CRYPTO-4.4-a, stage 3 review '
        'V12), the form is emptied', (tester) async {
      final keys = FakeKeys()
        ..passwordUnset = true
        ..result = KeysUpdateResult.verifyFailed;
      await open(
        tester,
        keys,
        '/more/settings/protect',
        size: const Size(1280, 2400),
        platform: UiPlatform.windows,
      );
      await password(tester, 'a brand new long password');
      await tap(tester, 'protect-go');
      expect(find.byKey(const ValueKey('sec-verify-failed')), findsOneWidget);
      // No password before: no «old password» named (second check, М4).
      expect(find.text(l.secVerifyFailedFirst), findsOneWidget);
      expect(find.text(l.secVerifyFailed), findsNothing);
      expect(find.text('a brand new long password'), findsNothing);
      keys.result = KeysUpdateResult.done;
      await password(tester, 'a brand new long password');
      await tap(tester, 'protect-go');
      expect(find.byKey(const ValueKey('protect-done')), findsOneWidget);
      expect(find.text(l.photosQuestionTitle), findsNothing);
      expect(find.byKey(const ValueKey('protect-close')), findsOneWidget);
    });

    testWidgets('«Защитить» with the app lock on: the PIN first (question '
        '12); a wrong PIN is refused', (tester) async {
      final vault = MemoryKeyVault();
      final lock = AppLock(
        vault: vault,
        hasher: FakeHasher(),
        random: crypto.randomBytes,
      );
      await lock.load();
      await lock.setSecret(
        LockKind.pin,
        Uint8List.fromList('246810'.codeUnits),
      );
      final keys = FakeKeys()..passwordUnset = true;
      await open(tester, keys, '/photos', vault: vault);
      // The app opens behind its lock.
      await tester.enterText(
        find.byKey(const ValueKey('lock-field')),
        '246810',
      );
      await tap(tester, 'lock-unlock');
      go(tester, '/more/settings/protect');
      await settle(tester);
      expect(find.text(l.protectLockFirst), findsOneWidget);
      expect(find.byKey(const ValueKey('sec-pw')), findsNothing);
      await tester.enterText(
        find.byKey(const ValueKey('protect-lock')),
        '111111',
      );
      await tap(tester, 'protect-lock-check');
      expect(find.text(l.secGateWrong), findsOneWidget);
      expect(find.byKey(const ValueKey('sec-pw')), findsNothing);
      await tester.enterText(
        find.byKey(const ValueKey('protect-lock')),
        '246810',
      );
      await tap(tester, 'protect-lock-check');
      expect(find.byKey(const ValueKey('sec-pw')), findsOneWidget);
      await password(tester, 'a brand new long password');
      await tap(tester, 'protect-go');
      expect(keys.passwords, ['a brand new long password']);
    });

    testWidgets('ПР-7: the app lock and a new main key say «Сначала '
        'защитите хранилище · Защитить»; after the password, the feature '
        'itself', (tester) async {
      final keys = FakeKeys()..passwordUnset = true;
      await open(tester, keys, '/more/settings/app-lock');
      expect(find.byKey(const ValueKey('protect-first')), findsOneWidget);
      expect(find.text(l.protectFirstText), findsOneWidget);
      expect(find.byKey(const ValueKey('al-set-pin')), findsNothing);
      go(tester, '/more/settings/rotate-key');
      await settle(tester);
      expect(find.byKey(const ValueKey('protect-first')), findsOneWidget);
      expect(find.byKey(const ValueKey('sec-current')), findsNothing);
      expect(find.text(l.secRotateWhat), findsNothing);
      await tap(tester, 'protect-first-go');
      expect(find.byType(ProtectScreen), findsOneWidget);
      await password(tester, 'a brand new long password');
      await tap(tester, 'protect-go');
      expect(find.byKey(const ValueKey('protect-done')), findsOneWidget);
      go(tester, '/more/settings/app-lock');
      await settle(tester);
      expect(find.byKey(const ValueKey('protect-first')), findsNothing);
      expect(find.byKey(const ValueKey('al-set-pin')), findsOneWidget);
      go(tester, '/more/settings/rotate-key');
      await settle(tester);
      expect(find.byKey(const ValueKey('protect-first')), findsNothing);
      expect(find.byKey(const ValueKey('sec-current')), findsOneWidget);
    });

    testWidgets('ПР-7: after «Защитить» the action goes on — back on '
        '«Замок приложения» (PC) and on «Сменить главный ключ» (phone), now '
        'open', (tester) async {
      final keys = FakeKeys()..passwordUnset = true;
      await open(
        tester,
        keys,
        '/more/settings/app-lock',
        size: const Size(1280, 2400),
        platform: UiPlatform.windows,
      );
      await tap(tester, 'protect-first-go');
      expect(find.byType(ProtectScreen), findsOneWidget);
      await password(tester, 'a brand new long password');
      await tap(tester, 'protect-go');
      await tap(tester, 'protect-close');
      expect(find.byType(ProtectScreen), findsNothing);
      expect(find.byType(AppLockScreen), findsOneWidget);
      expect(find.byKey(const ValueKey('protect-first')), findsNothing);
      expect(find.byKey(const ValueKey('al-set-pin')), findsOneWidget);

      final phoneKeys = FakeKeys()..passwordUnset = true;
      await tester.pumpWidget(const SizedBox()); // a new app
      await open(tester, phoneKeys, '/more/settings/rotate-key');
      await tap(tester, 'protect-first-go');
      await password(tester, 'a brand new long password');
      await tap(tester, 'protect-go');
      await tap(tester, 'photos-later');
      expect(find.byType(ProtectScreen), findsNothing);
      expect(find.byKey(const ValueKey('protect-first')), findsNothing);
      expect(find.byKey(const ValueKey('sec-current')), findsOneWidget);
    });

    testWidgets('«Сменить пароль» and «Новый ключ восстановления» are '
        '«Защитить» while there is no password (no gate to pass)', (
      tester,
    ) async {
      final keys = FakeKeys()..passwordUnset = true;
      await open(tester, keys, '/more/settings/change-password');
      expect(find.byType(ProtectScreen), findsOneWidget);
      expect(find.byKey(const ValueKey('sec-current')), findsNothing);
      go(tester, '/more/settings/new-recovery-key');
      await settle(tester);
      expect(find.byType(ProtectScreen), findsOneWidget);
      expect(find.byKey(const ValueKey('sec-new-key')), findsNothing);
      expect(keys.newKeys, 0);
    });

    testWidgets('the wipe after wrong tries is refused without a password', (
      tester,
    ) async {
      final keys = FakeKeys()..passwordUnset = true;
      await open(tester, keys, '/more/settings/security');
      final tile = find.byKey(const ValueKey('setting-wipe_after_failures'));
      await tester.ensureVisible(tile);
      await tester.pumpAndSettle();
      // Named, in the settings and in the refusal (requirements 8.5).
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('wipe-blocked')),
          matching: find.text(l.wpProtectFirstNamed('Mnemos')),
        ),
        findsOneWidget,
      );
      await tester.tap(tile);
      await settle(tester);
      expect(find.text(l.wpProtectFirstNamed('Mnemos')), findsNWidgets(2));
      expect(find.text(l.wpTitle), findsNothing);
      expect(store.value('wipe_after_failures'), isFalse);
    });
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

  testWidgets('password: no suggested phrase (17.12.2026); shown in clear '
      'text it is out of captures, the repeat field counts too (question '
      '8)', (tester) async {
    await open(tester, FakeKeys(), '/more/settings/change-password');
    expect(find.byKey(const ValueKey('sec-suggest')), findsNothing);
    expect(SecureWindow.instance.held, isFalse);
    await tester.enterText(find.byKey(const ValueKey('sec-pw')), 'some words');
    await tester.enterText(find.byKey(const ValueKey('sec-pw2')), 'some');
    await tester.pump();
    expect(SecureWindow.instance.held, isFalse, reason: 'hidden by dots');
    await tester.tap(find.byTooltip(l.frShow));
    await tester.pumpAndSettle();
    expect(SecureWindow.instance.held, isTrue);
    await tester.enterText(find.byKey(const ValueKey('sec-pw')), '');
    await tester.pump();
    expect(
      SecureWindow.instance.held,
      isTrue,
      reason: 'the repeat field is still shown',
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
    // CRYPTO-4.4-a (V12): the password of a copy that did not verify is in
    // force: said so, and the form is emptied like after a change.
    expect(find.text(l.secVerifyFailed), findsOneWidget);
    expect(find.text('a brand new long password'), findsNothing);
    // Restricted during the change: «ожидание», nothing changed.
    keys.throwing = const AccountRestricted(RestrictionKind.spam);
    await password(tester, 'a brand new long password');
    await tap(tester, 'sec-change');
    expect(find.byKey(const ValueKey('sec-restricted')), findsOneWidget);
    keys.throwing = StateError('no connection');
    await tap(tester, 'sec-change');
    expect(find.byKey(const ValueKey('sec-failed')), findsOneWidget);
  });

  testWidgets('CRYPTO-4.4-a (review of PR 68, second check, М2): once the '
      'copy is given up on, «verifyFailed» (which promises a new copy) is '
      'no longer shown; the keys banner says it', (tester) async {
    final keys = FakeKeys()..result = KeysUpdateResult.verifyFailed;
    await open(tester, keys, '/more/settings/change-password');
    await password(tester, 'a brand new long password');
    await tap(tester, 'sec-change');
    expect(find.byKey(const ValueKey('sec-verify-failed')), findsOneWidget);
    keys.keysCopyStuck = true;
    ProviderScope.containerOf(tester.element(find.byType(MnemosApp)))
        .read(keysCopyStuckProvider.notifier)
        .set('p', KeysCopyKind.password);
    await settle(tester);
    expect(find.byKey(const ValueKey('sec-verify-failed')), findsNothing);
    expect(outcomeBanner(l, KeyChangeOutcome.verifyFailed), isNotNull);
    expect(
      outcomeBanner(l, KeyChangeOutcome.verifyFailed, copyStuck: true),
      isNull,
    );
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
    // Printed like in the wizard: the same words, the same page.
    expect(find.text(l.frKeyPrintWarning), findsOneWidget);
    await tap(tester, 'sec-key-print');
    expect(printer.pages.single.words, words);
    expect(printer.pages.single.title, l.frKeyTitle);
    printer.ok = false;
    await tap(tester, 'sec-key-print');
    expect(find.text(l.frKeyPrintFailed), findsOneWidget);
    await tap(tester, 'sec-key-done');
    expect(find.byType(RecoveryWordsGrid), findsNothing);
    expect(SecureWindow.instance.held, isFalse);
    // The copy is cleared after 5 minutes, still ours.
    await tester.pump(const Duration(minutes: 5));
    await settle(tester);
    expect(clip.secret, isEmpty);
  });

  testWidgets('CRYPTO-4.4-a (stage 3 review, V12): a new key whose copy '
      'did not verify is in force: shown, and «not confirmed» stays until '
      '«Записал»', (tester) async {
    final keys = FakeKeys()..result = KeysUpdateResult.verifyFailed;
    final file = MemoryProfilesFile(
      ProfileList([record], defaultId: record.id),
    );
    await open(tester, keys, '/more/settings/new-recovery-key', profiles: file);
    await tap(tester, 'sec-new-key');
    await tap(tester, 'sec-new-key-confirm');
    expect(find.byType(RecoveryWordsGrid), findsOneWidget);
    expect(find.byKey(const ValueKey('sec-verify-failed')), findsOneWidget);
    expect(find.text(l.secVerifyFailedKey), findsOneWidget);
    expect(file.list.byId(record.id)!.recoveryKeyPending, isTrue);
    await tap(tester, 'sec-key-done');
    expect(file.list.byId(record.id)!.recoveryKeyPending, isFalse);
  });

  testWidgets('a new key failing before its keys.bin was sent leaves no '
      '«not confirmed» mark: no yellow banner, and the next try asks «Старый '
      'ключ перестанет работать» again (verifier of PR 64)', (tester) async {
    final keys = FakeKeys()..failBeforeSend = const NetworkError('offline');
    final file = MemoryProfilesFile(
      ProfileList([record], defaultId: record.id),
    );
    await open(tester, keys, '/more/settings/new-recovery-key', profiles: file);
    await tap(tester, 'sec-new-key');
    await tap(tester, 'sec-new-key-confirm');
    expect(keys.newKeys, 1);
    expect(find.byType(RecoveryWordsGrid), findsNothing);
    expect(file.list.byId(record.id)!.recoveryKeyPending, isFalse);
    await tap(tester, 'sec-new-key');
    expect(find.text(l.secNewKeyConfirm), findsOneWidget);
    await tap(tester, 'sec-new-key-confirm');
    expect(find.byType(RecoveryWordsGrid), findsOneWidget);
    await tap(tester, 'sec-key-done');
    await home(tester);
    expect(find.byKey(const ValueKey('rk-unseen')), findsNothing);
  });

  testWidgets('a new key failing after its keys.bin may have gone out keeps '
      'the mark: the yellow banner offers a new key (finding В4)', (
    tester,
  ) async {
    final keys = FakeKeys()..failAfterSend = const NetworkError('offline');
    final file = MemoryProfilesFile(
      ProfileList([record], defaultId: record.id),
    );
    await open(tester, keys, '/more/settings/new-recovery-key', profiles: file);
    await tap(tester, 'sec-new-key');
    await tap(tester, 'sec-new-key-confirm');
    expect(file.list.byId(record.id)!.recoveryKeyPending, isTrue);
    await home(tester);
    expect(find.byKey(const ValueKey('rk-unseen')), findsOneWidget);
  });

  testWidgets('an earlier mark stays when a later try fails before sending '
      '(verifier of PR 64)', (tester) async {
    final keys = FakeKeys()..failBeforeSend = const NetworkError('offline');
    final file = MemoryProfilesFile(
      ProfileList([
        record.copyWith(recoveryKeyPending: true),
      ], defaultId: record.id),
    );
    await open(tester, keys, '/more/settings/new-recovery-key', profiles: file);
    // Unsaved: no «old key» question.
    await tap(tester, 'sec-new-key');
    expect(keys.newKeys, 1);
    expect(file.list.byId(record.id)!.recoveryKeyPending, isTrue);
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

  group('CRYPTO-4.5-a, crash bench keys.rotate: the new recovery key of a '
      'rotation is marked like «Сохранить ключ» (finding В4 of the PR 64 '
      'review)', () {
    MemoryProfilesFile file() =>
        MemoryProfilesFile(ProfileList([record], defaultId: record.id));

    testWidgets('killed after keys.rotate went out: after the restart the '
        'yellow banner is there and gives a new key; «Записал» ends it', (
      tester,
    ) async {
      final f = file();
      final keys = FakeKeys()..hold = Completer<void>();
      await open(tester, keys, '/more/settings/rotate-key', profiles: f);
      await password(tester, 'another good password');
      await tester.tap(find.byKey(const ValueKey('sec-rotate')));
      await settle(tester);
      expect(f.list.byId(record.id)!.recoveryKeyPending, isTrue);
      // Killed: the rotation wins after the restart, its words are lost.
      await tester.pumpWidget(const SizedBox());
      keys.hold!.complete();
      keys.hold = null;
      await settle(tester);
      await open(tester, keys, '/photos', profiles: f);
      expect(find.byKey(const ValueKey('rk-unseen')), findsOneWidget);
      await tap(tester, 'rk-save');
      await passGate(tester);
      expect(find.text(l.secNewKeyUnsaved), findsOneWidget);
      await tap(tester, 'sec-new-key');
      expect(find.byType(RecoveryWordsGrid), findsOneWidget);
      await tap(tester, 'sec-key-done');
      expect(f.list.byId(record.id)!.recoveryKeyPending, isFalse);
      await home(tester);
      expect(find.byKey(const ValueKey('rk-unseen')), findsNothing);
    });

    testWidgets('won: the mark stays while the words are shown, «Записал» '
        'clears it', (tester) async {
      final f = file();
      final keys = FakeKeys();
      await open(tester, keys, '/more/settings/rotate-key', profiles: f);
      await password(tester, 'another good password');
      await tap(tester, 'sec-rotate');
      expect(find.byType(RecoveryWordsGrid), findsOneWidget);
      expect(f.list.byId(record.id)!.recoveryKeyPending, isTrue);
      // The words are on this screen: no «Сохраните ключ… · Сохранить»
      // over them (review A of PR 112, М2).
      expect(find.byKey(const ValueKey('rk-unseen')), findsNothing);
      await tap(tester, 'sec-key-done');
      expect(f.list.byId(record.id)!.recoveryKeyPending, isFalse);
    });

    testWidgets('review A of PR 99, minor 2: killed while the rotation was '
        'undecided, then it never happened or lost — no banner, and «Новый '
        'ключ» still warns that the key in force stops working; while it is '
        'being decided the banner stays', (tester) async {
      final f = file();
      final keys = FakeKeys()..hold = Completer<void>();
      await open(tester, keys, '/more/settings/rotate-key', profiles: f);
      await password(tester, 'another good password');
      await tester.tap(find.byKey(const ValueKey('sec-rotate')));
      await settle(tester);
      final mark = f.list.byId(record.id)!;
      expect(mark.recoveryKeyPending, isTrue);
      expect(mark.recoveryKeyRotation, 2);
      expect(
        ProfileRecord.fromJson(mark.toJson())!.recoveryKeyRotation,
        2,
        reason: 'kept across a restart',
      );
      await tester.pumpWidget(const SizedBox());
      keys.rotation = () => const RotationResult.lost();
      keys.hold!.complete();
      keys.hold = null;
      await settle(tester);
      // Being decided after the restart: the key may be the one in force.
      keys.rotationPending = true;
      await open(tester, keys, '/photos', profiles: f);
      expect(find.byKey(const ValueKey('rk-unseen')), findsOneWidget);
      // Decided: lost — another device's rotation to the same version won
      // (the only way to lose, CRYPTO-4.5-d): version 2, not this device's.
      await tester.pumpWidget(const SizedBox());
      keys
        ..rotationPending = false
        ..keyVersion = 2;
      await open(tester, keys, '/photos', profiles: f);
      expect(keys.wonRotation, isNull);
      expect(find.byKey(const ValueKey('rk-unseen')), findsNothing);
      // Never sent (killed before keys.rotate): version 1 — no banner either.
      await tester.pumpWidget(const SizedBox());
      keys.keyVersion = 1;
      await open(tester, keys, '/photos', profiles: f);
      expect(find.byKey(const ValueKey('rk-unseen')), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await open(tester, keys, '/more/settings/new-recovery-key', profiles: f);
      await tap(tester, 'sec-new-key');
      expect(find.text(l.secNewKeyConfirm), findsOneWidget);
    });

    testWidgets('lost, or refused before keys.rotate was queued: no new key '
        'in force, the record as it was', (tester) async {
      final f = file();
      final keys = FakeKeys()..rotation = () => const RotationResult.lost();
      await open(tester, keys, '/more/settings/rotate-key', profiles: f);
      await password(tester, 'another good password');
      await tap(tester, 'sec-rotate');
      expect(f.list.byId(record.id)!.recoveryKeyPending, isFalse);
      keys
        ..rotation = null
        ..throwing = const NetworkError('offline');
      await password(tester, 'another good password');
      await tap(tester, 'sec-rotate');
      expect(find.byType(RecoveryWordsGrid), findsNothing);
      expect(f.list.byId(record.id)!.recoveryKeyPending, isFalse);
    });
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

  testWidgets('CRYPTO-4.5-g: a change known only from a snapshot: no '
      'progress, no end, no date; the button stays and finishes what is '
      'known', (tester) async {
    final keys = FakeKeys()
      ..rotated = true
      ..unknownProgress = true
      ..remaining = 25;
    await open(tester, keys, '/more/settings/rotation');
    await settle(tester);
    expect(
      l.secRotationUnknown,
      'Главный ключ меняли. Ход перешифровки это устройство не знает: '
      'смотрите на устройстве, где ключ сменили.',
    );
    expect(find.text(l.secRotationUnknown), findsOneWidget);
    expect(keys.remaining, 0, reason: 'the known ones are done');
    for (final k in ['sec-none', 'sec-progress', 'sec-complete', 'sec-until']) {
      expect(find.byKey(ValueKey(k)), findsNothing, reason: k);
    }
    keys.remaining = 5;
    await tap(tester, 'sec-resume');
    await settle(tester);
    expect(keys.remaining, 0);
    expect(find.byKey(const ValueKey('sec-resume')), findsOneWidget);
  });

  testWidgets('CRYPTO-4.5-g: the change screen says so too and leads to the '
      'progress screen; a new change may be started', (tester) async {
    final keys = FakeKeys()
      ..rotated = true
      ..unknownProgress = true;
    await open(tester, keys, '/more/settings/rotate-key');
    expect(find.text(l.secRotationUnknown), findsOneWidget);
    expect(find.byKey(const ValueKey('sec-rotation-going')), findsNothing);
    expect(find.byKey(const ValueKey('sec-rotate')), findsOneWidget);
    await tap(tester, 'sec-open-progress');
    await settle(tester);
    expect(find.byKey(const ValueKey('sec-resume')), findsOneWidget);
  });

  testWidgets('SYNC-7.2-e: the screen says why old containers are held', (
    tester,
  ) async {
    final keys = FakeKeys()
      ..rotated = true
      ..total = 5
      ..held = {
        HoldReason.lastCopy: 1,
        HoldReason.noRow: 2,
        HoldReason.unread: 3,
      };
    await open(tester, keys, '/more/settings/rotation');
    await settle(tester);
    expect(find.text(l.secHeldLastCopy(1)), findsOneWidget);
    expect(find.text(l.secHeldNoRow(2)), findsOneWidget);
    expect(find.text(l.secHeldUnread(3)), findsOneWidget);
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

  testWidgets('stage 3 review, В3: the gate checks the password as typed, '
      'a space at its edge included; never trimmed', (tester) async {
    final keys = FakeKeys();
    await open(tester, keys, '/more/settings/change-password', pass: false);
    await passGate(tester, ' $currentPassword ');
    expect(keys.checked, [' $currentPassword ']);
    expect(find.text(l.secPasswordText), findsNothing);
    expect(find.text(l.secGateWrong), findsOneWidget);
  });

  testWidgets('stage 3 review, minor of «Мастер и профили»: the key pasted '
      'from the printed list (numbers, line breaks) opens the gate, as in '
      'the wizard', (tester) async {
    final keys = FakeKeys()..recoveryWords = List.filled(24, 'abandon');
    await open(tester, keys, '/more/settings/new-recovery-key', pass: false);
    await tap(tester, 'sec-current-mode');
    await passGate(
      tester,
      [for (var i = 1; i <= 24; i++) '$i. Abandon'].join('\n'),
    );
    expect(keys.checked, [List.filled(24, 'abandon').join(' ')]);
    expect(find.text(l.secNewKeyText), findsOneWidget);
  });

  testWidgets('stage 3 review, minor of «Мастер и профили»: a new password '
      'while a rotation is being decided waits for it and says why, not a '
      'general error', (tester) async {
    final keys = FakeKeys()..rotationPending = true;
    await open(tester, keys, '/more/settings/change-password');
    expect(
      find.byKey(const ValueKey('sec-password-rotate-pending')),
      findsOneWidget,
    );
    // The owner's text for this screen (review of PR 102, finding 4).
    expect(find.text(l.pfStrictRotating), findsOneWidget);
    expect(find.text(l.secRotatePending), findsNothing);
    await password(tester, 'correct horse battery staple new');
    final b = tester.widget<FilledButton>(
      find.byKey(const ValueKey('sec-change')),
    );
    expect(b.onPressed, isNull);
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

  testWidgets('SYNC-13-b (review A of PR 106, 2): a key change in an unfit '
      'channel says why in the words of its form (requirements 8.5), not '
      '«проверьте связь»; nothing is sent', (tester) async {
    final keys = FakeKeys()..channelProblems = const [ChannelProblem.public];
    await open(tester, keys, '/more/settings/change-password');
    await password(tester, 'a brand new long password');
    await tap(tester, 'sec-change');
    // The password in a public channel: why, in its own words (decision of
    // 19.12.2026), not the banner's.
    expect(
      find.byKey(const ValueKey('sec-channel-password-public')),
      findsOneWidget,
    );
    expect(
      find.text(
        'Пароль не сменить, пока канал публичный: новый файл ключей '
        'увидели бы все. Сделайте канал частным в\u00a0его настройках '
        'в\u00a0Telegram.',
      ),
      findsOneWidget,
    );
    expect(find.text(l.channelPublicBanner), findsNothing);
    expect(find.byKey(const ValueKey('sec-failed')), findsNothing);
    expect(keys.passwords, isEmpty);
    // A new recovery key: the same, by priority.
    keys.channelProblems = const [
      ChannelProblem.cannotDelete,
      ChannelProblem.autoDelete,
    ];
    go(tester, '/more/settings/new-recovery-key');
    await settle(tester);
    await passGate(tester);
    await tap(tester, 'sec-new-key');
    await tap(tester, 'sec-new-key-confirm');
    expect(
      find.text(
        'Новый ключ восстановления не создать, пока в\u00a0канале включено '
        'автоудаление: Telegram стёр бы новый файл ключей. Выключите '
        'автоудаление в\u00a0настройках канала в\u00a0Telegram.',
      ),
      findsOneWidget,
    );
    expect(find.text(l.channelAutoDeleteBanner), findsNothing);
    expect(keys.newKeys, 0);
    // A new main key: the copy restriction.
    keys.channelProblems = const [ChannelProblem.protectedContent];
    go(tester, '/more/settings/rotate-key');
    await settle(tester);
    await passGate(tester);
    await password(tester, 'another good password');
    await tap(tester, 'sec-rotate');
    expect(
      find.byKey(const ValueKey('sec-channel-mainKey-protectedContent')),
      findsOneWidget,
    );
    expect(
      find.text(
        channelBlocksText(l, KeyAction.mainKey, ChannelNotice.protectedContent),
      ),
      findsOneWidget,
    );
  });

  test('requirements 8.5: every action and channel problem has its words, '
      '«{action} … пока {state}: …»', () {
    for (final a in KeyAction.values) {
      for (final c in ChannelNotice.values) {
        final t = channelBlocksText(l, a, c);
        expect(t, contains(' пока '), reason: '$a $c');
        expect(t, endsWith('Telegram.'), reason: '$a $c');
      }
    }
    // «Защитить»: the four texts the user approved on 20.12.2026.
    expect(
      [
        for (final c in ChannelNotice.values)
          channelBlocksText(l, KeyAction.setPassword, c),
      ],
      [
        'Пароль не задать, пока канал публичный: новый файл ключей увидели '
            'бы все. Сделайте канал частным в\u00a0его настройках '
            'в\u00a0Telegram.',
        'Пароль не задать, пока в\u00a0канале включено автоудаление: '
            'Telegram стёр бы новый файл ключей. Выключите автоудаление '
            'в\u00a0настройках канала в\u00a0Telegram.',
        'Пароль не задать, пока в\u00a0канале включён запрет копирования: '
            'запись в\u00a0канал остановлена. Выключите «Запретить '
            'копирование» в\u00a0настройках канала в\u00a0Telegram.',
        'Пароль не задать, пока не хватает прав в\u00a0канале: новый файл '
            'ключей не записать. Выдайте права публиковать, редактировать '
            'и\u00a0удалять сообщения в\u00a0настройках канала '
            'в\u00a0Telegram.',
      ],
    );
    expect(
      channelBlocksText(l, KeyAction.mainKey, ChannelNotice.rights),
      'Главный ключ не сменить, пока не хватает прав в\u00a0канале: новый '
      'файл ключей не записать. Выдайте права публиковать, редактировать '
      'и\u00a0удалять сообщения в\u00a0настройках канала в\u00a0Telegram.',
    );
  });

  testWidgets('SYNC-13-b (review A of PR 106, 2): turned unfit during the '
      'change or the re-encryption: the channel banner; fixed meanwhile or '
      'without an agreed text: «failed», trying again is right', (
    tester,
  ) async {
    final keys = FakeKeys()
      ..throwing = ChannelUnfit(const [ChannelProblem.protectedContent]);
    await open(tester, keys, '/more/settings/change-password');
    await password(tester, 'a brand new long password');
    await tap(tester, 'sec-change');
    // The check says it is fixed already.
    expect(find.byKey(const ValueKey('channel-notice')), findsNothing);
    expect(find.byKey(const ValueKey('sec-failed')), findsOneWidget);
    final run = await runKeyChange<int>(
      keys,
      () => throw ChannelUnfit(const [ChannelProblem.autoDelete]),
    );
    expect(run.$1, KeyChangeOutcome.channelUnfit);
    expect(
      outcomeBanner(l, KeyChangeOutcome.channelUnfit),
      isA<SeverityBanner>(),
    );
  });

  testWidgets('SYNC-13-b (review A of PR 106, 2): the re-encryption stopped '
      'by an unfit channel says why; the button resumes', (tester) async {
    final keys = FakeKeys()
      ..rotated = true
      ..reencryptThrows = ChannelUnfit(const [ChannelProblem.cannotPost])
      ..channelProblems = const [ChannelProblem.cannotPost];
    await open(tester, keys, '/more/settings/rotation');
    expect(
      find.text(channelBlocksText(l, KeyAction.mainKey, ChannelNotice.rights)),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('sec-failed')), findsNothing);
    expect(find.byKey(const ValueKey('sec-resume')), findsOneWidget);
  });

  testWidgets('a new key superseded by another device does not name the '
      'password; one sent later is shown with «ожидание»', (tester) async {
    final keys = FakeKeys()..result = KeysUpdateResult.superseded;
    await open(tester, keys, '/more/settings/new-recovery-key');
    await tap(tester, 'sec-new-key');
    await tap(tester, 'sec-new-key-confirm');
    expect(find.text(l.secSupersededKeys), findsOneWidget);
    expect(find.byType(RecoveryWordsGrid), findsNothing);
    // The superseding file may keep this key's wrap_rk (a password changed
    // on the other device): its words are lost, so the next key is made
    // without the «old key» question (finding В4 of the PR 64 review).
    keys.result = KeysUpdateResult.pending;
    await tap(tester, 'sec-new-key');
    expect(find.text(l.secNewKeyConfirm), findsNothing);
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
    expect(
      oldCopiesUntil(
        const RotationStatus.unknown(remaining: 3, skipped: []),
        now,
      ),
      isNull,
    );
  });

  testWidgets('requirements 8.1 (user check 19.12.2026): banners sit under '
      'the screen title, not over it; the screen their button leads to does '
      'not show them; the splash is let go once the first screen stays', (
    tester,
  ) async {
    final keys = FakeKeys()..recoveryKeyUnseen = true;
    await open(tester, keys, '/photos');
    expect(SplashRelease.done, isTrue);
    final banner = find.byKey(const ValueKey('rk-unseen'));
    final bar = find.byType(AppBar);
    expect(banner, findsOneWidget);
    expect(
      tester.getTopLeft(banner).dy,
      greaterThanOrEqualTo(tester.getBottomLeft(bar).dy),
    );
    // Inset like every banner.
    expect(tester.getTopLeft(banner).dx, 12);
    go(tester, '/more/settings/new-recovery-key');
    await settle(tester);
    expect(find.byKey(const ValueKey('rk-unseen')), findsNothing);
    go(tester, '/more/settings/change-password');
    await settle(tester);
    expect(find.byKey(const ValueKey('rk-unseen')), findsOneWidget);
  });

  testWidgets('requirements 4.1 (decision of 19.12.2026): after «Позже» a dot '
      'at «Ещё», at «Настройки» and at «Безопасность» while the key is not '
      'saved; none before, none once saved', (tester) async {
    final keys = FakeKeys()..recoveryKeyUnseen = true;
    await open(tester, keys, '/photos');
    final dot = find.byKey(const ValueKey('mark-dot'));
    expect(dot, findsNothing);
    await tap(tester, 'rk-later');
    expect(
      find.descendant(of: find.byType(NavigationBar), matching: dot),
      findsOneWidget,
    );
    go(tester, '/more');
    await settle(tester);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('more-/more/settings')),
        matching: dot,
      ),
      findsOneWidget,
    );
    go(tester, '/more/settings');
    await settle(tester);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('category-security')),
        matching: dot,
      ),
      findsOneWidget,
    );
    keys
      ..recoveryKeyUnseen = false
      ..flagsChanged?.call();
    await settle(tester);
    expect(dot, findsNothing);
  });

  testWidgets('requirements 8.5 (user check 19.12.2026): no «Забыли пароль? '
      'Ввести ключ восстановления» while the recovery key is not saved', (
    tester,
  ) async {
    final keys = FakeKeys()..recoveryKeyUnseen = true;
    await open(tester, keys, '/more/settings/change-password', pass: false);
    expect(find.byKey(const ValueKey('sec-current')), findsOneWidget);
    expect(find.byKey(const ValueKey('sec-current-mode')), findsNothing);
    keys
      ..recoveryKeyUnseen = false
      ..flagsChanged?.call();
    await settle(tester);
    expect(find.byKey(const ValueKey('sec-current-mode')), findsOneWidget);
    // A key shown but not confirmed (the process killed before «Записал»)
    // may be written down: the link stays (review A of PR 112, В2).
    await tester.pumpWidget(const SizedBox()); // the app restarts
    await open(
      tester,
      FakeKeys(),
      '/more/settings/change-password',
      pass: false,
      profiles: MemoryProfilesFile(
        ProfileList([
          record.copyWith(recoveryKeyPending: true),
        ], defaultId: record.id),
      ),
    );
    expect(find.byKey(const ValueKey('rk-unseen')), findsOneWidget);
    expect(find.byKey(const ValueKey('sec-current-mode')), findsOneWidget);
  });
}
