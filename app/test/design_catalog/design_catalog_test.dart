// The design catalog renderer (tools/design_catalog/README.md): every
// screen and state of the app on every device size, theme, font size and
// language, as PNG files with real fonts, plus an HTML gallery.
// Not a check: runs only with MNEMOS_DESIGN_CATALOG=<folder>.
//   MNEMOS_DESIGN_CATALOG=C:\some\folder flutter test test/design_catalog
// MNEMOS_DESIGN_CATALOG_ONLY=<a,b>: only files whose name contains a or b.
// Windows only: PC shots use Segoe UI from C:\Windows\Fonts.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/diag/diag_providers.dart';
import 'package:mnemos/src/diagnostics.dart';
import 'package:mnemos/src/providers.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../support.dart' show fakeDiagnostics, fakeReportInfo;
import 'catalog.dart';
import 'gallery.dart';
import 'scenes.dart';

final String? _out = Platform.environment['MNEMOS_DESIGN_CATALOG'];
final List<String> _only = [
  for (final s
      in (Platform.environment['MNEMOS_DESIGN_CATALOG_ONLY'] ?? '').split(','))
    if (s.trim().isNotEmpty) s.trim(),
];

const _modes = ['light', 'dark'];

Iterable<Scene> _pick(List<String> ids) =>
    allScenes.where((s) => ids.contains(s.id));

/// What is shot: (variant, scene), without repeats of one file.
List<(Variant, Scene)> catalogPlan() {
  final plan = <(Variant, Scene)>[];
  final files = <String>{};
  void add(Variant v, Iterable<Scene> scenes) {
    for (final s in scenes) {
      if (s.on != null && !s.on!(v.device)) continue;
      if (files.add(v.fileName(s.id, null))) plan.add((v, s));
    }
  }

  const main = [Device.phone, Device.pc];
  // Every screen, both modes, font 100 %.
  for (final d in main) {
    for (final m in _modes) {
      add(Variant(Matrix.base, d, m), allScenes);
    }
  }
  // Font 150 % and 200 % (system text size).
  final look = _pick([
    'photos-feed',
    'settings',
    'settings-appearance',
    'about',
  ]);
  for (final d in main) {
    for (final f in [150, 200]) {
      add(Variant(Matrix.font, d, 'dark', font: f), allScenes);
    }
    add(Variant(Matrix.font, d, 'light', font: 200, parts: false), look);
  }
  // English.
  for (final d in main) {
    add(Variant(Matrix.language, d, 'dark', lang: 'en'), allScenes);
    add(Variant(Matrix.language, d, 'light', lang: 'en', parts: false), look);
    add(
      Variant(Matrix.language, d, 'dark', lang: 'en', font: 200, parts: false),
      look,
    );
  }
  // The nine Muses (Mnemosyne is the base).
  final themed = _pick([
    'photos-feed',
    'settings',
    'settings-appearance',
    'banner-spam',
    'about',
  ]);
  for (final muse in MuseTheme.values.skip(1)) {
    for (final d in main) {
      for (final m in _modes) {
        add(Variant(Matrix.themes, d, m, muse: muse, parts: false), themed);
      }
    }
  }
  // Black background (AMOLED), every theme.
  for (final muse in MuseTheme.values) {
    for (final d in main) {
      add(
        Variant(
          Matrix.amoled,
          d,
          'dark',
          muse: muse,
          amoled: true,
          parts: false,
        ),
        _pick(['photos-feed', 'settings']),
      );
    }
  }
  // Material You: wallpaper colors, and a system that gives none.
  for (final w in [...Wallpaper.values, null]) {
    for (final m in _modes) {
      add(
        Variant(
          Matrix.materialYou,
          Device.phone,
          m,
          dynamicColor: true,
          wallpaper: w,
          parts: false,
        ),
        _pick([
          'photos-feed',
          'settings',
          'settings-appearance',
          'theme-picker',
          'banner-spam',
        ]),
      );
    }
  }
  // Other sizes.
  final sized = _pick([
    'photos-feed',
    'files',
    'more',
    'extra-trash',
    'settings',
    'settings-appearance',
    'theme-picker',
    'hotkeys',
    'about',
    'about-components',
    'banner-spam',
    'notice-spam',
    'dialog-theme-mode',
  ]);
  for (final d in [
    Device.phoneLand,
    Device.tablet,
    Device.tabletLand,
    Device.pcNarrow,
    Device.pcWide,
  ]) {
    for (final m in _modes) {
      add(Variant(Matrix.sizes, d, m, parts: false), sized);
    }
  }
  if (_only.isEmpty) return plan;
  return [
    for (final p in plan)
      if (_only.any((o) => p.$1.fileName(p.$2.id, null).contains(o))) p,
  ];
}

