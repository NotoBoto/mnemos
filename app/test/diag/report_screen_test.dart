// «Сообщить об ошибке» and the offer after a crash (requirements 8.6,
// 8.7): the ways in, the whole report on the screen, the steps, copying
// and saving, the link, the offer and its setting, accessibility.

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/diag/app_diag.dart';
import 'package:mnemos/src/diag/crash_capture.dart';
import 'package:mnemos/src/diag/crash_intake.dart';
import 'package:mnemos/src/diag/diag_providers.dart';
import 'package:mnemos/src/diag/report.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../support.dart';

ProviderContainer _container(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(MnemosApp)));

Future<void> _open(WidgetTester tester) async {
  _container(tester).read(routerProvider).go('/more/report');
  await tester.pumpAndSettle();
}

/// The text the clipboard was given.
List<String> _watchClipboard(WidgetTester tester) {
  final copied = <String>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map)['text'] as String);
      }
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
  return copied;
}

AppDiag _diagWithEntries() => AppDiag(
  echo: false,
  nowMs: () => DateTime.utc(2026, 12, 20, 10).millisecondsSinceEpoch,
)..line('profile open refused: SessionLost');

/// Everything the report list shows, in order (scrolled through).
Future<String> _shownReport(WidgetTester tester) async {
  final list = find.byKey(const ValueKey('report-list'));
  final seen = <String>[];
  for (var i = 0; i < 50; i++) {
    for (final e
        in find.descendant(of: list, matching: find.byType(Text)).evaluate()) {
      final t = (e.widget as Text).data;
      if (t != null && !seen.contains(t)) seen.add(t);
    }
    final pos = tester
        .state<ScrollableState>(
          find.descendant(of: list, matching: find.byType(Scrollable)).first,
        )
        .position;
    if (pos.pixels >= pos.maxScrollExtent) break;
    pos.jumpTo((pos.pixels + 300).clamp(0, pos.maxScrollExtent));
    await tester.pump();
  }
  return seen.join('\n');
}

