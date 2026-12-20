// On Android the test backend is an app of its own (docs/ARCHITECTURE.md,
// section 10; review A of PR 129, 1): `wipeTestBackendData` removes the
// keys of its profiles from the key store of that app, never the real
// app's. This file checks the side inside the test app; the CI script
// (tools/android_emulator_tests.sh) checks the other: the real app,
// installed next to it with canaries in its key store and data folder,
// is untouched after the run.
//
// Android only: on Windows the test backend's keys are files in its own
// folder (FileKeyVault under test-backend), removed with it.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/testing/test_backend.dart';
import 'package:path_provider/path_provider.dart';

import 'support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'the test backend runs as an app of its own and wipes only its keys',
    (tester) async {
      expect(testBackendEnabled, isTrue, reason: howToRun);
      // The build is the other app: its process, its data folder.
      expect(processName(), testBackendAndroidId);
      checkTestBackendPlatform();
      final support = (await getApplicationSupportDirectory()).path;
      expect(support, contains('/$testBackendAndroidId/'));

      // A profile of the test backend with keys in the key store, and a
      // key of a profile `profiles.json` does not list.
      final dir = testBackendDir(support);
      await Directory(dir).create(recursive: true);
      const id = 'p-0000beef';
      await JsonProfilesFile('$dir/profiles.json').write(
        ProfileList([
          ProfileRecord(
            id: id,
            name: 'Wipe',
            chatId: -1,
            storageId: Uint8List(16),
            deviceId: Uint8List(16),
          ),
        ], defaultId: id),
      );
      final vault = SecureKeyVault();
      final mine = '${ProfileKeyStore.prefix(id)}mk';
      const other = 'mnemos.p-0000cafe.mk';
      await vault.write(mine, Uint8List.fromList([1, 2, 3]));
      await vault.write(other, Uint8List.fromList([4, 5, 6]));

      await wipeTestBackendData();

      expect(await vault.read(mine), isNull);
      expect(Directory(dir).existsSync(), isFalse);
      // Only the listed profiles' keys: the wipe names what it removes.
      expect(await vault.read(other), [4, 5, 6]);
      await vault.delete(other);
    },
    skip: !Platform.isAndroid,
  );
}
