// Account restrictions in the interface (SYNC-13-c; requirements 3.9):
// the banner and the full message (what happened, what works, what to
// do), and the transfer settings that feed the core.
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/account/account_state.dart';
import 'package:mnemos/src/account/relogin_screen.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/providers.dart';
import 'package:mnemos/src/transfer_settings.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'support.dart';

ProviderContainer _container(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(MnemosApp)));

Future<void> _event(WidgetTester tester, AccountStateChanged e) async {
  _container(tester).read(accountNoticesProvider.notifier).onEvent(e);
  await tester.pumpAndSettle();
}

void main() {
  group('transfer settings → core policy (requirements 3.9, section 9)', () {
    test('defaults: 2 transfers, no speed limit, 6 h recheck', () async {
      final s = await newStore();
      final p = transferPolicyOf(s);
      expect(p.parallel, 2);
      expect(p.gentle, isFalse);
      expect(p.networkRetries, 5);
      expect(p.uploadBytesPerSecond, 0);
      expect(p.downloadBytesPerSecond, 0);
      expect(restrictionRecheckOf(s), const Duration(hours: 6));
    });

    test('values from the settings; the ceiling is 4', () async {
      final s = await newStore();
      await s.set('parallel_transfers', 4);
      await s.set('upload_speed_limit', 1);
      await s.set('download_speed_limit', 10);
      await s.set('retries', 10);
      await s.set('restriction_recheck_hours', 24);
      final p = transferPolicyOf(s);
      expect(p.parallel, 4);
      expect(p.uploadBytesPerSecond, 125000);
      expect(p.downloadBytesPerSecond, 1250000);
      expect(p.networkRetries, 10);
      expect(restrictionRecheckOf(s), const Duration(hours: 24));
      await s.set('caution_mode', 'gentle');
      expect(transferPolicyOf(s).parallel, 1);
      // Out-of-range values read as the default (the registry refuses
      // them); the core caps parallelism anyway.
      final bad = await newStore(
        data: {
          'device': {'parallel_transfers': 9, 'restriction_recheck_hours': 7},
        },
      );
      expect(transferPolicyOf(bad).parallel, 2);
      expect(restrictionRecheckOf(bad), const Duration(hours: 6));
      expect(const TransferPolicy(maxParallel: 9).parallel, 4);
    });

    test('restriction_recheck_hours: 3/6/12/24 in «Передача и сеть»', () {
      final d = settingsRegistry.firstWhere(
        (d) => d.key == 'restriction_recheck_hours',
      );
      expect(d.category, SettingCategory.transfer);
      expect(d.options, [3, 6, 12, 24]);
      expect(d.defaultValue, 6);
    });
  });

  testWidgets('a restriction shows a banner; «Подробнее» tells what '
      'happened, what works and what to do; the lift removes it', (
    tester,
  ) async {
    await pumpApp(tester);
    expect(find.byKey(const ValueKey('account-details')), findsNothing);
    await _event(tester, const AccountStateChanged('p', AccountStatus.spam));
    expect(find.text('Telegram ограничил аккаунт'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('account-details')));
    await tester.pumpAndSettle();
    expect(find.textContaining('@SpamBot'), findsWidgets);
    expect(find.textContaining('Раз в\u00a06\u00a0часов'), findsOneWidget);
    expect(find.text('Что работает'), findsOneWidget);
    expect(find.text('Что делать'), findsOneWidget);

    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );
    await tester.ensureVisible(find.byKey(const ValueKey('account-copy-link')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('account-copy-link')));
    await tester.pumpAndSettle();
    expect(copied, spamBotLink);
    await tester.tap(find.text('Закрыть').last);
    await tester.pumpAndSettle();

    await _event(tester, const AccountStateChanged('p', AccountStatus.ok));
    expect(find.byKey(const ValueKey('account-details')), findsNothing);
  });

  testWidgets('requirements 8.4: «Сеанс завершён» has «Войти снова» right '
      'in «Подробнее»; it opens the login of that profile; other notices '
      'have none', (tester) async {
    await pumpApp(tester);
    await _event(tester, const AccountStateChanged('p', AccountStatus.spam));
    await tester.tap(find.byKey(const ValueKey('account-details')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('account-relogin')), findsNothing);
    await tester.tap(find.text('Закрыть').last);
    await tester.pumpAndSettle();
    await _event(
      tester,
      const AccountStateChanged('p', AccountStatus.sessionEnded),
    );
    await tester.tap(find.byKey(const ValueKey('account-details')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('account-relogin')));
    await tester.pumpAndSettle();
    expect(find.text('Войти снова'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('account-relogin')));
    await tester.pumpAndSettle();
    // The dialog closed; the login screen of the profile is open (this
    // build has no Telegram keys, so it says the profile is not here).
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(ReloginScreen), findsOneWidget);
    expect(
      tester.widget<ReloginScreen>(find.byType(ReloginScreen)).profile,
      'p',
    );
  });

  testWidgets('a freeze offers the appeal link Telegram gave', (tester) async {
    await pumpApp(tester, size: desktop, platform: UiPlatform.windows);
    await _event(
      tester,
      const AccountStateChanged(
        'p',
        AccountStatus.frozen,
        appealLink: 'https://t.me/spambot?start=appeal',
      ),
    );
    expect(find.text('Telegram заморозил аккаунт'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('account-details')));
    await tester.pumpAndSettle();
    expect(find.text('Скопировать ссылку на апелляцию'), findsOneWidget);
  });

  group('links open outside the app (owner\'s decision 15.12.2026)', () {
    String? copied;
    void watchClipboard(WidgetTester tester) {
      copied = null;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
          }
          return null;
        },
      );
    }

    Future<void> openDetails(WidgetTester tester, AccountStateChanged e) async {
      await _event(tester, e);
      await tester.tap(find.byKey(const ValueKey('account-details')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('account-open-link')),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('«Открыть @SpamBot» opens the bot; copying stays', (
      tester,
    ) async {
      final opened = <String>[];
      await pumpApp(
        tester,
        openLink: (u) async {
          opened.add(u);
          return true;
        },
      );
      watchClipboard(tester);
      await openDetails(
        tester,
        const AccountStateChanged('p', AccountStatus.spam),
      );
      expect(find.text('Открыть @SpamBot'), findsOneWidget);
      expect(find.byKey(const ValueKey('account-copy-link')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('account-open-link')));
      await tester.pumpAndSettle();
      expect(opened, [spamBotLink]);
      expect(copied, isNull);
    });

    testWidgets('«Подать апелляцию» opens the link Telegram gave', (
      tester,
    ) async {
      final opened = <String>[];
      await pumpApp(
        tester,
        openLink: (u) async {
          opened.add(u);
          return true;
        },
      );
      await openDetails(
        tester,
        const AccountStateChanged(
          'p',
          AccountStatus.frozen,
          appealLink: 'https://t.me/spambot?start=appeal',
        ),
      );
      await tester.tap(find.text('Подать апелляцию'));
      await tester.pumpAndSettle();
      expect(opened, ['https://t.me/spambot?start=appeal']);
    });

    testWidgets('a link that does not open is copied, with a message', (
      tester,
    ) async {
      await pumpApp(tester, openLink: (_) async => false);
      watchClipboard(tester);
      await openDetails(
        tester,
        const AccountStateChanged('p', AccountStatus.spam),
      );
      await tester.tap(find.byKey(const ValueKey('account-open-link')));
      await tester.pump();
      expect(copied, spamBotLink);
      expect(
        find.text('Не удалось открыть ссылку\u00a0— она скопирована'),
        findsOneWidget,
      );
    });

    testWidgets('an opener that throws counts as «not opened»', (tester) async {
      await pumpApp(tester, openLink: (_) => throw StateError('no plugin'));
      watchClipboard(tester);
      await openDetails(
        tester,
        const AccountStateChanged('p', AccountStatus.spam),
      );
      await tester.tap(find.byKey(const ValueKey('account-open-link')));
      await tester.pump();
      expect(copied, spamBotLink);
    });

    test('only https links are opened', () async {
      for (final bad in [
        'https://evil.example/t.me',
        'https://t.me.evil.example/x',
        'https://nottelegram.org/x',
        'http://t.me/SpamBot',
        'tg://resolve?domain=SpamBot',
        'javascript:alert(1)',
        'file:///etc/passwd',
        'https://',
        'not a link',
      ]) {
        expect(await openExternalLink(bad), isFalse, reason: bad);
      }
      for (final good in ['t.me', 'telegram.org', 'www.telegram.org']) {
        expect(telegramHost(good), isTrue, reason: good);
      }
    });
  });

  testWidgets('with several profiles the banner names the profile '
      '(review of 3d); with one it does not', (tester) async {
    ProfileRecord rec(String id, String name) => ProfileRecord(
      id: id,
      name: name,
      chatId: -100,
      storageId: Uint8List(16),
      deviceId: Uint8List(16),
    );
    await pumpApp(
      tester,
      profiles: MemoryProfilesFile(
        ProfileList.empty.put(rec('p1', 'Личное')).put(rec('p2', 'Работа')),
      ),
    );
    await _event(tester, const AccountStateChanged('p2', AccountStatus.spam));
    expect(find.text('Работа: Telegram ограничил аккаунт'), findsOneWidget);
  });

  testWidgets('every notice has its texts in both languages', (tester) async {
    for (final locale in const [Locale('ru'), Locale('en')]) {
      final l = await MnemosL10n.delegate.load(locale);
      for (final k in AccountNoticeKind.values) {
        final t = AccountNoticeText.of(l, k);
        for (final s in [t.title, t.what, t.works, t.todo]) {
          expect(s.trim(), isNotEmpty, reason: '$locale $k');
        }
      }
    }
  });

  for (final size in [phone, desktop]) {
    testWidgets('font 200%: banner and message without overflow '
        '(${size == phone ? 'phone' : 'PC'})', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final handle = tester.ensureSemantics();
      await pumpApp(
        tester,
        size: size,
        platform: size == phone ? UiPlatform.android : UiPlatform.windows,
      );
      for (final s in [
        AccountStatus.spam,
        AccountStatus.frozen,
        AccountStatus.gone,
        AccountStatus.sessionEnded,
      ]) {
        await _event(tester, AccountStateChanged('p', s));
        await expectLater(tester, meetsGuideline(textContrastGuideline));
        await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
        await tester.tap(find.byKey(const ValueKey('account-details')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: '$s');
        await tester.tap(find.byType(TextButton).last);
        await tester.pumpAndSettle();
      }
      handle.dispose();
    });
  }
}