void main() {
  testWidgets('the OS line: Android answers after the first frame, the '
      'header follows and the typed steps stay', (tester) async {
    final answer = Completer<AndroidVersion?>();
    await pumpApp(
      tester,
      fakeReport: false,
      overrides: [
        appDiagProvider.overrideWithValue(_diagWithEntries()),
        tdlibVersionProvider.overrideWithValue('1.8.71 (b04fce4)'),
        hostOsProvider.overrideWithValue((name: 'android', version: 'BP2A.1')),
        androidVersionProvider.overrideWith((ref) => answer.future),
      ],
    );
    await _open(tester);
    expect(
      await _shownReport(tester),
      contains('OS: Android (version unknown), build BP2A.1\n'),
    );
    await tester.enterText(find.byType(TextField), 'Pressed Back');
    await tester.pump();

    answer.complete(const AndroidVersion(release: '16', sdk: 36));
    await tester.pumpAndSettle();
    final shown = await _shownReport(tester);
    expect(shown, contains('OS: Android 16 (SDK 36), build BP2A.1\n'));
    expect(shown, isNot(contains('unknown')));
    expect(shown, contains('Pressed Back'));
    expect(shown, contains('profile open refused'));
  });

  test('the report info: this host is not Android, so the channel is not '
      'asked and the line is the host\'s own', () async {
    final c = ProviderContainer(
      overrides: [tdlibVersionProvider.overrideWithValue(null)],
    );
    addTearDown(c.dispose);
    expect(await c.read(androidVersionProvider.future), isNull);
    final os = c.read(reportInfoProvider).os;
    expect(
      os,
      describeOs(Platform.operatingSystem, Platform.operatingSystemVersion),
    );
    expect(os, isNot(contains('"')));
  });

  testWidgets('«О программе» opens the report: the note, the versions and '
      'every log entry are on the screen', (tester) async {
    await pumpApp(
      tester,
      overrides: [appDiagProvider.overrideWithValue(_diagWithEntries())],
    );
    await tester.tap(find.text('Ещё'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('О\u00a0программе'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('about-report')));
    await tester.pumpAndSettle();

    expect(find.byType(BugReportScreen), findsOneWidget);
    expect(find.textContaining('Mnemos ничего не отправляет сам'), findsOne);
    final shown = await _shownReport(tester);
    expect(shown, contains('App: 0.0.1'));
    expect(shown, contains('TDLib: 1.8.71 (b04fce4)'));
    expect(shown, contains('OS: Android 16 (SDK 36)'));
    expect(shown, contains('Platform: android_arm64'));
    expect(shown, contains('Steps:\n(not described)'));
    expect(
      shown,
      contains(
        '2026-12-20T10:00:00.000Z info profile open refused: '
        'SessionLost',
      ),
    );
  });

  testWidgets('the setting «Сообщить об ошибке» opens the report', (
    tester,
  ) async {
    await pumpApp(tester);
    _container(tester).read(routerProvider).go('/more/settings/diagnostics');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('setting-report_bug')));
    await tester.pumpAndSettle();
    expect(find.byType(BugReportScreen), findsOneWidget);
  });

  testWidgets('the steps appear in the report as typed; «Скопировать '
      'текст» copies exactly what is shown; the steps are not logged', (
    tester,
  ) async {
    final diag = _diagWithEntries();
    final copied = _watchClipboard(tester);
    await pumpApp(tester, overrides: [appDiagProvider.overrideWithValue(diag)]);
    await _open(tester);
    await tester.enterText(
      find.byKey(const ValueKey('report-steps')),
      'Открыл «Файлы», нажал «Назад»',
    );
    await tester.pumpAndSettle();
    final shown = await _shownReport(tester);
    expect(shown, contains('Steps:\nОткрыл «Файлы», нажал «Назад»'));

    await tester.tap(find.byKey(const ValueKey('report-copy')));
    await tester.pumpAndSettle();
    expect(find.text('Отчёт скопирован'), findsOneWidget);
    expect(copied.single, contains('Steps:\nОткрыл «Файлы», нажал «Назад»\n'));
    expect(copied.single, contains('profile open refused: SessionLost'));
    // What was shown is what was copied.
    for (final line in copied.single.trim().split('\n')) {
      expect(shown, contains(line));
    }
    expect(diag.entries().length, 1);
  });

  testWidgets('«Сохранить файл» hands over the whole report and says how '
      'it ended; a cancelled dialog says nothing', (tester) async {
    final saved = <String>[];
    var outcome = ReportSaved.saved;
    await pumpApp(
      tester,
      overrides: [
        appDiagProvider.overrideWithValue(_diagWithEntries()),
        reportSaverProvider.overrideWithValue((text) async {
          saved.add(text);
          return outcome;
        }),
      ],
    );
    await _open(tester);
    await tester.tap(find.byKey(const ValueKey('report-save')));
    await tester.pumpAndSettle();
    expect(find.text('Отчёт сохранён'), findsOneWidget);
    expect(saved.single, startsWith('Mnemos bug report\nApp: 0.0.1\n'));
    expect(saved.single, contains('profile open refused: SessionLost'));

    outcome = ReportSaved.failed;
    await tester.tap(find.byKey(const ValueKey('report-save')));
    await tester.pumpAndSettle();
    expect(find.text('Не удалось сохранить отчёт'), findsOneWidget);

    outcome = ReportSaved.cancelled;
    await tester.tap(find.byKey(const ValueKey('report-save')));
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
  });

  test('a PC writes the report where the save dialog said; a place that '
      'cannot be written is «не удалось»', () async {
    final tmp = Directory.systemTemp.createTempSync('mnemos-report-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final sep = Platform.pathSeparator;
    final path = '${tmp.path}${sep}mnemos-report.txt';
    expect(
      await writeReportFile(path, 'Mnemos bug report\n'),
      ReportSaved.saved,
    );
    expect(File(path).readAsStringSync(), 'Mnemos bug report\n');
    expect(
      await writeReportFile('${tmp.path}${sep}no-such-folder${sep}r.txt', 'x'),
      ReportSaved.failed,
    );
  });

  testWidgets('Android saves through the native document picker', (
    tester,
  ) async {
    final calls = <MethodCall>[];
    var answer = 'saved';
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      CrashIntake.diagChannel,
      (call) async {
        calls.add(call);
        return answer;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        CrashIntake.diagChannel,
        null,
      ),
    );
    await pumpApp(tester);
    await _open(tester);
    await tester.tap(find.byKey(const ValueKey('report-save')));
    await tester.pumpAndSettle();
    expect(find.text('Отчёт сохранён'), findsOneWidget);
    expect(calls.single.method, 'saveText');
    expect((calls.single.arguments as Map)['name'], 'mnemos-report.txt');
    expect(
      (calls.single.arguments as Map)['text'],
      startsWith('Mnemos bug report\n'),
    );
    answer = 'failed';
    await tester.tap(find.byKey(const ValueKey('report-save')));
    await tester.pumpAndSettle();
    expect(find.text('Не удалось сохранить отчёт'), findsOneWidget);
  });

  testWidgets('the link opens the issues page; when it cannot, the link '
      'is copied and the user is told', (tester) async {
    final copied = _watchClipboard(tester);
    var opens = 0;
    var canOpen = true;
    await pumpApp(
      tester,
      overrides: [
        issuesOpenerProvider.overrideWithValue(() async {
          opens++;
          return canOpen;
        }),
      ],
    );
    await _open(tester);
    await tester.tap(find.byKey(const ValueKey('report-issues')));
    await tester.pumpAndSettle();
    expect(opens, 1);
    expect(copied, isEmpty);
    expect(find.byType(SnackBar), findsNothing);

    canOpen = false;
    await tester.tap(find.byKey(const ValueKey('report-issues')));
    await tester.pumpAndSettle();
    expect(copied.single, 'https://github.com/NotoBoto/mnemos/issues');
    expect(
      find.text('Не удалось открыть страницу\u00a0— ссылка скопирована'),
      findsOneWidget,
    );
  });

  group('the offer after a crash', () {
    const text =
        'В\u00a0прошлый раз в\u00a0Mnemos произошла ошибка. '
        'Посмотреть отчёт?';

    /// A run with an unhandled error, then the next start's intake: the
    /// way `main` goes.
    Future<bool> crashedLastRun() async {
      final tmp = Directory.systemTemp.createTempSync('mnemos-offer-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final dir = '${tmp.path}${Platform.pathSeparator}diag';
      CrashCapture(AppDiag(echo: false))
        ..dir = dir
        ..record(CrashSource.platform, StateError('x'), StackTrace.current);
      return CrashIntake(
        dir: dir,
        diag: AppDiag(echo: false),
        android: false,
        windows: false,
      ).run();
    }

    testWidgets('a crash of the last run: the offer at this start; «Не '
        'сейчас» takes it away', (tester) async {
      final crashed = (await tester.runAsync(crashedLastRun))!;
      expect(crashed, isTrue);
      await pumpApp(tester);
      expect(find.text(text), findsNothing);
      _container(tester).read(crashOfferProvider.notifier).found();
      await tester.pumpAndSettle();
      expect(find.text(text), findsOneWidget);
      // Not a dialog: the screen under it works.
      expect(find.byType(AlertDialog), findsNothing);
      await tester.tap(find.byKey(const ValueKey('crash-offer-later')));
      await tester.pumpAndSettle();
      expect(find.text(text), findsNothing);
      // Not offered again on other screens of this run.
      await tester.tap(find.text('Ещё'));
      await tester.pumpAndSettle();
      expect(find.text(text), findsNothing);
    });

    testWidgets('«Посмотреть отчёт» opens the report, and the offer is '
        'gone there and after', (tester) async {
      await pumpApp(tester);
      _container(tester).read(crashOfferProvider.notifier).found();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('crash-offer-view')));
      await tester.pumpAndSettle();
      expect(find.byType(BugReportScreen), findsOneWidget);
      expect(find.text(text), findsNothing);
      _container(tester).read(routerProvider).go('/files');
      await tester.pumpAndSettle();
      expect(find.text(text), findsNothing);
    });

    testWidgets('«Предлагать отчёт после сбоя» off: nothing is offered; '
        'turned off while offered: the offer goes', (tester) async {
      final store = await newStore(platform: UiPlatform.android);
      await store.set('offer_report_after_crash', false);
      await pumpApp(tester, store: store);
      _container(tester).read(crashOfferProvider.notifier).found();
      await tester.pumpAndSettle();
      expect(find.text(text), findsNothing);

      await store.set('offer_report_after_crash', true);
      await tester.pumpAndSettle();
      expect(find.text(text), findsOneWidget);
      await store.set('offer_report_after_crash', false);
      await tester.pumpAndSettle();
      expect(find.text(text), findsNothing);
    });

    testWidgets('no run before this one crashed: no offer', (tester) async {
      final crashed = (await tester.runAsync(() async {
        final tmp = Directory.systemTemp.createTempSync('mnemos-offer-');
        addTearDown(() => tmp.deleteSync(recursive: true));
        return CrashIntake(
          dir: tmp.path,
          diag: AppDiag(echo: false),
          android: false,
          windows: false,
        ).run();
      }))!;
      expect(crashed, isFalse);
      await pumpApp(tester);
      expect(find.text(text), findsNothing);
    });
  });

  group('accessibility (requirements 8.7)', () {
    List<Override> overrides() => [
      appDiagProvider.overrideWithValue(
        _diagWithEntries()..event(DiagLevel.error, 'dart error', {
          'type': const SafeText('StateError'),
          'stack': const SafeText('#0 a (package:mnemos/a.dart:1)\n#1 b'),
        }),
      ),
    ];

    for (final dark in [false, true]) {
      for (final offer in [false, true]) {
        final what = offer ? 'the offer after a crash' : 'the report';
        testWidgets('guidelines: $what (${dark ? 'dark' : 'light'})', (
          tester,
        ) async {
          final store = await newStore(platform: UiPlatform.android);
          await store.set('theme_mode', dark ? 'dark' : 'light');
          final handle = tester.ensureSemantics();
          await pumpApp(tester, store: store, overrides: overrides());
          if (offer) {
            _container(tester).read(crashOfferProvider.notifier).found();
            await tester.pumpAndSettle();
            expect(find.byType(CrashOfferBanner), findsOneWidget);
          } else {
            await _open(tester);
            expect(find.byType(BugReportScreen), findsOneWidget);
          }
          await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
          await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
          await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
          await expectLater(tester, meetsGuideline(textContrastGuideline));
          handle.dispose();
        });
      }
    }

    for (final (name, size, platform) in [
      ('phone', phone, UiPlatform.android),
      ('phone, landscape', const Size(800, 360), UiPlatform.android),
      ('PC', desktop, UiPlatform.windows),
    ]) {
      testWidgets('font 200% without overflow: the report and the offer '
          '($name)', (tester) async {
        tester.platformDispatcher.textScaleFactorTestValue = 2;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await pumpApp(
          tester,
          size: size,
          platform: platform,
          overrides: overrides(),
        );
        _container(tester).read(crashOfferProvider.notifier).found();
        await tester.pumpAndSettle();
        expect(find.byType(CrashOfferBanner), findsOneWidget);
        expect(tester.takeException(), isNull);
        await _open(tester);
        expect(find.byType(BugReportScreen), findsOneWidget);
        await tester.enterText(
          find.byKey(const ValueKey('report-steps')),
          'Шаг первый\nШаг второй\nШаг третий\nШаг четвёртый',
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('keyboard: Tab goes from the link to the steps and on to '
        'the buttons; Enter presses the focused one', (tester) async {
      final copied = _watchClipboard(tester);
      await pumpApp(
        tester,
        size: desktop,
        platform: UiPlatform.windows,
        overrides: [
          ...overrides(),
          reportSaverProvider.overrideWithValue(
            (_) async => ReportSaved.cancelled,
          ),
        ],
      );
      await _open(tester);
      final order = <String>[];
      for (var i = 0; i < 40; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        final ctx = FocusManager.instance.primaryFocus?.context;
        if (ctx == null) continue;
        for (final key in [
          'report-issues',
          'report-steps',
          'report-copy',
          'report-save',
        ]) {
          final f = find.byKey(ValueKey(key));
          final inside = find
              .descendant(
                of: f,
                matching: find.byElementPredicate((e) => e == ctx),
              )
              .evaluate()
              .isNotEmpty;
          if (inside && (order.isEmpty || order.last != key)) order.add(key);
        }
        if (order.contains('report-copy')) break;
      }
      final iIssues = order.indexOf('report-issues');
      expect(iIssues, isNot(-1), reason: '$order');
      expect(order.sublist(iIssues), [
        'report-issues',
        'report-steps',
        'report-save',
        'report-copy',
      ]);
      // «Скопировать текст» has the focus: pressed from the keyboard.
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(copied.length, 1);
    });
  });
}