Future<void> _loadFonts() async {
  final root = Platform.environment['FLUTTER_ROOT'] ?? r'C:\dev\flutter';
  final material = '$root/bin/cache/artifacts/material_fonts';
  Future<void> load(String family, String dir, List<String> files) async {
    final loader = FontLoader(family);
    var any = false;
    for (final f in files) {
      final file = File('$dir/$f');
      if (!file.existsSync()) continue;
      loader.addFont(
        Future.value(ByteData.sublistView(file.readAsBytesSync())),
      );
      any = true;
    }
    if (any) await loader.load();
  }

  await load('Roboto', material, [
    for (final w in ['thin', 'light', 'regular', 'medium', 'bold', 'black'])
      'roboto-$w.ttf',
    'roboto-italic.ttf',
    'roboto-mediumitalic.ttf',
    'roboto-bolditalic.ttf',
  ]);
  await load('MaterialIcons', material, ['materialicons-regular.otf']);
  // Material 3 on Windows uses Segoe UI (Typography «Redmond»).
  final windir = Platform.environment['WINDIR'] ?? r'C:\Windows';
  // `fontFamily: 'monospace'` (settings export): Consolas stands in.
  await load('monospace', '$windir/Fonts', [
    'consola.ttf',
    'consolab.ttf',
    'consolai.ttf',
    'consolaz.ttf',
  ]);
  await load('Segoe UI', '$windir/Fonts', [
    'segoeui.ttf',
    'segoeuil.ttf',
    'segoeuisl.ttf',
    'seguisb.ttf',
    'segoeuib.ttf',
    'seguibl.ttf',
    'segoeuii.ttf',
    'seguisbi.ttf',
    'segoeuiz.ttf',
  ]);
}

/// «Лицензии» lists what the app bundles: the same NOTICES file the app
/// gets, which `flutter test` builds into its own assets (tests do not
/// register it themselves).
void _registerLicenses() {
  final f = File('build/unit_test_assets/NOTICES.Z');
  if (!f.existsSync()) return;
  final text = utf8.decode(gzip.decode(f.readAsBytesSync()));
  final entries = <LicenseEntry>[
    for (final l in text.split('\n${'-' * 80}\n'))
      if (l.indexOf('\n\n') case final i when i >= 0)
        LicenseEntryWithLineBreaks(
          l.substring(0, i).trim().split('\n'),
          l.substring(i + 2),
        ),
  ];
  LicenseRegistry.addLicense(() => Stream.fromIterable(entries));
}

/// The visible vertical list of the current page (not under a dialog,
/// not in a hidden branch), the longest one.
ScrollableState? _mainList(WidgetTester t) {
  ScrollableState? best;
  for (final e in find.byType(Scrollable).evaluate()) {
    final s = (e as StatefulElement).state as ScrollableState;
    if (s.axisDirection != AxisDirection.down) continue;
    if (!TickerMode.getValuesNotifier(e).value.enabled) continue;
    if (ModalRoute.isCurrentOf(e) == false) continue;
    final p = s.position;
    if (!p.hasContentDimensions || p.maxScrollExtent <= 0) continue;
    if (best == null || p.viewportDimension > best.position.viewportDimension) {
      best = s;
    }
  }
  return best;
}

