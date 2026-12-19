// A new storage made by the wizard, killed at each of its crash points
// (plan/STAGE_03.md, «Инструменты проверки»; ARCHITECTURE.md 10;
// CRYPTO_SPEC.md 10). Then the start-up path runs on the files of that
// moment (finishInterrupted, cleanupOrphans) and the invariant is checked:
// a storage whose `keys.bin` is in the channel is listed with its MK, or
// (its marker not written yet) named in the created-storages lists, so the
// next run remakes it — it holds nothing yet; an unlisted profile leaves no
// MK, no key and no folder behind.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/first_run/first_run.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_core/testing.dart';
import 'package:sodium/sodium_sumo.dart';

import '../crash_support.dart';
import 'fakes.dart';

late CryptoPrimitives crypto;

/// What survives a kill: the app's files, the system key store and the
/// storage ids of the `keys.bin` copies in Telegram.
typedef Left = ({
  FilesCopy files,
  Map<String, Uint8List> vault,
  Set<String> published,
});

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
    final d = Directory.systemTemp.createTempSync('mnemos_crash');
    dirs.add(d);
    return d;
  }

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 2000 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(done(), isTrue);
  }

  test('first run, a new storage: killed at any point, the start-up path '
      'loses no key of a published storage and leaves no orphan', () async {
    late Directory support;
    late MemoryKeyVault vault;
    late Map<int, InMemoryChannelBackend> channels;

    final points = await checkCrashPoints<Left>(
      operations: ['first_run.create', 'first_run.persist'],
      sources: appSources(),
      setUp: () async {
        support = temp();
        vault = MemoryKeyVault();
        channels = {};
      },
      run: (r) async {
        final keys = ProfileKeyStore(vault, crypto);
        final profiles = JsonProfilesFile('${support.path}${sep}profiles.json');
        var list = ProfileList.empty;
        final tg = FakeSession(channels);
        final w = FirstRun(
          telegram: FakeSessions(tg),
          desktop: false,
          keys: keys,
          crypto: crypto,
          supportDir: support.path,
          existing: ProfileList.empty,
          keysService: KeysService(
            crypto,
            opsLimit: KeysFormat.minOpsLimit,
            memLimitKiB: KeysFormat.minMemLimitKiB,
          ),
          signedInPause: Duration.zero,
          // As the app: the profile goes into profiles.json.
          finish: (rec, s, {required newStorage, makeCurrent = true}) async {
            list = list.put(rec);
            await profiles.write(list);
          },
        );
        await w.begin();
        await tg.submitPhone('+99966');
        await tg.submitCode('22222');
        await until(
          () => r.isKilled || (w.stage == FirstRunStage.done && !w.busy),
        );
        // A killed run: let what was in flight settle before its folder
        // goes in tearDown.
        if (r.isKilled) await until(() => !w.busy);
      },
      capture: () => (
        files: FilesCopy.of(support),
        vault: {
          for (final e in vault.values.entries)
            e.key: Uint8List.fromList(e.value),
        },
        published: {
          for (final ch in channels.values)
            for (final m in ch.messages)
              if (m.fileName == keysFileName)
                hexOf(KeysFile.parse(ch.documents[m.id]!).storageId),
        },
      ),
      check: (left, point) async {
        final again = temp();
        left.files.restoreTo(again);
        final vault = MemoryKeyVault()..values.addAll(left.vault);
        final keys = ProfileKeyStore(vault, crypto);
        var list = await JsonProfilesFile('${again.path}${sep}profiles.json')
            .read();
        // The start-up path (first_run_providers.dart).
        await finishInterrupted(again.path, list, keys, crypto, (r) async {
          list = list.put(r);
        });
        await cleanupOrphans(again.path, list, keys);

        Set<String> created(String name) {
          final f = File('${again.path}$sep$name');
          return f.existsSync()
              ? {
                  for (final l in f.readAsLinesSync())
                    if (l.trim().isNotEmpty) l.trim(),
                }
              : {};
        }

        final remade = {
          ...created(FirstRun.createdStoragesFile),
          ...created(FirstRun.createdInPlaceFile),
        };
        final why = 'killed at $point';
        for (final storage in left.published) {
          final p = list.profiles
              .where((p) => hexOf(p.storageId) == storage)
              .firstOrNull;
          if (p == null) {
            expect(remade, contains(storage), reason: why);
            continue;
          }
          final ring = await keys.loadMasters(p.id);
          expect(ring, isNotNull, reason: '$why: the MK of a listed storage');
          ring?.dispose();
        }
        bool listed(String id) => list.byId(id) != null;
        final folders = Directory('${again.path}${sep}profiles');
        if (folders.existsSync()) {
          for (final d in folders.listSync().whereType<Directory>()) {
            final id = d.uri.pathSegments.where((s) => s.isNotEmpty).last;
            expect(listed(id), isTrue, reason: '$why: folder of $id');
          }
        }
        for (final name in await vault.names()) {
          expect(
            list.profiles.any(
              (p) => name.startsWith(ProfileKeyStore.prefix(p.id)),
            ),
            isTrue,
            reason: '$why: key $name of no listed profile',
          );
        }
        if (point == null) {
          expect(list.profiles, hasLength(1));
          expect(left.published, {hexOf(list.profiles.single.storageId)});
          expect(remade, isEmpty);
        }
      },
    );
    expect(points, [
      'first_run.create.channel_made',
      'first_run.create.listed_created',
      'first_run.create.marked',
      'first_run.create.masters_saved',
      'first_run.create.published',
      'first_run.persist.db_key',
      'first_run.persist.forgotten',
      'first_run.persist.listed',
    ]);
  });
}
