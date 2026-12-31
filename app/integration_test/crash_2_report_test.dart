// The start after crash_1_native_test.dart (requirements 8.6): the banner
// offers the report, and the report has the entry the native filter left
// (crash_guard.cpp). Its own `flutter test` call: a new process.
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/main.dart' as app;
import 'package:mnemos/src/diag/diag_providers.dart';
import 'package:mnemos/src/testing/test_backend.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('after a native crash: the banner, then the entry in the '
      'report', (tester) async {
    expect(testBackendEnabled, isTrue, reason: howToRun);
    await app.main();
    await until(
      tester,
      () => find.byType(CrashOfferBanner).evaluate().isNotEmpty,
      what: 'the offer after a crash',
    );
    await tester.tap(find.byKey(const ValueKey('crash-offer-view')));
    await until(
      tester,
      () => find.byType(BugReportScreen).evaluate().isNotEmpty,
      what: 'the report',
    );
    final screen = tester.widget<BugReportScreen>(find.byType(BugReportScreen));
    final entry = screen.content.entries.singleWhere(
      (e) => e.contains('last run: native crash'),
    );
    // An access violation in the runner itself.
    expect(entry, contains('kind: seh'));
    expect(entry, contains('code=C000:0005'));
    expect(entry, contains('module=exe'));
    expect(containerOf(tester).read(crashOfferProvider), isFalse);
  });
}
