// The identity in the app: every image in each theme and density, the
// font licence on the licences page.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show LicenseRegistry;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/brand/brand.dart';

void main() {
  test('every image is there in both themes and three densities, at its '
      'size (the PNG are made by tools/brand_assets.py)', () {
    for (final art in BrandArt.values) {
      for (final b in Brightness.values) {
        final path = art.asset(b);
        for (final (scale, file) in [
          (1, path),
          (2, path.replaceFirst('img/', 'img/2.0x/')),
          (3, path.replaceFirst('img/', 'img/3.0x/')),
        ]) {
          final bytes = File(file).readAsBytesSync();
          // The PNG header: width and height, big-endian, at 16 and 20.
          final d = ByteData.sublistView(bytes);
          expect(d.getUint32(16), art.width * scale, reason: file);
          // Rounded by the renderer.
          expect(d.getUint32(20), closeTo(art.height * scale, 1), reason: file);
        }
      }
    }
  });

  test('the bundled images are listed in pubspec.yaml, the sources are '
      'not (they would only make the app bigger)', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    expect(pubspec, contains('- assets/brand/img/\n'));
    expect(pubspec, contains('- $brandFontLicense\n'));
    expect(pubspec, isNot(contains('assets/brand/svg')));
    expect(pubspec, isNot(contains('assets/brand/android')));
  });

  testWidgets('the licence of Cormorant SC is on the licences page', (
    tester,
  ) async {
    registerBrandLicenses();
    registerBrandLicenses(); // once
    final found = await tester.runAsync(() async {
      final all = await LicenseRegistry.licenses.toList();
      return all
          .where((e) => e.packages.contains('Cormorant SC (Mnemos logo)'))
          .toList();
    });
    expect(found, hasLength(1));
    final text = found!.single.paragraphs.map((p) => p.text).join('\n');
    expect(text, contains('SIL Open Font License'));
    expect(text, contains('Cormorant Project Authors'));
  });

  testWidgets('the theme picks the variant: the rim on light', (tester) async {
    for (final b in Brightness.values) {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: b),
          home: const Center(child: BrandImage(BrandArt.coin, width: 60)),
        ),
      );
      await tester.pumpAndSettle(); // the theme animates to [b]
      final image = tester.widget<Image>(find.byType(Image));
      expect(
        (image.image as AssetImage).assetName,
        b == Brightness.light
            ? 'assets/brand/img/coin_light.png'
            : 'assets/brand/img/coin.png',
      );
      expect(tester.getSize(find.byType(Image)), const Size(60, 60));
      expect(image.excludeFromSemantics, isTrue);
    }
  });

  test('Android: the adaptive icon and its layers at every density, no old '
      'icon left, the system splash in both themes, the launch window a '
      'plain colour after the system splash', () {
    const res = 'android/app/src/main/res';
    final xml = File('$res/mipmap-anydpi-v26/ic_launcher.xml')
        .readAsStringSync();
    expect(xml, contains('@color/ic_launcher_background'));
    expect(xml, contains('@mipmap/ic_launcher_foreground'));
    expect(xml, contains('@mipmap/ic_launcher_monochrome'));
    expect(
      File('$res/values/colors.xml').readAsStringSync(),
      contains('<color name="ic_launcher_background">#1E1B24</color>'),
    );
    int width(String file) =>
        ByteData.sublistView(File(file).readAsBytesSync()).getUint32(16);
    const densities = {
      'mdpi': 108,
      'hdpi': 162,
      'xhdpi': 216,
      'xxhdpi': 324,
      'xxxhdpi': 432,
    };
    for (final MapEntry(key: d, value: px) in densities.entries) {
      for (final layer in ['foreground', 'monochrome']) {
        expect(width('$res/mipmap-$d/ic_launcher_$layer.png'), px);
      }
      expect(File('$res/mipmap-$d/ic_launcher.png').existsSync(), isFalse);
    }
    // 288 dp at xxxhdpi (windowSplashScreenAnimatedIcon).
    for (final d in ['drawable-xxxhdpi', 'drawable-night-xxxhdpi']) {
      expect(width('$res/$d/splash_icon.png'), 1152);
    }
    for (final v in ['values-v31', 'values-night-v31']) {
      final styles = File('$res/$v/styles.xml').readAsStringSync();
      expect(styles, contains('windowSplashScreenAnimatedIcon'));
      expect(styles, isNot(contains('@drawable/launch_background')));
    }
    expect(
      File('$res/values-night/colors.xml').readAsStringSync(),
      contains('#1E1B24'),
    );
  });

  test('Windows: the app icon is the designer\'s mnemos.ico with its nine '
      'frames (16 to 256, with 20 and 40 for 125 % and 250 %)', () {
    final ico = File('windows/runner/resources/app_icon.ico').readAsBytesSync();
    expect(ico, File('assets/brand/mnemos.ico').readAsBytesSync());
    final d = ByteData.sublistView(ico);
    final n = d.getUint16(4, Endian.little);
    expect(
      [for (var i = 0; i < n; i++) ico[6 + 16 * i]],
      [
        16, 20, 24, 32, 40, 48, 64, 128, 0, // 0 is 256
      ],
    );
  });

  test('the tray icons are kept for stage 7, not bundled', () {
    for (final state in ['idle', 'up', 'down', 'pause', 'error']) {
      for (final panel in ['light', 'dark']) {
        expect(
          File('assets/brand/tray/ico/tray-$state-$panel.ico').existsSync(),
          isTrue,
        );
      }
    }
    expect(File('pubspec.yaml').readAsStringSync(), isNot(contains('tray')));
  });
}
