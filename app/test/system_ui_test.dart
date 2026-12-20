// The app and the system's drawing (requirements 8.2; the user's check of
// 19.12.2026): side insets in landscape, the navigation bar's colours.

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/system_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

void main() {
  testWidgets('landscape: nothing goes under the navigation bar or a '
      'cut-out at a side', (tester) async {
    final key = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(800, 400),
            padding: EdgeInsets.only(left: 32, right: 48, top: 24),
          ),
          child: SystemBars(child: SizedBox.expand(key: key)),
        ),
      ),
    );
    final box = tester.getRect(find.byKey(key));
    expect(box.left, 32);
    expect(box.right, 800 - 48);
    // The top inset stays for the app bar to take.
    expect(box.top, 0);
  });

  testWidgets('the navigation bar in the app theme, without the grey scrim', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(brightness: Brightness.dark),
        home: const SystemBars(child: SizedBox.expand()),
      ),
    );
    final region = tester.widget<AnnotatedRegion<SystemUiOverlayStyle>>(
      find.byType(AnnotatedRegion<SystemUiOverlayStyle>).first,
    );
    final scheme = ThemeData(brightness: Brightness.dark).colorScheme;
    expect(region.value.systemNavigationBarColor, scheme.surfaceContainer);
    expect(region.value.systemNavigationBarIconBrightness, Brightness.light);
    expect(region.value.systemNavigationBarContrastEnforced, isFalse);
  });

  group('requirements 8.2, «Положение экрана»', () {
    test('a phone is a short side under 600 dp; a tablet, a PC or an '
        'unknown size is not', () {
      expect(isHandset(UiPlatform.android, const Size(411, 891)), isTrue);
      expect(isHandset(UiPlatform.ios, const Size(390, 844)), isTrue);
      expect(isHandset(UiPlatform.android, const Size(800, 1280)), isFalse);
      expect(isHandset(UiPlatform.android, const Size(600, 960)), isFalse);
      expect(isHandset(UiPlatform.windows, const Size(400, 800)), isFalse);
      expect(isHandset(UiPlatform.android, Size.zero), isFalse);
    });

    test('«Поворот экрана» is only on a phone, off by default, in '
        '«Интерфейс и навигация»', () {
      SettingsStore store({required UiPlatform p, required bool handset}) =>
          SettingsStore(MemorySettingsFile(), platform: p, handset: handset);
      bool shown(SettingsStore s) => visibleSettings(
        s,
        showSoon: false,
      ).any((d) => d.key == 'rotate_screen');
      final phone = store(p: UiPlatform.android, handset: true);
      expect(shown(phone), isTrue);
      expect(phone.value('rotate_screen'), isFalse);
      expect(
        phone.definition('rotate_screen')!.category,
        SettingCategory.interface,
      );
      expect(shown(store(p: UiPlatform.android, handset: false)), isFalse);
      expect(shown(store(p: UiPlatform.windows, handset: false)), isFalse);
    });

    test(
      'a phone is held upright until the setting is on; a tablet never',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        final sent = <Object?>[];
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(SystemChannels.platform, (c) async {
          if (c.method == 'SystemChrome.setPreferredOrientations') {
            sent.add(c.arguments);
          }
          return null;
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(SystemChannels.platform, null);
          ScreenRotation.reset();
        });
        ScreenRotation.reset();
        final phone = SettingsStore(
          MemorySettingsFile(),
          platform: UiPlatform.android,
          handset: true,
        );
        ScreenRotation.follow(phone);
        await Future<void>.delayed(Duration.zero);
        expect(sent, [
          ['DeviceOrientation.portraitUp'],
        ]);
        await phone.set('rotate_screen', true);
        await Future<void>.delayed(Duration.zero);
        expect(sent.last, isEmpty);
        // Another setting: nothing sent again.
        await phone.set('animations', false);
        await Future<void>.delayed(Duration.zero);
        expect(sent, hasLength(2));
        await phone.set('rotate_screen', false);
        await Future<void>.delayed(Duration.zero);
        expect(sent.last, ['DeviceOrientation.portraitUp']);
        final tablet = SettingsStore(
          MemorySettingsFile(),
          platform: UiPlatform.android,
        );
        expect(ScreenRotation.of(tablet), isEmpty);
      },
    );
  });
}
