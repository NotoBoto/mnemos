import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/diag/diag_providers.dart';
import 'package:mnemos/src/diag/report.dart';
import 'package:mnemos/src/diagnostics.dart';
import 'package:mnemos/src/providers.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

const phone = Size(412, 900);
const desktop = Size(1280, 800);

const fakeDiagnostics = Diagnostics(
  sodiumVersion: '1.0.22',
  cryptoOk: true,
  sqliteVersion: '3.50.0',
  sqlcipherVersion: '4.10.0 community',
  tdlibVersion: '1.8.71 (b04fce4)',
  tdlibClientError: null,
);

/// What «Сообщить об ошибке» says of the device in tests (not the host's).
const fakeReportInfo = ReportInfo(
  appVersion: '0.0.1',
  tdlibVersion: '1.8.71 (b04fce4)',
  os: 'Android 16 (SDK 36)',
  platform: 'android_arm64',
);

Future<SettingsStore> newStore({
  UiPlatform platform = UiPlatform.windows,
  Map<String, Object?>? data,
}) async {
  final s = SettingsStore(MemorySettingsFile(data), platform: platform);
  await s.load();
  return s;
}

/// Pumps the whole app with a memory settings file and no native code.
Future<SettingsStore> pumpApp(
  WidgetTester tester, {
  Size size = phone,
  UiPlatform platform = UiPlatform.android,
  SettingsStore? store,
  LinkOpener? openLink,
  ProfilesFile? profiles,
  KeyVault? vault,
  List<Override> overrides = const [],

  /// False: the report's own info provider runs (its parts are overridden).
  bool fakeReport = true,
}) async {
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  // A Russian system: the interface follows it (language = «как в системе»).
  tester.platformDispatcher.localesTestValue = const [Locale('ru', 'RU')];
  addTearDown(tester.platformDispatcher.clearLocalesTestValue);
  final s = store ?? await newStore(platform: platform);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        settingsStoreProvider.overrideWithValue(s),
        platformProvider.overrideWithValue(platform),
        diagnosticsProvider.overrideWith((ref) async => fakeDiagnostics),
        wallpaperAccentProvider.overrideWith((ref) async => null),
        linkOpenerProvider.overrideWithValue(openLink ?? (_) async => true),
        profilesFileProvider.overrideWithValue(
          profiles ?? MemoryProfilesFile(),
        ),
        keyVaultProvider.overrideWithValue(vault ?? MemoryKeyVault()),
        if (fakeReport) reportInfoProvider.overrideWithValue(fakeReportInfo),
        ...overrides,
      ],
      child: const MnemosApp(),
    ),
  );
  await tester.pumpAndSettle();
  return s;
}

/// Real I/O and frames until [done]; by default until nothing shows work under way
/// (an endless circle or bar: the wizard shows a bar while busy).
/// A loaded machine takes longer: no fixed time, only a limit.
///
/// Pass [done] where the work shows no indicator (a login answer): the
/// default then passes at once.
Future<void> waitUntil(WidgetTester tester, [bool Function()? done]) async {
  final waited = Stopwatch()..start();
  await tester.pump();
  final busy = find.byWidgetPredicate(
    (w) => w is ProgressIndicator && w.value == null,
    // The wizard's bar is the first item of its list: scrolled out of view
    // it is still work under way.
    skipOffstage: false,
  );
  while (!(done?.call() ?? busy.evaluate().isEmpty)) {
    if (waited.elapsed > const Duration(seconds: 30)) {
      fail('still waiting after 30 s');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// The work behind a progress indicator ends, then the frames settle.
Future<void> settleWork(WidgetTester tester) async {
  await waitUntil(tester);
  await tester.pumpAndSettle();
}
