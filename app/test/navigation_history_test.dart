// Side mouse buttons go back and forward through the app's history, like
// in a browser (requirements 8.3; owner's decision 15.12.2026), and the
// setting «Боковые кнопки мыши» turns them off.
import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'support.dart';

GoRouter _router(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(MnemosApp)))
        .read(routerProvider);

String _at(WidgetTester tester) =>
    _router(tester).routerDelegate.currentConfiguration.uri.toString();

Future<void> _go(WidgetTester tester, String location) async {
  _router(tester).go(location);
  await tester.pumpAndSettle();
}

Future<void> _mouse(WidgetTester tester, int buttons) async {
  final g = await tester.createGesture(
    kind: PointerDeviceKind.mouse,
    buttons: buttons,
  );
  await g.down(tester.getCenter(find.byType(Scaffold).first));
  await g.up();
  await g.removePointer();
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('XButton1 goes back, XButton2 goes forward', (tester) async {
    await pumpApp(tester, size: desktop, platform: UiPlatform.windows);
    expect(_at(tester), '/photos');
    await _go(tester, '/files');
    await _go(tester, '/more/settings');
    await _go(tester, '/more/about');

    await _mouse(tester, kBackMouseButton);
    expect(_at(tester), '/more/settings');
    await _mouse(tester, kBackMouseButton);
    expect(_at(tester), '/files');
    await _mouse(tester, kForwardMouseButton);
    expect(_at(tester), '/more/settings');
    await _mouse(tester, kForwardMouseButton);
    expect(_at(tester), '/more/about');
    // Nothing further: stays.
    await _mouse(tester, kForwardMouseButton);
    expect(_at(tester), '/more/about');
  });

  testWidgets('a new place after «back» drops «forward»', (tester) async {
    await pumpApp(tester, size: desktop, platform: UiPlatform.windows);
    await _go(tester, '/files');
    await _go(tester, '/more/settings');
    await _mouse(tester, kBackMouseButton);
    expect(_at(tester), '/files');
    await _go(tester, '/shared');
    await _mouse(tester, kForwardMouseButton);
    expect(_at(tester), '/shared');
    await _mouse(tester, kBackMouseButton);
    expect(_at(tester), '/files');
    await _mouse(tester, kBackMouseButton);
    expect(_at(tester), '/photos');
    // At the start: back does nothing.
    await _mouse(tester, kBackMouseButton);
    expect(_at(tester), '/photos');
  });

  testWidgets('navigation through the side panel is recorded too', (
    tester,
  ) async {
    await pumpApp(tester, size: desktop, platform: UiPlatform.windows);
    await tester.tap(find.byKey(const ValueKey('side-files')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('side-settings')));
    await tester.pumpAndSettle();
    expect(_at(tester), '/more/settings');
    await _mouse(tester, kBackMouseButton);
    expect(_at(tester), '/files');
  });

  testWidgets('two quick clicks go two steps back (review: no settle '
      'between them)', (tester) async {
    await pumpApp(tester, size: desktop, platform: UiPlatform.windows);
    await _go(tester, '/files');
    await _go(tester, '/more/settings');
    await _go(tester, '/more/about');
    final at = tester.getCenter(find.byType(Scaffold).first);
    for (var i = 0; i < 2; i++) {
      final g = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kBackMouseButton,
      );
      await g.down(at);
      await g.up();
      await g.removePointer();
    }
    await tester.pumpAndSettle();
    expect(_at(tester), '/files');
    await _mouse(tester, kForwardMouseButton);
    expect(_at(tester), '/more/settings');
    await _mouse(tester, kForwardMouseButton);
    expect(_at(tester), '/more/about');
  });

  testWidgets('«back» closes an open dialog instead of navigating under '
      'it; «forward» does nothing while it is open', (tester) async {
    await pumpApp(tester, size: desktop, platform: UiPlatform.windows);
    await _go(tester, '/files');
    await _go(tester, '/more/about');
    final ctx = tester.element(find.byType(Scaffold).last);
    unawaited(
      showDialog<void>(
        context: ctx,
        builder: (_) => const AlertDialog(content: Text('dlg')),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('dlg'), findsOneWidget);
    await _mouse(tester, kForwardMouseButton);
    expect(find.text('dlg'), findsOneWidget);
    await _mouse(tester, kBackMouseButton);
    expect(find.text('dlg'), findsNothing);
    expect(_at(tester), '/more/about');
    await _mouse(tester, kBackMouseButton);
    expect(_at(tester), '/files');
  });

  testWidgets('the main button and touches do not navigate', (tester) async {
    await pumpApp(tester, size: desktop, platform: UiPlatform.windows);
    await _go(tester, '/files');
    await _mouse(tester, kPrimaryMouseButton);
    await _mouse(tester, kSecondaryMouseButton);
    expect(_at(tester), '/files');
  });

  testWidgets('the setting turns the buttons off', (tester) async {
    final store = await newStore();
    await store.set('mouse_back_forward', false);
    await pumpApp(
      tester,
      size: desktop,
      platform: UiPlatform.windows,
      store: store,
    );
    await _go(tester, '/files');
    await _mouse(tester, kBackMouseButton);
    expect(_at(tester), '/files');
    // On again: works at once, with the history kept.
    await store.set('mouse_back_forward', true);
    await tester.pumpAndSettle();
    await _mouse(tester, kBackMouseButton);
    expect(_at(tester), '/photos');
  });

  testWidgets('the setting is on by default and only on a PC', (tester) async {
    final d = settingsRegistry.firstWhere((d) => d.key == 'mouse_back_forward');
    expect(d.defaultValue, isTrue);
    expect(d.category, SettingCategory.interface);
    expect(d.availableOn(UiPlatform.windows), isTrue);
    expect(d.availableOn(UiPlatform.android), isFalse);
    // A phone with a mouse: Android sends its own «back»; the app does not
    // add a second one.
    await pumpApp(tester, platform: UiPlatform.android);
    await _go(tester, '/files');
    await _mouse(tester, kBackMouseButton);
    expect(_at(tester), '/files');
  });

  testWidgets('the history keeps the last 100 places', (tester) async {
    await pumpApp(tester, size: desktop, platform: UiPlatform.windows);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(MnemosApp)),
    );
    final h = container.read(navigationHistoryProvider);
    const places = ['/files', '/shared', '/transfers', '/photos'];
    for (var i = 0; i < 120; i++) {
      await _go(tester, places[i % places.length]);
    }
    var steps = 0;
    while (h.back()) {
      steps++;
      await tester.pumpAndSettle();
    }
    expect(steps, 100);
  });

  group('system «Back» on a phone (live phone: it closed the app)', () {
    Future<void> tapText(WidgetTester tester, String text) async {
      await tester.tap(find.text(text).last);
      await tester.pumpAndSettle();
    }

    /// What the framework last told Android: true — it handles «Back»
    /// itself (Android 14+ predictive back asks this, not popRoute).
    late List<bool> handlesBack;
    setUp(() => handlesBack = []);

    void watchBack(WidgetTester tester) {
      // The framework tells the engine only while the app is running.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'SystemNavigator.setFrameworkHandlesBack') {
            handlesBack.add(call.arguments as bool);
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
    }

    Future<bool> systemBack(WidgetTester tester) async {
      final handled = await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      return handled;
    }

    testWidgets('«Ещё» → «Настройки» → a category: Back returns step by '
        'step to «Ещё», then the system decides', (tester) async {
      watchBack(tester);
      await pumpApp(tester);
      final l = await MnemosL10n.delegate.load(const Locale('ru'));
      await tapText(tester, l.navMore);
      expect(_at(tester), '/more');
      await tapText(tester, l.navSettings);
      expect(_at(tester), '/more/settings');
      expect(handlesBack.last, isTrue, reason: 'a page to go back to');
      expect(find.byType(BackButton), findsOneWidget);
      await tester.tap(find.byType(ListTile).first);
      await tester.pumpAndSettle();
      expect(_at(tester), startsWith('/more/settings/'));

      expect(await systemBack(tester), isTrue);
      expect(_at(tester), '/more/settings');
      expect(await systemBack(tester), isTrue);
      expect(_at(tester), '/more');
      expect(handlesBack.last, isFalse, reason: 'the root of «Ещё»');
      expect(await systemBack(tester), isFalse);
    });

    testWidgets('«Ещё» → «О программе»: Back returns to «Ещё»', (tester) async {
      watchBack(tester);
      await pumpApp(tester);
      final l = await MnemosL10n.delegate.load(const Locale('ru'));
      await tapText(tester, l.navMore);
      await tapText(tester, l.navAbout);
      expect(_at(tester), '/more/about');
      expect(handlesBack.last, isTrue);
      expect(await systemBack(tester), isTrue);
      expect(_at(tester), '/more');
    });

    testWidgets('the mouse «back» on a PC goes the same way', (tester) async {
      await pumpApp(tester, size: desktop, platform: UiPlatform.windows);
      await _go(tester, '/more');
      await _go(tester, '/more/settings');
      await _go(tester, '/more/about');
      await _mouse(tester, kBackMouseButton);
      expect(_at(tester), '/more/settings');
      await _mouse(tester, kBackMouseButton);
      expect(_at(tester), '/more');
    });
  });

  testWidgets('a place apart (the wizard) forgets the history on the way '
      'in and out', (tester) async {
    await pumpApp(tester, size: desktop, platform: UiPlatform.windows);
    final history = ProviderScope.containerOf(
      tester.element(find.byType(MnemosApp)),
    ).read(navigationHistoryProvider);
    await _go(tester, '/files');
    expect(history.canGoBack, isTrue);
    await _go(tester, '/welcome');
    expect(history.canGoBack, isFalse);
    await _go(tester, '/photos');
    expect(history.canGoBack, isFalse, reason: 'not back into the wizard');
    await _go(tester, '/files');
    await _mouse(tester, kBackMouseButton);
    expect(_at(tester), '/photos');
  });
}
