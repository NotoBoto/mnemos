// The app's test backend starts only where its keys are its own
// (docs/ARCHITECTURE.md, section 10; review A of PR 129, 1): on Windows
// (files in its data folder) and on Android as its own app
// (testBackendAndroidId). Elsewhere, and on Android as the real app, its
// keys would share the real app's key store, and a wipe removes them.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/testing/test_backend.dart';

void main() {
  String never() => fail('the process name is read on Android only');

  test('Windows: starts', () {
    expect(
      () => checkTestBackendPlatform(os: 'windows', process: never),
      returnsNormally,
    );
  });

  test('Android as the test-backend app: starts', () {
    expect(
      () => checkTestBackendPlatform(
        os: 'android',
        process: () => testBackendAndroidId,
      ),
      returnsNormally,
    );
  });

  test('Android as the real app or another id: no start', () {
    for (final name in [
      'io.github.notoboto.mnemos',
      'io.github.notoboto.mnemos.testbackendx',
      'io.github.notoboto.mnemos:other',
      '',
    ]) {
      expect(
        () => checkTestBackendPlatform(os: 'android', process: () => name),
        throwsUnsupportedError,
        reason: name,
      );
    }
  });

  test('the other systems: no start', () {
    for (final os in ['linux', 'macos', 'ios', 'fuchsia']) {
      expect(
        () => checkTestBackendPlatform(os: os, process: never),
        throwsUnsupportedError,
        reason: os,
      );
    }
  });

  test('on the host it checks the host', () {
    expect(
      checkTestBackendPlatform,
      Platform.isWindows ? returnsNormally : throwsUnsupportedError,
    );
  });

  test('Gradle gives a debug test-backend build that id, and only it', () {
    final gradle = File('android/app/build.gradle.kts').readAsStringSync();
    final id = RegExp(r'applicationId = "([^"]+)"').firstMatch(gradle)![1]!;
    final suffix = RegExp(
      r'debug \{\s*if \(testBackend\) \{\s*applicationIdSuffix = "([^"]+)"',
    ).firstMatch(gradle);
    expect(suffix, isNotNull, reason: 'the suffix is set in debug only');
    expect('$id${suffix![1]}', testBackendAndroidId);
    expect(
      RegExp('applicationIdSuffix').allMatches(gradle),
      hasLength(1),
      reason: 'release and profile builds keep the real id',
    );
    expect(gradle, contains('"MNEMOS_TEST_BACKEND=inmemory"'));
  });

  test('its data folder is its own, under the support folder', () {
    final sep = Platform.pathSeparator;
    expect(testBackendDir('${sep}s'), '${sep}s${sep}test-backend');
  });
}
