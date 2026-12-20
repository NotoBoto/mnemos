// A restart without network (plan/AUTOTESTS.md, T1): the app is started
// again, in a new process, over the data `channel_1_public_test.dart`
// left. Nothing answers (the test backend's channel of a restarted app
// has no network), and the banner «канал публичный» is there from the
// last check answer kept in the profile's database (SYNC-13-g).
//
// Run right after `channel_1_public_test.dart`, as its own
// `flutter test` call: each call is one process.
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mnemos/main.dart' as app;
import 'package:mnemos/src/account/channel_notice.dart';
import 'package:mnemos/src/testing/test_backend.dart';

import 'support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('SYNC-13-g: restarted without network, the app still shows '
      'the banner of the public channel', (tester) async {
    expect(testBackendEnabled, isTrue, reason: howToRun);
    expect(
      (await storedProfiles()).defaultId,
      isNotNull,
      reason: 'no profile on the disk: run channel_1_public_test.dart first',
    );
    await app.main();

    await until(
      tester,
      () => banner.evaluate().isNotEmpty,
      what: 'the banner from the stored check answer',
    );
    // Still there once the start is over (the shell is built once more
    // when the profile has opened).
    await tester.pump(const Duration(seconds: 2));
    expect(banner, findsOneWidget);
    expect(find.text(publicBannerText(tester)), findsOneWidget);
    // The profile was not seeded again: its channel is the empty one of a
    // restarted app, without network, and no check was answered.
    final channel = channelOfApp();
    expect(channel.online, isFalse);
    expect(channel.messages, isEmpty);
    final c = containerOf(tester);
    expect(c.read(channelCheckedProvider), isEmpty);
  });
}
