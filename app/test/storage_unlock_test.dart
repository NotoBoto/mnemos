// The storage password after the keys changed elsewhere (stage 3 review,
// B4; CRYPTO-4.5-b, CRYPTO-4.3-f): the banner above the sections, the
// screen it opens, tries counted with the PIN, the notice gone once the
// password is in. The real host path is in sessions_test.dart.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/core/sessions.dart';
import 'package:mnemos/src/lock/lock_providers.dart';
import 'package:mnemos/src/lock/secret_screen.dart';
import 'package:mnemos/src/security/storage_unlock_screen.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:sodium/sodium_sumo.dart';

import 'support.dart';

late CryptoPrimitives crypto;

const rightPassword = ' the new storage password ';

final class _FakeUnlock implements KeysUnlock {
  final passwords = <String>[];
  final words = <List<String>>[];
  List<String> rightWords = const [];
  Object? throwing;
  Completer<void>? gate;

  @override
  Future<void> withPassword(Uint8List password) async {
    if (throwing case final e?) throw e;
    await gate?.future;
    final p = utf8.decode(password);
    passwords.add(p);
    if (p != rightPassword) throw const WrongPasswordException();
  }

  @override
  Future<void> withWords(List<String> w) async {
    words.add(List.of(w));
    if (w.join(' ') != rightWords.join(' ')) {
      throw const WrongRecoveryKeyException();
    }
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

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pumpAndSettle();
    }
  }

  ProviderContainer container(WidgetTester tester) =>
      ProviderScope.containerOf(tester.element(find.byType(MnemosApp)));

  Future<void> open(
    WidgetTester tester,
    _FakeUnlock fake,
    KeysNotice notice,
  ) async {
    l = await MnemosL10n.delegate.load(const Locale('ru'));
    await pumpApp(
      tester,
      size: const Size(420, 1600),
      profiles: MemoryProfilesFile(ProfileList([record], defaultId: record.id)),
      overrides: [
        cryptoProvider.overrideWith((ref) async => crypto),
        keysUnlockProvider.overrideWith((ref, id) => fake),
      ],
    );
    container(tester).read(keysNoticesProvider.notifier).set(record.id, notice);
    await settle(tester);
  }

  Future<void> enter(WidgetTester tester, String text) async {
    await tester.enterText(
      find.byKey(const ValueKey('keys-unlock-field')),
      text,
    );
    await tester.tap(find.byKey(const ValueKey('keys-unlock-enter')));
    await settle(tester);
  }

  testWidgets('CRYPTO-4.5-b: the banner opens the screen; a wrong password is '
      'counted like a wrong PIN; the right one (spaces kept) goes on and the '
      'banner goes', (tester) async {
    final fake = _FakeUnlock();
    await open(tester, fake, KeysNotice.passwordNeeded);
    expect(find.byKey(const ValueKey('keys-notice')), findsOneWidget);
    expect(find.textContaining(l.keysBannerNeed), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('keys-notice-enter')));
    await settle(tester);
    expect(find.text(l.keysUnlockNeedText), findsOneWidget);
    // Typed out of captures.
    expect(
      find.ancestor(
        of: find.byKey(const ValueKey('keys-unlock-field')),
        matching: find.byType(SecretScreen),
      ),
      findsOneWidget,
    );

    await enter(tester, 'not the password');
    expect(find.text(l.secGateWrong), findsOneWidget);
    final lock = await tester.runAsync(
      () => container(tester).read(appLockProvider.future),
    );
    expect(lock!.failures, 1);

    await enter(tester, rightPassword);
    expect(fake.passwords.last, rightPassword, reason: 'never trimmed');
    expect(find.byKey(const ValueKey('keys-unlock-done')), findsOneWidget);
    expect(lock.failures, 0);
    expect(container(tester).read(keysNoticesProvider), isEmpty);
    container(tester).read(routerProvider).go('/files');
    await settle(tester);
    expect(find.byKey(const ValueKey('keys-notice')), findsNothing);
  });

  testWidgets('CRYPTO-4.3-f: keys changed outside the app say so; the '
      'recovery key works too, a numbered paste is cleaned', (tester) async {
    final fake = _FakeUnlock()
      ..rightWords = List.generate(24, (i) => 'слово$i');
    await open(tester, fake, KeysNotice.keysNotAccepted);
    expect(find.textContaining(l.keysBannerHeld), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('keys-notice-enter')));
    await settle(tester);
    expect(find.text(l.keysUnlockHeldText), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('keys-unlock-mode')));
    await settle(tester);
    final pasted = [
      for (var i = 0; i < 24; i++) '${i + 1}. ${fake.rightWords[i]}',
    ].join('\n');
    await enter(tester, pasted);
    expect(fake.words.single, fake.rightWords);
    expect(find.byKey(const ValueKey('keys-unlock-done')), findsOneWidget);
  });

  testWidgets('no network: not a wrong try, said so', (tester) async {
    final fake = _FakeUnlock()..throwing = const NetworkError('down');
    await open(tester, fake, KeysNotice.passwordNeeded);
    container(tester)
        .read(routerProvider)
        .go('/more/settings/storage-unlock/${record.id}');
    await settle(tester);
    await enter(tester, 'whatever it is');
    expect(find.text(l.secGateUnavailable), findsOneWidget);
    final lock = await tester.runAsync(
      () => container(tester).read(appLockProvider.future),
    );
    expect(lock!.failures, 0);
  });

  testWidgets('ПР-14: "Back" while the password is checked leaves no half '
      'state: the check ends, the try is not counted, the banner goes', (
    tester,
  ) async {
    final fake = _FakeUnlock()..gate = Completer<void>();
    await open(tester, fake, KeysNotice.passwordNeeded);
    container(tester)
        .read(routerProvider)
        .go('/more/settings/storage-unlock/${record.id}');
    await settle(tester);
    await tester.enterText(
      find.byKey(const ValueKey('keys-unlock-field')),
      rightPassword,
    );
    await tester.tap(find.byKey(const ValueKey('keys-unlock-enter')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
    container(tester).read(routerProvider).go('/files');
    await settle(tester);
    expect(find.byType(StorageUnlockScreen), findsNothing);
    fake.gate!.complete();
    await settle(tester);
    expect(tester.takeException(), isNull);
    expect(fake.passwords, [rightPassword]);
    expect(container(tester).read(keysNoticesProvider), isEmpty);
    expect(find.byKey(const ValueKey('keys-notice')), findsNothing);
    final lock = await tester.runAsync(
      () => container(tester).read(appLockProvider.future),
    );
    expect(lock!.failures, 0);
  });
}
