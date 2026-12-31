// A crash of native code, on purpose (requirements 8.6; docs/ARCHITECTURE.md,
// section 6; Windows). The runner of a debug test-backend build writes to
// a wrong address: `flutter test` of this file therefore ALWAYS fails, with
// the app gone. What counts is crash_2_report_test.dart, run right after:
// the next start tells of the crash.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mnemos/main.dart' as app;
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/diag/crash_intake.dart';
import 'package:mnemos/src/diag/diag_providers.dart';
import 'package:mnemos/src/testing/test_backend.dart';

import 'support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a crash of native code', (tester) async {
    expect(testBackendEnabled, isTrue, reason: howToRun);
    expect(Platform.isWindows, isTrue, reason: 'Windows only');
    await wipeTestBackendData();
    await app.main();
    // The log is open, so the crash filter has its file by now (`arm`).
    await until(
      tester,
      () =>
          find.byType(MnemosApp).evaluate().isNotEmpty &&
          containerOf(tester).read(appDiagProvider).onDisk,
      what: 'the diagnostic log on disk',
    );
    await CrashIntake.diagChannel.invokeMethod<void>('test-backend-crash');
    fail('the app outlived the crash');
  });
}