Future<(int, int)> _capture(WidgetTester t, Variant v, String path) async {
  // Tests paint shadows as outlines: real shadows, repainted.
  void repaint(RenderObject o) {
    o.markNeedsPaint();
    o.visitChildren(repaint);
  }

  final view = t.binding.renderViews.first;
  repaint(view);
  await t.pump();
  final layer = view.debugLayer! as OffsetLayer;
  final px = t.view.physicalSize;
  final bytes = await t.runAsync(() async {
    final image = await layer.toImage(Offset.zero & px);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    return data!.buffer.asUint8List();
  });
  File(path).writeAsBytesSync(bytes!);
  return (px.width.round(), px.height.round());
}

final _shots = <Shot>[];

void main() {
  final out = _out;
  setUpAll(() async {
    if (out == null) return;
    await _loadFonts();
    _registerLicenses();
    Directory('$out/screens').createSync(recursive: true);
  });

  tearDownAll(() {
    if (out == null || _shots.isEmpty) return;
    // Shots of an earlier run with a filter stay in the gallery.
    final manifest = File('$out/screens/manifest.json');
    final byFile = <String, Shot>{};
    if (_only.isNotEmpty && manifest.existsSync()) {
      for (final j in jsonDecode(manifest.readAsStringSync()) as List) {
        final s = Shot.fromJson((j as Map).cast());
        byFile[s.file] = s;
      }
    }
    for (final s in _shots) {
      byFile[s.file] = s;
    }
    final all = byFile.values.toList();
    manifest.writeAsStringSync(
      const JsonEncoder.withIndent(' ').convert([for (final s in all) s]),
    );
    final live = File('$out/live/manifest.json');
    final shots = [
      if (live.existsSync())
        for (final j in jsonDecode(live.readAsStringSync()) as List)
          Shot.fromJson((j as Map).cast()),
      ...all,
    ];
    final date =
        Platform.environment['MNEMOS_DESIGN_CATALOG_DATE'] ??
        DateTime.now().toIso8601String().substring(0, 10);
    File('$out/index.html').writeAsStringSync(galleryHtml(shots, date: date));
    // The light catalog (to send to a phone): font 100 %, Russian, one
    // device of each kind, live shots.
    final lite = [
      for (final s in shots)
        if (s.matrix == 'Живые снимки' ||
            (s.font == 100 &&
                s.lang == 'ru' &&
                s.theme == 'mnemosyne' &&
                (s.matrix == Matrix.base.label ||
                    (s.matrix == Matrix.sizes.label && s.device == 'tablet'))))
          s,
    ];
    File(
      '$out/index-lite.html',
    ).writeAsStringSync(galleryHtml(lite, date: '$date, облегчённая версия'));
    File('$out/lite-files.txt')
        .writeAsStringSync([for (final s in lite) s.file].join('\n'));
  });

  if (out == null) {
    // In CI: a smoke run of a few scenes, nothing written, so a change
    // of the app that breaks the catalog shows up early.
    for (final (v, scene) in smokePlan()) {
      testWidgets('catalog smoke: ${v.fileName(scene.id, null)}', (
        tester,
      ) async {
        await _render(tester, v, scene, null);
      });
    }
    return;
  }
  for (final (v, scene) in catalogPlan()) {
    testWidgets(v.fileName(scene.id, null), (tester) async {
      await _render(tester, v, scene, out);
    });
  }
}

/// Three scenes that go through navigation, a dialog and the banner on
/// both kinds of device.
List<(Variant, Scene)> smokePlan() => [
  (
    const Variant(Matrix.base, Device.phone, 'dark'),
    _scene('settings-appearance'),
  ),
  (const Variant(Matrix.base, Device.pc, 'light'), _scene('dialog-export')),
  (
    const Variant(Matrix.base, Device.phone, 'light'),
    _scene('notice-frozen-appeal'),
  ),
];

