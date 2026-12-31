// The wipe after N wrong tries (requirements 8.5; B1 of the stage 3
// review), killed at each of its crash points (plan/STAGE_03.md,
// «Инструменты проверки»). Invariant: the app started again on the files
// and the key store of that moment finishes the wipe in AppLock.load,
// before the lock takes a single try — no profile key, folder or listed
// profile is left, no diagnostic log (the app's or a profile's) and no mark
// of a crash, and nothing opens the lock. Killed after the wrong try
// was counted but before the wipe's mark (`lock.wipe.counted`): nothing is
// wiped yet and the try was never answered; the count stays at the limit,
// so the next wrong try wipes.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/diag/app_diag.dart';
import 'package:mnemos/src/diag/profile_log.dart';
import 'package:mnemos/src/lock/app_lock.dart';
import 'package:mnemos/src/lock/local_data_wiper.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_core/testing.dart';
import 'package:sodium/sodium_sumo.dart';

import '../crash_support.dart';
import 'fake_hasher.dart';

late CryptoPrimitives crypto;

Uint8List _b(String s) => Uint8List.fromList(utf8.encode(s));

typedef Left = ({FilesCopy files, Map<String, Uint8List> vault});

void main() {
  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  final sep = Platform.pathSeparator;
  final dirs = <Directory>[];
  tearDown(() {
    for (final d in dirs) {
      if (d.existsSync()) d.deleteSync(recursive: true);
    }
    dirs.clear();
  });

  Directory temp() {
    final d = Directory.systemTemp.createTempSync('mnemos_wipe');
    dirs.add(d);
    return d;
  }

  JsonProfilesFile listOf(Directory d) =>
      JsonProfilesFile('${d.path}${sep}profiles.json');

  /// The diagnostic files left: the profiles' logs and all in `diag/`.
  List<String> logsIn(Directory d) => [
    for (final p in FilesCopy.of(d).paths)
      if (p.endsWith(profileLogName) || p.startsWith('diag$sep')) p,
  ];

  /// The lock of an app on [support] and [vault], wiping with the real
  /// [LocalDataWiper].
  AppLock lockOf(Directory support, MemoryKeyVault vault) {
    var r = 0;
    return AppLock(
      vault: vault,
      hasher: FakeHasher(),
      random: (n) => Uint8List.fromList(List.filled(n, ++r)),
      wipeOn: () => true,
      wipe: () => LocalDataWiper(
        supportDir: support.path,
        profiles: listOf(support),
        keys: ProfileKeyStore(vault, crypto),
        closeAll: () async {},
        eraseDiag: () =>
            AppDiag(echo: false).erase('${support.path}${sep}diag'),
        logOut: (_, _) async {},
      ).wipe(),
    );
  }

  test('lock.wipe: killed at any point, the next start finishes the wipe '
      'before the lock takes a try', () async {
    late Directory support;
    late MemoryKeyVault vault;
    const ids = ['p-0000000a', 'p-0000000b'];
    final logs = AppDiag.filesOnDisk.length + ids.length;

    final points = await checkCrashPoints<Left>(
      operations: ['lock.wipe'],
      sources: appSources(),
      setUp: () async {
        support = temp();
        vault = MemoryKeyVault();
        final keys = ProfileKeyStore(vault, crypto);
        var list = ProfileList.empty;
        for (final id in ids) {
          File('${support.path}${sep}profiles$sep$id${sep}local.db')
            ..createSync(recursive: true)
            ..writeAsStringSync('data');
          File('${support.path}${sep}profiles$sep$id$sep$profileLogName')
              .writeAsStringSync('log');
          await keys.databaseKey(id, create: true);
          await keys.tdlibKey(id, create: true);
          list = list.put(
            ProfileRecord(
              id: id,
              name: 'Mnemos',
              chatId: -100,
              storageId: Uint8List(16),
              deviceId: Uint8List(16),
            ),
          );
        }
        for (final name in AppDiag.filesOnDisk) {
          File('${support.path}${sep}diag$sep$name')
            ..createSync(recursive: true)
            ..writeAsStringSync('log');
        }
        await listOf(support).write(list);
        final lock = lockOf(support, vault);
        await lock.load();
        await lock.setSecret(LockKind.pin, _b('246810'));
        expect(await lock.armWipe(_b('246810'), 2), isTrue);
      },
      run: (_) async {
        final lock = lockOf(support, vault);
        await lock.load();
        expect(await lock.unlock(_b('000000')), isA<WrongSecret>());
        expect(await lock.unlock(_b('000000')), isA<DataWiped>());
      },
      capture: () => (
        files: FilesCopy.of(support),
        vault: {
          for (final e in vault.values.entries)
            e.key: Uint8List.fromList(e.value),
        },
      ),
      check: (left, point) async {
        final why = 'killed at $point';
        final again = temp();
        left.files.restoreTo(again);
        final vault = MemoryKeyVault()..values.addAll(left.vault);
        final lock = lockOf(again, vault);
        if (point == 'lock.wipe.counted') {
          expect(vault.values.keys, isNot(contains(AppLock.wipingName)));
          await lock.load();
          expect(lock.wipePending, isFalse, reason: why);
          expect(lock.wiped, isFalse, reason: '$why: nothing wiped yet');
          for (final id in ids) {
            expect(
              await ProfileKeyStore(vault, crypto).databaseKey(id),
              isNotNull,
              reason: '$why: no data lost',
            );
          }
          expect(logsIn(again), hasLength(logs), reason: '$why: logs kept');
          // One more wrong try (the count is at the limit) wipes.
          expect(await lock.unlock(_b('000000')), isA<DataWiped>());
        } else if (point != null) {
          expect(
            vault.values.keys,
            contains(AppLock.wipingName),
            reason: '$why: the mark is first',
          );
        }
        await lock.load();
        // Finished in load: nothing is left to take a try against, and
        // the user is told the data were wiped.
        expect(lock.wipePending, isFalse, reason: why);
        if (point != null) expect(lock.wiped, isTrue, reason: why);
        expect(
          vault.values.keys.where((n) => n.startsWith('mnemos.')),
          isEmpty,
          reason: '$why: profile keys',
        );
        expect(
          vault.values.keys.where((n) => n.startsWith('lock.')),
          isEmpty,
          reason: '$why: the lock and its mark',
        );
        for (final id in ids) {
          expect(
            Directory('${again.path}${sep}profiles$sep$id').existsSync(),
            isFalse,
            reason: '$why: folder of $id',
          );
        }
        expect(logsIn(again), isEmpty, reason: '$why: diagnostic logs');
        expect((await listOf(again).read()).isEmpty, isTrue, reason: why);
      },
    );
    expect(points, [
      'lock.wipe.counted',
      'lock.wipe.data_wiped',
      'lock.wipe.folders_gone',
      'lock.wipe.keys_gone',
      'lock.wipe.list_emptied',
      'lock.wipe.logged_out',
      'lock.wipe.marked',
      'lock.wipe.secrets_gone',
      'lock.wipe.tdlib_keys_gone',
    ]);
  });
}
