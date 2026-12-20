// «О программе → Лицензии» (requirements 9, «Лицензии сторонних
// компонентов»): every native library in the build has its licence text,
// the copies match their sources, the screen shows Mnemos, the libraries,
// the data and the packages, opens the texts and goes back; accessibility.

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/about/about_screen.dart';
import 'package:mnemos/src/about/licenses.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/brand/brand.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../support.dart';

/// The list of the screen on top.
final _scrollable = find
    .descendant(
      of: find.byWidgetPredicate(
        (w) => w is LicensesScreen || w is LicenseTextScreen,
      ),
      matching: find.byType(Scrollable),
    )
    .last;

/// The repository root (tests run in `app/`).
final _root = Directory.current.parent.path;

String _read(String path) =>
    File('$_root/$path').readAsStringSync().replaceAll('\r\n', '\n');

/// Native libraries of the release builds (Android arm64 APK `lib/`, the
/// Windows `Release` folder), without `lib` prefix and extension, as of
/// 20.12.2026. `flutter`/`flutter_windows`, `app` and `dartjni` are covered
/// by Flutter's notices; the rest must be in [nativeLicenses].
const _shippedNative = {'tdjson', 'sodium', 'sqlcipher'};
const _coveredByFlutter = {'flutter', 'flutter_windows', 'app', 'dartjni'};

Future<LicenseCatalog> _catalog(WidgetTester tester) async {
  registerAppLicenses();
  return (await tester.runAsync(LicenseCatalog.load))!;
}

Future<void> _pump(
  WidgetTester tester,
  LicenseCatalog catalog, {
  SettingsStore? store,
}) async {
  await pumpApp(
    tester,
    store: store,
    overrides: [licenseCatalogProvider.overrideWith((ref) async => catalog)],
  );
  await tester.tap(find.text('Ещё'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('О\u00a0программе'));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('about-licenses')));
  await tester.pumpAndSettle();
}

Future<void> _open(WidgetTester tester, String name) async {
  final tile = find.byKey(ValueKey('license-$name'));
  await tester.scrollUntilVisible(tile, 200, scrollable: _scrollable);
  await tester.tap(tile);
  await tester.pumpAndSettle();
}

