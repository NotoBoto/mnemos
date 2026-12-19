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
import 'package:mnemos/src/account/channel_notice.dart';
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
    final rk = RecoveryKey.generate(crypto);
    final fake = _FakeUnlock()..rightWords = rk.toWords();
    rk.dispose();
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

  testWidgets('words checked before the try (review of PR 68, 2): 23 words '
      'or a word not in the list is said and not counted; a Cyrillic twin '
      'is read as its Latin letter', (tester) async {
    final rk = RecoveryKey.generate(crypto);
    final fake = _FakeUnlock()..rightWords = rk.toWords();
    rk.dispose();
    await open(tester, fake, KeysNotice.passwordNeeded);
    container(tester)
        .read(routerProvider)
        .go('/more/settings/storage-unlock/${record.id}');
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('keys-unlock-mode')));
    await settle(tester);
    final lock = await tester.runAsync(
      () => container(tester).read(appLockProvider.future),
    );
    await enter(tester, fake.rightWords.take(23).join(' '));
    expect(find.text(l.frWordsCount(23)), findsOneWidget);
    await enter(tester, ['zzzz', ...fake.rightWords.skip(1)].join(' '));
    expect(find.text(l.frWordUnknown(1, 'zzzz')), findsOneWidget);
    expect(fake.words, isEmpty, reason: 'nothing was tried');
    expect(lock!.failures, 0);
    // One Latin letter typed on the Russian layout: still the key.
    final i = fake.rightWords.indexWhere((w) => w.contains('a'));
    final typed = List.of(fake.rightWords);
    typed[i] = typed[i].replaceFirst('a', 'а');
    await enter(tester, typed.join(' '));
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

  testWidgets('ПР-14 (review of PR 68, 7): "Back" during the check of a '
      'wrong password does not skip the count', (tester) async {
    final fake = _FakeUnlock()..gate = Completer<void>();
    await open(tester, fake, KeysNotice.passwordNeeded);
    container(tester)
        .read(routerProvider)
        .go('/more/settings/storage-unlock/${record.id}');
    await settle(tester);
    await tester.enterText(
      find.byKey(const ValueKey('keys-unlock-field')),
      'not the password',
    );
    await tester.tap(find.byKey(const ValueKey('keys-unlock-enter')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
    container(tester).read(routerProvider).go('/files');
    await settle(tester);
    fake.gate!.complete();
    await settle(tester);
    expect(tester.takeException(), isNull);
    final lock = await tester.runAsync(
      () => container(tester).read(appLockProvider.future),
    );
    expect(lock!.failures, 1);
    expect(container(tester).read(keysNoticesProvider), isNotEmpty);
  });

  testWidgets('two profiles waiting: a banner each (review of PR 68, 8)', (
    tester,
  ) async {
    await open(tester, _FakeUnlock(), KeysNotice.passwordNeeded);
    container(tester)
        .read(keysNoticesProvider.notifier)
        .set('p-0000000b', KeysNotice.keysNotAccepted);
    await settle(tester);
    expect(find.byKey(const ValueKey('keys-notice')), findsNWidgets(2));
    expect(find.textContaining(l.keysBannerNeed), findsOneWidget);
    expect(find.textContaining(l.keysBannerHeld), findsOneWidget);
  });

  testWidgets('CRYPTO-4.4-a (review of PR 68, second check, М2): a copy that '
      'cannot be confirmed: a warning in the keys banner, its words by the '
      'change (password, recovery key, first password), no button; gone '
      'once confirmed', (tester) async {
    await open(tester, _FakeUnlock(), KeysNotice.passwordNeeded);
    final keys = container(tester).read(keysNoticesProvider.notifier);
    keys.clear(record.id);
    final stuck = container(tester).read(keysCopyStuckProvider.notifier);
    for (final (kind, text) in [
      (KeysCopyKind.password, l.keysBannerCopyStuck),
      (KeysCopyKind.recoveryKey, l.keysBannerCopyStuckKey),
      (KeysCopyKind.firstPassword, l.keysBannerCopyStuckFirst),
    ]) {
      stuck.set(record.id, kind);
      await settle(tester);
      expect(find.byKey(const ValueKey('keys-copy-stuck')), findsOneWidget);
      expect(find.text(text), findsOneWidget, reason: '$kind');
      expect(find.byKey(const ValueKey('keys-notice-enter')), findsNothing);
      final banner = tester.widget<SeverityBanner>(
        find.byKey(const ValueKey('keys-copy-stuck')),
      );
      expect(banner.severity, Severity.risk);
    }
    expect(l.keysBannerCopyStuckFirst, isNot(contains('старый пароль')));
    // Together with a password notice: both are said.
    keys.set(record.id, KeysNotice.passwordNeeded);
    await settle(tester);
    expect(find.byKey(const ValueKey('keys-notice')), findsOneWidget);
    expect(find.byKey(const ValueKey('keys-copy-stuck')), findsOneWidget);
    stuck.set(record.id, null);
    await settle(tester);
    expect(find.byKey(const ValueKey('keys-copy-stuck')), findsNothing);
    expect(find.byKey(const ValueKey('keys-notice')), findsOneWidget);
  });

  testWidgets('SYNC-13-b, SYNC-13-d (owner\'s decisions of 19.12.2026): '
      'an unfit channel: one red banner without a button, the agreed words '
      'by priority (public, auto-delete, copy restriction, rights); none '
      'for the pin right alone; gone once fixed', (tester) async {
    await open(tester, _FakeUnlock(), KeysNotice.passwordNeeded);
    container(tester).read(keysNoticesProvider.notifier).clear(record.id);
    final n = container(tester).read(channelNoticesProvider.notifier);
    const public =
        'Канал стал публичным: файл ключей виден всем. Запись остановлена. '
        'Сделайте канал частным в его настройках в Telegram — запись '
        'продолжится сама.';
    const autoDelete =
        'В канале включено автоудаление: Telegram сотрёт файлы. Запись '
        'остановлена. Выключите автоудаление в настройках канала в Telegram '
        '— запись продолжится сама.';
    const protectedContent =
        'В канале включён запрет копирования: зеркала и сохранение не '
        'работают. Запись остановлена. Выключите «Запретить копирование» в '
        'настройках канала в Telegram — запись продолжится сама.';
    const rights =
        'Не хватает прав в канале: нужно публиковать, редактировать и '
        'удалять сообщения. Запись остановлена. Выдайте эти права в '
        'настройках канала в Telegram — запись продолжится сама.';
    for (final (problems, text) in [
      (
        [
          ChannelProblem.autoDelete,
          ChannelProblem.protectedContent,
          ChannelProblem.public,
          ChannelProblem.cannotPost,
        ],
        public,
      ),
      (
        [
          ChannelProblem.autoDelete,
          ChannelProblem.protectedContent,
          ChannelProblem.cannotDelete,
        ],
        autoDelete,
      ),
      (
        [ChannelProblem.protectedContent, ChannelProblem.cannotEdit],
        protectedContent,
      ),
      ([ChannelProblem.cannotPost], rights),
      ([ChannelProblem.cannotEdit, ChannelProblem.cannotPin], rights),
      ([ChannelProblem.cannotDelete], rights),
    ]) {
      n.onCheck(record.id, problems);
      await settle(tester);
      expect(find.byKey(const ValueKey('channel-notice')), findsOneWidget);
      final banner = tester.widget<SeverityBanner>(
        find.byKey(const ValueKey('channel-notice')),
      );
      // Red: «ошибка» (requirements 8.1), as agreed.
      expect(banner.severity, Severity.error);
      expect(banner.actions, isEmpty);
      // The words as agreed; no-break spaces only where the typography
      // rules put them.
      expect(banner.text.replaceAll('\u00a0', ' '), text, reason: '$problems');
    }
    // The approved no-break space of the public text.
    n.onCheck(record.id, [ChannelProblem.public]);
    await settle(tester);
    expect(
      tester
          .widget<SeverityBanner>(find.byKey(const ValueKey('channel-notice')))
          .text,
      contains('в\u00a0Telegram'),
    );
    // Without the right to pin writes go on: no banner; nor once fixed.
    for (final problems in [
      [ChannelProblem.cannotPin],
      <ChannelProblem>[],
    ]) {
      n.onCheck(record.id, problems);
      await settle(tester);
      expect(find.byKey(const ValueKey('channel-notice')), findsNothing);
    }
  });

  testWidgets('SYNC-13-e (review A of PR 106, 1): after the channel was seen '
      'public, a yellow advice to change the main key with «Позже» and '
      '«Сменить главный ключ» (decision of 19.12.2026); not while it is public nor before a check answered nor for '
      'a closed profile; again after a new public; gone once the main key '
      'changed', (tester) async {
    await open(tester, _FakeUnlock(), KeysNotice.passwordNeeded);
    final c = container(tester);
    c.read(keysNoticesProvider.notifier).clear(record.id);
    final profiles = c.read(profilesProvider.notifier);
    Finder advice() => find.byKey(const ValueKey('channel-was-public'));
    Future<ProfileRecord> rec() async =>
        (await tester.runAsync(profiles.latest))!.byId(record.id)!;

    expect(advice(), findsNothing);
    // Seen public with main key 1: while public, only the red banner.
    c.read(channelNoticesProvider.notifier).onCheck(record.id, [
      ChannelProblem.public,
    ]);
    await tester.runAsync(() => rememberPublicSeen(profiles, record.id, 1));
    await settle(tester);
    expect(find.byKey(const ValueKey('channel-notice')), findsOneWidget);
    expect(advice(), findsNothing);
    // Seen public before, opened again: until a check answers, nothing
    // (the channel may still be public).
    c.read(channelNoticesProvider.notifier).onCheck(record.id, const []);
    await settle(tester);
    expect(advice(), findsNothing);
    // A check says it is not public: the advice, yellow, the agreed words,
    // «Позже» and «Сменить главный ключ».
    c.read(channelCheckedProvider.notifier).add(record.id);
    await settle(tester);
    final banner = tester.widget<SeverityBanner>(advice());
    expect(banner.severity, Severity.risk);
    expect(
      banner.text,
      'Канал был публичным: файл ключей мог скопировать кто угодно. Если '
      'пароль хранилища мог быть угадан, смените главный ключ: '
      'Безопасность → «Сменить главный ключ».',
    );
    expect(banner.actions, hasLength(2));
    expect(find.text(l.frLater), findsOneWidget);
    expect(
      find.descendant(of: advice(), matching: find.text(l.sRotateMainKey)),
      findsOneWidget,
    );
    // «Сменить главный ключ» opens that screen; the advice is not shown
    // there, where its button leads (requirements 8.1).
    await tester.tap(find.byKey(const ValueKey('channel-was-public-rotate')));
    await settle(tester);
    expect(
      c.read(routerProvider).routerDelegate.currentConfiguration.uri.path,
      '/more/settings/rotate-key',
    );
    expect(advice(), findsNothing);
    c.read(routerProvider).go('/photos');
    await settle(tester);
    expect(advice(), findsOneWidget);
    // Shown with another channel problem too: it is about the past.
    c.read(channelNoticesProvider.notifier).onCheck(record.id, [
      ChannelProblem.autoDelete,
    ]);
    await settle(tester);
    expect(advice(), findsOneWidget);
    c.read(channelNoticesProvider.notifier).onCheck(record.id, const []);
    // «Позже»: remembered for the profile.
    await tester.tap(find.byKey(const ValueKey('channel-was-public-later')));
    await settle(tester);
    expect(advice(), findsNothing);
    expect((await rec()).publicLaterAt, isNotNull);
    // Public again (seen here): shown again once private.
    await tester.runAsync(() => rememberPublicSeen(profiles, record.id, 1));
    await settle(tester);
    expect(advice(), findsOneWidget);
    expect((await rec()).publicLaterAt, isNull);
    // The main key changed since (version 2): done with.
    await tester.runAsync(
      () => forgetPublicSeen(profiles, record.id, keyVersion: 1),
    );
    await settle(tester);
    expect(advice(), findsOneWidget, reason: 'the same version: kept');
    await tester.runAsync(
      () => forgetPublicSeen(profiles, record.id, keyVersion: 2),
    );
    await settle(tester);
    expect(advice(), findsNothing);
    expect((await rec()).publicSeenKeyVersion, isNull);
    // A closed profile (no check of its own): never.
    await tester.runAsync(() => rememberPublicSeen(profiles, record.id, 2));
    await settle(tester);
    expect(advice(), findsOneWidget);
    c.read(channelCheckedProvider.notifier).clear(record.id);
    await settle(tester);
    expect(advice(), findsNothing);
  });

  test('SYNC-13-e: the advice is kept in profiles.json; shown only when '
      'seen, not put off, not public now and the key not newer; «Позже» '
      'puts it off for 3 days (decision of 20.12.2026)', () {
    final t0 = DateTime(2027, 1, 10);
    final seen = record.copyWith(publicSeenKeyVersion: 3);
    final back = ProfileRecord.fromJson(
      jsonDecode(jsonEncode(seen.copyWith(publicLaterAt: 1000).toJson())),
    )!;
    expect(back.publicSeenKeyVersion, 3);
    expect(back.publicLaterAt, 1000);
    expect(
      ProfileRecord.fromJson(record.toJson())!.publicSeenKeyVersion,
      isNull,
    );
    expect(record.toJson().containsKey('public_later_at'), isFalse);
    expect(
      publicAdviceShown(record, checked: true, now: null, time: t0),
      isFalse,
    );
    expect(publicAdviceShown(seen, checked: true, now: null, time: t0), isTrue);
    // Review A of PR 106 (second look): not before a check answered.
    expect(
      publicAdviceShown(seen, checked: false, now: null, time: t0),
      isFalse,
    );
    expect(
      publicAdviceShown(
        seen,
        checked: true,
        now: ChannelNotice.rights,
        time: t0,
      ),
      isTrue,
    );
    expect(
      publicAdviceShown(
        seen,
        checked: true,
        now: ChannelNotice.public,
        time: t0,
      ),
      isFalse,
    );
    expect(
      publicAdviceShown(
        seen,
        checked: true,
        now: null,
        time: t0,
        keyVersion: 3,
      ),
      isTrue,
    );
    expect(
      publicAdviceShown(
        seen,
        checked: true,
        now: null,
        time: t0,
        keyVersion: 4,
      ),
      isFalse,
    );
    final later = seen.copyWith(
      publicLaterAt: t0.millisecondsSinceEpoch ~/ 1000,
    );
    bool at(DateTime t) =>
        publicAdviceShown(later, checked: true, now: null, time: t);
    // «Позже»: hidden for 3 days, then back while the key is not changed.
    expect(at(t0), isFalse);
    expect(at(t0.add(const Duration(days: 2, hours: 23))), isFalse);
    expect(at(t0.add(const Duration(days: 3))), isTrue);
    expect(
      publicAdviceShown(
        later,
        checked: true,
        now: null,
        time: t0.add(const Duration(days: 4)),
        keyVersion: 4,
      ),
      isFalse,
    );
    // The old «Закрыть» mark is not read: the advice comes back.
    final old = ProfileRecord.fromJson({
      ...seen.toJson(),
      'public_notice_closed': true,
    })!;
    expect(old.publicLaterAt, isNull);
  });

  test('SYNC-13-b: channelNoticeOf by priority', () {
    expect(channelNoticeOf(ChannelProblem.values), ChannelNotice.public);
    expect(channelNoticeOf(const []), isNull);
    expect(channelNoticeOf(const [ChannelProblem.cannotPin]), isNull);
    expect(channelNoticeOf(const [ChannelProblem.notChannel]), isNull);
    expect(
      channelNoticeOf(const [
        ChannelProblem.cannotPost,
        ChannelProblem.protectedContent,
      ]),
      ChannelNotice.protectedContent,
    );
  });
}