Scene _scene(String id) => allScenes.firstWhere((s) => s.id == id);

Future<void> _render(
  WidgetTester tester,
  Variant v,
  Scene scene,
  String? out,
) async {
  final d = v.device;
  debugDefaultTargetPlatformOverride = d.target;
  debugDisableShadows = false;
  try {
    tester.view
      ..physicalSize = d.size * d.dpr
      ..devicePixelRatio = d.dpr;
    addTearDown(tester.view.reset);
    tester.platformDispatcher
      ..localesTestValue = [
        v.lang == 'en' ? const Locale('en', 'US') : const Locale('ru', 'RU'),
      ]
      ..textScaleFactorTestValue = v.font / 100;
    addTearDown(tester.platformDispatcher.clearAllTestValues);

    final prep = scene.prep?.call() ?? Prep();
    final store = SettingsStore(
      prep.failingFile ? FailingSettingsFile() : MemorySettingsFile(),
      platform: d.platform,
    );
    await store.load();
    if (prep.storage) {
      await store.attachStorage(FakeStorageSettings(), newStorage: true);
    }
    await store.set('theme_mode', v.mode);
    await store.set('theme', v.muse.id);
    if (v.amoled) await store.set('amoled', true);
    if (v.dynamicColor) await store.set('dynamic_color', true);
    for (final e in prep.settings.entries) {
      await store.set(e.key, e.value);
    }

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsStoreProvider.overrideWithValue(store),
          platformProvider.overrideWithValue(d.platform),
          diagnosticsProvider.overrideWith(
            (ref) => switch (prep.diagnostics) {
              DiagState.ok => Future.value(fakeDiagnostics),
              DiagState.loading => pending<Diagnostics>(),
              DiagState.error => Future<Diagnostics>.error(
                'libtdjson: не удалось загрузить библиотеку',
              ),
            },
          ),
          wallpaperAccentProvider.overrideWith(
            (ref) async => v.wallpaper?.color,
          ),
          linkOpenerProvider.overrideWithValue((_) async => true),
          profilesFileProvider.overrideWithValue(
            MemoryProfilesFile(
              prep.twoProfiles
                  ? fakeProfiles(longName: prep.longProfileName)
                  : ProfileList.empty,
            ),
          ),
          keyVaultProvider.overrideWithValue(MemoryKeyVault()),
          reportInfoProvider.overrideWithValue(fakeReportInfo),
        ],
        child: const MnemosApp(),
      ),
    );
    await tester.pumpAndSettle();
    await scene.run(tester, SceneCtx(tester, v.lang));

    Future<void> shot(int? part) async {
      final name = v.fileName(scene.id, part);
      final (w, h) = await _capture(tester, v, '$out/screens/$name');
      _shots.add(
        Shot(
          file: 'screens/$name',
          matrix: v.matrix.label,
          group: scene.group,
          scene: scene.id,
          title: scene.title,
          device: d.id,
          deviceLabel: d.label,
          mode: v.mode,
          theme: v.themeId,
          themeLabel: v.themeLabel,
          font: v.font,
          lang: v.lang,
          part: part,
          width: w,
          height: h,
        ),
      );
    }

    if (out == null) return; // smoke run: the scene works, no pictures
    final list = v.parts && scene.parts ? _mainList(tester) : null;
    if (list == null) {
      await shot(null);
      return;
    }
    final p = list.position;
    final step = p.viewportDimension * 0.85;
    final n = math.min(8, 1 + (p.maxScrollExtent / step).ceil());
    for (var i = 0; i < n; i++) {
      p.jumpTo(math.min(i * step, p.maxScrollExtent));
      await tester.pumpAndSettle();
      await shot(i + 1);
    }
  } finally {
    debugDefaultTargetPlatformOverride = null;
    debugDisableShadows = true;
  }
}