void main() {
  group('the texts', () {
    test('every native library of the build has a licence text', () {
      final covered = {for (final b in nativeLicenses) ...b.ships.split(' ')};
      expect(covered, containsAll(_shippedNative));
      // TDLib's libraries, where fetched: nothing unknown ships with it.
      final plugin = Directory('$_root/packages/mnemos_tdlib');
      final libs = [
        for (final dir in ['android/src/main/jniLibs/arm64-v8a', 'windows/bin'])
          if (Directory('${plugin.path}/$dir').existsSync())
            ...Directory('${plugin.path}/$dir').listSync().whereType<File>(),
      ];
      for (final f in libs) {
        final name = f.uri.pathSegments.last
            .replaceFirst(RegExp(r'^lib'), '')
            .replaceFirst(RegExp(r'\.(so|dll)$'), '');
        if (name.contains('.')) continue; // not a library
        expect(
          {...covered, ..._coveredByFlutter},
          contains(name),
          reason: '${f.path} has no licence text',
        );
      }
    });

    test('the copies are the texts the builds carry', () {
      expect(_read('app/assets/licenses/Mnemos-GPL-3.0.txt'), _read('LICENSE'));
      // tools/tdlib/package.sh puts these into every TDLib archive.
      expect(
        _read('app/assets/licenses/OpenSSL-Apache-2.0.txt'),
        _read('tools/tdlib/licenses/OpenSSL-3.txt'),
      );
      expect(
        _read('app/assets/licenses/zlib.txt'),
        _read('tools/tdlib/licenses/zlib.txt'),
      );
    });

    test('the Material Icons licence is the one of this Flutter', () {
      // The test runs in <flutter>/bin/cache/artifacts/engine/<host>/.
      var dir = File(Platform.resolvedExecutable).parent;
      while (dir.parent.path != dir.path &&
          !Directory('${dir.path}/material_fonts').existsSync()) {
        dir = dir.parent;
      }
      final src = File('${dir.path}/material_fonts/materialicons_license.txt');
      if (!src.existsSync()) {
        markTestSkipped('no Flutter cache at ${src.path}');
        return;
      }
      expect(
        _read('app/${materialIconsLicense.asset}'),
        src.readAsStringSync().replaceAll('\r\n', '\n'),
      );
    });

    testWidgets('every text is in LicenseRegistry, once, not empty', (
      tester,
    ) async {
      registerAppLicenses();
      registerAppLicenses(); // once
      final all = (await tester.runAsync(LicenseRegistry.licenses.toList))!;
      for (final b in [mnemosLicense, ...nativeLicenses, ...dataLicenses]) {
        final entries = all.where((e) => e.packages.contains(b.name)).toList();
        expect(entries, hasLength(1), reason: b.name);
        final text = entries.single.paragraphs.map((p) => p.text).join('\n');
        expect(text.length, greaterThan(300), reason: b.name);
      }
      expect(dataLicenses, hasLength(thirdPartyDataNotices.length + 2));
      expect(dataLicenses.map((b) => b.name), contains(brandFontPackage));
    });
  });

  group('the screen', () {
    testWidgets('«О программе» opens the list: Mnemos, the libraries, the '
        'data, the packages', (tester) async {
      final catalog = await _catalog(tester);
      await _pump(tester, catalog);

      expect(find.byType(LicensesScreen), findsOneWidget);
      expect(find.text('Лицензия Mnemos: GPL-3.0'), findsOneWidget);
      expect(find.text('Встроенные библиотеки'), findsOneWidget);
      for (final b in nativeLicenses) {
        expect(find.byKey(ValueKey('license-${b.name}')), findsOneWidget);
      }
      expect(catalog.native, hasLength(nativeLicenses.length));
      expect(catalog.data, hasLength(dataLicenses.length));
      // Our own components are not repeated among the packages.
      final ours = {
        mnemosPackage,
        ...nativeLicenses.map((b) => b.name),
        ...dataLicenses.map((b) => b.name),
      };
      expect(catalog.packages.where((g) => ours.contains(g.name)), isEmpty);
      final names = catalog.packages.map((g) => g.name.toLowerCase()).toList();
      expect(names, orderedEquals([...names]..sort()));

      await tester.scrollUntilVisible(
        find.text('Данные и\u00a0шрифты'),
        200,
        scrollable: _scrollable,
      );
      expect(find.text('Данные и\u00a0шрифты'), findsOneWidget);
    });

    testWidgets('a library opens its full text; back returns to the list and '
        'to «О программе»', (tester) async {
      final catalog = await _catalog(tester);
      await _pump(tester, catalog);

      await _open(tester, 'TDLib');
      expect(find.byType(LicenseTextScreen), findsOneWidget);
      expect(
        find.text('Boost Software License - Version 1.0 - August 17th, 2003'),
        findsOneWidget,
      );

      // System «назад» (and the mouse back button, through the router).
      final router = ProviderScope.containerOf(
        tester.element(find.byType(LicenseTextScreen)),
      ).read(routerProvider);
      router.pop();
      await tester.pumpAndSettle();
      expect(find.byType(LicensesScreen), findsOneWidget);
      await _open(tester, 'TDLib');
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.byType(LicensesScreen), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.byType(AboutScreen), findsOneWidget);
    });

    testWidgets('the licence of Mnemos is the full GPL-3.0', (tester) async {
      final catalog = await _catalog(tester);
      await _pump(tester, catalog);

      await _open(tester, mnemosPackage);
      expect(find.text('GNU GENERAL PUBLIC LICENSE'), findsOneWidget);
      await tester.drag(_scrollable, const Offset(0, -2000));
      await tester.pumpAndSettle();
      final pos = tester.state<ScrollableState>(_scrollable).position;
      expect(pos.pixels, greaterThan(1000)); // a long text scrolls
      expect(pos.maxScrollExtent, greaterThan(20000));
      // The whole text, to its last section.
      final text = catalog
          .byName(mnemosPackage)!
          .entries
          .single
          .paragraphs
          .map((p) => p.text)
          .join('\n');
      expect(text, contains('END OF TERMS AND CONDITIONS'));
      expect(text, contains('How to Apply These Terms to Your New Programs'));
    });

    testWidgets('a name with spaces and brackets opens (the logo font)', (
      tester,
    ) async {
      final catalog = await _catalog(tester);
      await _pump(tester, catalog);

      await _open(tester, brandFontPackage);
      expect(find.text(brandFontPackage), findsOneWidget); // the title
      expect(find.textContaining('SIL OPEN FONT LICENSE'), findsWidgets);
    });

    testWidgets('until the texts are read — a note; if they cannot be — an '
        'error, not an empty screen', (tester) async {
      await pumpApp(
        tester,
        overrides: [
          licenseCatalogProvider.overrideWith(
            (ref) => Future<LicenseCatalog>.error(StateError('no NOTICES')),
          ),
        ],
      );
      final router = ProviderScope.containerOf(
        tester.element(find.byType(Scaffold).first),
      ).read(routerProvider);
      router.go('/more/about/licenses');
      await tester.pumpAndSettle();
      expect(find.text('Не удалось прочитать лицензии'), findsOneWidget);
      router.go(licenseRoute('TDLib'));
      await tester.pumpAndSettle();
      expect(find.text('Не удалось прочитать лицензии'), findsOneWidget);
    });

    for (final text in [false, true]) {
      testWidgets('В15, requirements 8.7: font 200% without overflow: '
          '${text ? 'a text' : 'the list'}', (tester) async {
        tester.platformDispatcher.textScaleFactorTestValue = 2;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        final catalog = await _catalog(tester);
        await pumpApp(
          tester,
          overrides: [
            licenseCatalogProvider.overrideWith((ref) async => catalog),
          ],
        );
        ProviderScope.containerOf(tester.element(find.byType(Scaffold).first))
            .read(routerProvider)
            .go('/more/about/licenses');
        await tester.pumpAndSettle();
        expect(find.byType(LicensesScreen), findsOneWidget);
        expect(tester.takeException(), isNull);
        if (text) {
          await _open(tester, 'SQLCipher');
          expect(tester.takeException(), isNull);
        }
      });
    }

    for (final dark in [false, true]) {
      for (final text in [false, true]) {
        final what = text ? 'a text' : 'the list';
        testWidgets('guidelines: $what (${dark ? 'dark' : 'light'})', (
          tester,
        ) async {
          final catalog = await _catalog(tester);
          final store = await newStore(platform: UiPlatform.android);
          await store.set('theme_mode', dark ? 'dark' : 'light');
          final handle = tester.ensureSemantics();
          await _pump(tester, catalog, store: store);
          if (text) await _open(tester, 'libsodium');
          await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
          await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
          await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
          await expectLater(tester, meetsGuideline(textContrastGuideline));
          handle.dispose();
        });
      }
    }
  });

  test('the assets are declared', () {
    final pubspec = _read('app/pubspec.yaml');
    expect(pubspec, contains('- assets/licenses/'));
    for (final b in [mnemosLicense, ...nativeLicenses, materialIconsLicense]) {
      expect(
        File('$_root/app/${b.asset}').existsSync(),
        isTrue,
        reason: b.asset,
      );
    }
  });
}
