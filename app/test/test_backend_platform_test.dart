// The app's test backend runs on Windows only (docs/ARCHITECTURE.md,
// section 10; review A of PR 129, 1): elsewhere its keys would share the
// system key store with the real app, and a wipe there removes them all.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/testing/test_backend.dart';

void main() {
  test('a test-backend build starts on Windows only', () {
    expect(
      checkTestBackendPlatform,
      Platform.isWindows ? returnsNormally : throwsUnsupportedError,
    );
  });

  test('its data folder is its own, under the support folder', () {
    final sep = Platform.pathSeparator;
    expect(testBackendDir('${sep}s'), '${sep}s${sep}test-backend');
  });
}
