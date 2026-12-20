// An unfinished or abandoned storage handled by the wizard, killed at each
// crash point (plan/STAGE_03.md, «Инструменты проверки»; requirements 4.1,
// ПР-14; CRYPTO_SPEC.md 10; rule 38): «Удалить» of an unfinished channel
// (`first_run.delete_unfinished`), «Начать заново» (`first_run.start_over`)
// and the finishing of a storage whose `keys.bin` pin failed
// (`first_run.resume`).
//
// After the kill the start-up path runs on the files of that moment
// (finishInterrupted, cleanupOrphans) and a new wizard searches the
// channels left in Telegram. The invariant: no channel is left silently
// (each is listed, shown, or deleted), the channel of someone else is
// never touched, a listed profile opens (its MK is in the key store), and
// what the killed run left half done is finished or shown.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/first_run/first_run.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_core/testing.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';
import 'package:sodium/sodium_sumo.dart';

import '../crash_support.dart';
import 'fakes.dart';

late CryptoPrimitives crypto;

KeysService fastKeys() => KeysService(
  crypto,
  opsLimit: KeysFormat.minOpsLimit,
  memLimitKiB: KeysFormat.minMemLimitKiB,
);

/// A channel of someone else the account is in: the wizard never touches
/// it (rule 38).
const foreign = -500;

/// What survives a kill: the app's files, the key store, the channels and
/// the chats gone from Telegram.
typedef Left = ({
  FilesCopy files,
  Map<String, Uint8List> vault,
  Map<int, InMemoryChannelBackend> channels,
  Set<int> gone,
});

/// [FakeSession] whose «Удалить» deletes the chat as Telegram does, and
/// whose new channels may fail their first `keys.bin` pin.
class BenchSession extends FakeSession {
  BenchSession(super.channels);

  bool failFirstKeysPin = false;

  @override
  Future<void> deleteUnfinished(FoundChannel c) async {
    await super.deleteUnfinished(c);
    channels.remove(c.chatId);
    gone.add(c.chatId);
    found = [
      for (final f in found)
        if (f.chatId != c.chatId) f,
    ];
  }

  @override
  Future<int> createChannel() async {
    final id = await super.createChannel();
    if (failFirstKeysPin) channels[id] = _PinFails(id);
    return id;
  }
}

/// The pin of the first `keys.bin` fails (its answer lost: ПР-14).
class _PinFails extends InMemoryChannelBackend {
  _PinFails(int id) : super(chatId: id);
  bool _failed = false;

  @override
  Future<void> setPinned(int msgId, {required bool pinned}) async {
    final isKeys = messages.any(
      (m) => m.id == msgId && m.fileName == keysFileName,
    );
    if (isKeys && pinned && !_failed) {
      _failed = true;
      throw const NetworkError('offline');
    }
    return super.setPinned(msgId, pinned: pinned);
  }
}

/// What the search finds in [channels], as `StorageFinder.find` (a
/// `keys.bin` sent but not pinned is still a storage).
Future<List<FoundChannel>> foundIn(
  Map<int, InMemoryChannelBackend> channels,
) async => [
  for (final MapEntry(key: id, value: ch) in channels.entries)
    FoundChannel(
      chatId: id,
      title: 'Mnemos $id',
      kind: id == foreign
          ? StorageChannelKind.other
          : switch (storageKindOf(
              (await ch.getMessages(await ch.pinnedMessages())).nonNulls,
            )) {
              StorageChannelKind.unfinished
                  when ch.messages.any((m) => m.fileName == keysFileName) =>
                StorageChannelKind.storage,
              final k => k,
            },
      isOwner: id != foreign,
      check: ChannelCheck.fine,
    ),
];

