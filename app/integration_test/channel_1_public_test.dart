// SYNC-13-g, SYNC-13-d (the manual check of 20.12.2026, now automatic;
// plan/AUTOTESTS.md, T1): the storage channel gets a public name in
// another app, of which Telegram tells nothing; when the window is active
// again the app asks and shows the red banner.
//
// The whole app runs, over the test backend. Its data stays on the disk
// for `channel_2_restart_test.dart`, which must run next.
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/main.dart' as app;
import 'package:mnemos/src/account/channel_notice.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/testing/test_backend.dart';
import 'package:mnemos_core/mnemos_core.dart';

import 'support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('SYNC-13-g: a public name given to the channel elsewhere '
      'shows the banner when the window is active again', (tester) async {
    expect(testBackendEnabled, isTrue, reason: howToRun);
    await wipeTestBackendData();
    await app.main();

    // The seeded profile opens and its channel is checked: it fits.
    await until(
      tester,
      () => InMemoryProfileOpener.current?.channels.isNotEmpty ?? false,
      what: 'the test profile is seeded',
    );
    final c = containerOf(tester);
    final id = (await c.read(profilesProvider.future)).defaultId!;
    await until(
      tester,
      () => c.read(channelCheckedProvider).contains(id),
      what: 'the first channel check is answered',
    );
    expect(banner, findsNothing);
    final channel = channelOfApp();
    expect(channel.online, isTrue);
    final asked = channel.calls['checkChannel']!;

    // Public in another app: no update comes, nothing changes by itself.
    channel.setCheck(const ChannelCheck(isPublic: true), signal: false);
    await tester.pump(const Duration(seconds: 1));
    expect(banner, findsNothing);
    expect(channel.calls['checkChannel'], asked);

    // A return to the window asks again, not more often than
    // Profile.recheckMinMs after the last answer (real time here).
    await tester.pump(const Duration(milliseconds: Profile.recheckMinMs + 500));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await until(
      tester,
      () => banner.evaluate().isNotEmpty,
      what: 'the banner after the window is active again',
    );
    expect(channel.calls['checkChannel'], greaterThan(asked));
    expect(
      find.descendant(
        of: banner,
        matching: find.text(publicBannerText(tester)),
      ),
      findsOneWidget,
    );
  });
}