/// The messages of [ch] as text: ids, texts, files, pins.
String shapeOf(InMemoryChannelBackend ch) => [
  for (final m in ch.messages)
    '${m.id}:${m.text}:${m.fileName}:${ch.pinned.contains(m.id)}',
].join('|');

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

  late Directory support;
  late MemoryKeyVault vault;
  late Map<int, InMemoryChannelBackend> channels;
  late BenchSession tg;
  late ProfileList list;
  late String foreignShape;

  FirstRun wizard(
    BenchSession session,
    Directory dir,
    ProfileKeyStore keys,
    ProfileList existing,
    void Function(ProfileRecord r) put,
  ) => FirstRun(
    telegram: FakeSessions(session),
    desktop: false,
    keys: keys,
    crypto: crypto,
    supportDir: dir.path,
    existing: existing,
    keysService: fastKeys(),
    signedInPause: Duration.zero,
    finish: (rec, s, {required newStorage, makeCurrent = true}) async {
      put(rec);
      await JsonProfilesFile('${dir.path}${sep}profiles.json').write(list);
    },
  );

  /// A fresh account: [foreign] holds a message of its owner.
  Future<void> freshAccount() async {
    support = temp();
    vault = MemoryKeyVault();
    channels = {};
    tg = BenchSession(channels);
    list = ProfileList.empty;
    final f = channels[foreign] = InMemoryChannelBackend(chatId: foreign);
    await f.sendText('чужое сообщение');
    foreignShape = shapeOf(f);
  }

  /// Logs in; waits until the wizard rests on a screen of the list, the
  /// second device, or the end.
  Future<FirstRun> signIn(FirstRun w, FakeSession session) async {
    await w.begin();
    await session.submitPhone('+99966');
    await session.submitCode('22222');
    await until(
      () =>
          !w.busy &&
          const {
            FirstRunStage.done,
            FirstRunStage.storages,
            FirstRunStage.secondDevice,
            FirstRunStage.searchFailed,
          }.contains(w.stage),
    );
    return w;
  }

  Left capture() => (
    files: FilesCopy.of(support),
    vault: {
      for (final e in vault.values.entries) e.key: Uint8List.fromList(e.value),
    },
    channels: {
      for (final MapEntry(:key, :value) in channels.entries)
        key: value.reopen(),
    },
    gone: {...tg.gone},
  );

  /// The start-up path and a new wizard on what [left] holds; the
  /// invariant common to every operation here. Returns the profiles, the
  /// wizard (ended or waiting on a screen) and its session.
  Future<(ProfileList, FirstRun, BenchSession, Directory)> nextRun(
    Left left,
    String? point,
  ) async {
    final why = 'killed at $point';
    final again = temp();
    left.files.restoreTo(again);
    final v = MemoryKeyVault()..values.addAll(left.vault);
    final keys = ProfileKeyStore(v, crypto);
    var next = await JsonProfilesFile('${again.path}${sep}profiles.json')
        .read();
    await finishInterrupted(again.path, next, keys, crypto, (r) async {
      next = next.put(r);
    });
    await cleanupOrphans(again.path, next, keys, telegram: OrphanSessions());
    final tg2 = BenchSession(left.channels)
      ..created = 10
      ..gone.addAll(left.gone)
      ..found = await foundIn(left.channels);
    final w = await signIn(
      wizard(tg2, again, keys, next, (r) => next = next.put(r)),
      tg2,
    );
    expect(w.problem, isNull, reason: why);
    // A listed profile opens: its MK is in the key store.
    for (final p in next.profiles) {
      final ring = await keys.loadMasters(p.id);
      expect(ring, isNotNull, reason: '$why: the MK of ${p.id}');
      ring?.dispose();
    }
    // No channel left silently.
    final listed = {for (final p in next.profiles) hexOf(p.storageId)};
    final shown = {for (final c in w.channels) c.chatId, ?w.target?.chatId};
    for (final MapEntry(key: id, value: ch) in left.channels.entries) {
      if (id == foreign) continue;
      if (tg2.deletedStorages.contains(id) || tg2.deleted.contains(id)) {
        continue;
      }
      final copies = {
        for (final m in ch.messages)
          if (m.fileName == keysFileName)
            hexOf(KeysFile.parse(ch.documents[m.id]!).storageId),
      };
      expect(
        (copies.isNotEmpty && listed.containsAll(copies)) ||
            (w.stage != FirstRunStage.done && shown.contains(id)),
        isTrue,
        reason: '$why: channel $id left silently',
      );
    }
    // Someone else's channel is never touched (rule 38).
    expect(
      shapeOf(left.channels[foreign]!),
      foreignShape,
      reason: '$why: the foreign channel',
    );
    expect(tg2.deletedStorages, isNot(contains(foreign)), reason: why);
    expect(tg2.deleted, isNot(contains(foreign)), reason: why);
    return (next, w, tg2, again);
  }

  test('first_run.delete_unfinished: «Удалить» of an unfinished channel '
      'killed after Telegram deleted it — the next search forgets its '
      'record; before, it is still shown as unfinished', () async {
    late FirstRun w;
    final points = await checkCrashPoints<Left>(
      operations: ['first_run.delete_unfinished'],
      sources: appSources(),
      setUp: () async {
        await freshAccount();
        for (final (id, password) in [(-400, 'один пароль'), (-402, 'два')]) {
          final ch = channels[id] = InMemoryChannelBackend(chatId: id);
          final s = await createStorage(
            crypto: crypto,
            channel: ch,
            password: pw(password),
            keysService: fastKeys(),
          );
          s.recoveryKey?.dispose();
          s.keys.dispose();
        }
        // A channel the account made, killed before its notice.
        channels[-401] = InMemoryChannelBackend(chatId: -401);
        File('${support.path}$sep${FirstRun.createdChannelsFile}')
            .writeAsStringSync('-401 777 test\n');
        tg.found = await foundIn(channels);
      },
      run: (r) async {
        w = await signIn(
          wizard(
            tg,
            support,
            ProfileKeyStore(vault, crypto),
            list,
            (p) => list = list.put(p),
          ),
          tg,
        );
        final c = w.channels.singleWhere((c) => c.chatId == -401);
        expect(c.kind, StorageChannelKind.unfinished);
        await w.deleteUnfinished(c);
        await until(() => !w.busy);
        if (!r.isKilled) {
          expect(w.channels.map((c) => c.chatId), isNot(contains(-401)));
        }
      },
      capture: capture,
      check: (left, point) async {
        final (next, w2, _, again) = await nextRun(left, point);
        expect(next.profiles, isEmpty);
        expect(w2.stage, FirstRunStage.storages, reason: '$point');
        final record = File('${again.path}$sep${FirstRun.createdChannelsFile}');
        if (left.gone.contains(-401)) {
          expect(record.existsSync(), isFalse, reason: 'forgotten ($point)');
        } else {
          expect(
            w2.channels.singleWhere((c) => c.chatId == -401).kind,
            StorageChannelKind.unfinished,
          );
        }
        w2.dispose();
      },
    );
    expect(points, ['first_run.delete_unfinished.deleted']);
  });

  test('first_run.start_over: «Начать заново» of a storage without a '
      'password killed at any point — the next run ends with one storage '
      'that opens, or shows the old one again (second-device screen); the '
      'old channel is never left silently', () async {
    late FirstRun w;
    final points = await checkCrashPoints<Left>(
      operations: ['first_run.start_over'],
      sources: appSources(),
      setUp: () async {
        await freshAccount();
        // Another device's storage without a password.
        final ch = channels[-400] = InMemoryChannelBackend(chatId: -400);
        final draft = prepareStorage(crypto: crypto, keysService: fastKeys());
        await createStorage(crypto: crypto, channel: ch, prepared: draft);
        tg.found = await foundIn(channels);
      },
      run: (r) async {
        w = await signIn(
          wizard(
            tg,
            support,
            ProfileKeyStore(vault, crypto),
            list,
            (p) => list = list.put(p),
          ),
          tg,
        );
        expect(w.stage, FirstRunStage.secondDevice);
        w.firstDeviceGone();
        await w.toStartOver();
        expect(w.stage, FirstRunStage.startOver);
        await w.startOver();
        await until(() => !w.busy);
        if (!r.isKilled) expect(w.stage, FirstRunStage.done);
      },
      capture: capture,
      check: (left, point) async {
        final (next, w2, _, _) = await nextRun(left, point);
        // (A storage already listed: the new wizard rests on the list.)
        if (next.profiles.isNotEmpty) {
          expect(next.profiles, hasLength(1), reason: '$point');
        } else {
          // The old storage is there and shown: «Начать заново» again.
          expect(left.channels, contains(-400), reason: '$point');
          expect(w2.stage, FirstRunStage.secondDevice, reason: '$point');
          expect(w2.target?.chatId, -400, reason: '$point');
          expect(next.profiles, isEmpty, reason: '$point');
        }
        if (point == null) {
          expect(left.gone, contains(-400));
          expect(next.profiles, hasLength(1));
        }
        w2.dispose();
      },
    );
    expect(points, [
      'first_run.start_over.asked',
      'first_run.start_over.deleted',
      'first_run.start_over.forgotten',
    ]);
  });

  test('first_run.resume (ПР-14): the pin of keys.bin failed, «Повторить» '
      'finishes the storage — killed there, the next run lists it with its '
      'MK or remakes it; one storage, no channel left silently', () async {
    late FirstRun w;
    final points = await checkCrashPoints<Left>(
      operations: ['first_run.resume'],
      sources: appSources(),
      setUp: () async {
        await freshAccount();
        tg
          ..failFirstKeysPin = true
          ..found = await foundIn(channels);
      },
      run: (r) async {
        w = await signIn(
          wizard(
            tg,
            support,
            ProfileKeyStore(vault, crypto),
            list,
            (p) => list = list.put(p),
          ),
          tg,
        );
        expect(w.stage, FirstRunStage.searchFailed);
        tg.found = await foundIn(channels);
        await w.findStorages();
        await until(
          () => !w.busy && (r.isKilled || w.stage == FirstRunStage.done),
        );
        if (!r.isKilled) expect(list.profiles, hasLength(1));
      },
      capture: capture,
      check: (left, point) async {
        final (next, w2, _, _) = await nextRun(left, point);
        expect(next.profiles, hasLength(1), reason: '$point');
        w2.dispose();
      },
    );
    expect(points, ['first_run.resume.found']);
  });

  test('first_run.cleanup (stage 3 review, В8): an orphan killed after its '
      'logout, before its folder went — the next start removes it; its '
      'session is logged out exactly once', () async {
    late Directory dir;
    late MemoryKeyVault v;
    late OrphanSessions t;
    final profile = 'profiles${sep}p-00000001';
    final points =
        await checkCrashPoints<(FilesCopy, Map<String, Uint8List>, int)>(
          operations: ['first_run.cleanup'],
          sources: appSources(),
          setUp: () async {
            dir = temp();
            v = MemoryKeyVault();
            t = OrphanSessions();
            Directory('${dir.path}$sep$profile${sep}tdlib')
                .createSync(recursive: true);
            File('${dir.path}$sep$profile$sep${FirstRun.unfinishedMarker}')
                .writeAsStringSync('');
            await ProfileKeyStore(
              v,
              crypto,
            ).tdlibKey('p-00000001', create: true);
          },
          run: (_) => cleanupOrphans(
            dir.path,
            ProfileList.empty,
            ProfileKeyStore(v, crypto),
            telegram: t,
          ),
          capture: () => (
            FilesCopy.of(dir),
            {
              for (final e in v.values.entries)
                e.key: Uint8List.fromList(e.value),
            },
            t.loggedOut,
          ),
          check: (left, point) async {
            final (files, vault, loggedOut) = left;
            final again = temp();
            files.restoreTo(again);
            final keys = ProfileKeyStore(
              MemoryKeyVault()..values.addAll(vault),
              crypto,
            );
            // TDLib drops its local session with the logout: a folder logged
            // out before the kill starts at the number.
            final t2 = OrphanSessions(
              step: loggedOut > 0 ? const LoginPhone() : const LoginReady(777),
            );
            await cleanupOrphans(
              again.path,
              ProfileList.empty,
              keys,
              telegram: t2,
            );
            expect(
              Directory('${again.path}$sep$profile').existsSync(),
              isFalse,
              reason: 'killed at $point',
            );
            expect(loggedOut + t2.loggedOut, 1, reason: 'killed at $point');
          },
        );
    expect(points, ['first_run.cleanup.logged_out']);
  });
}

Uint8List pw(String s) => Uint8List.fromList(utf8.encode(s));
