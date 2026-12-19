// The first-run controller on a fake Telegram (docs/ARCHITECTURE.md 10;
// requirements 1.1 ПР-14, 4.1, 8.4; CRYPTO_SPEC.md 4.1–4.4, 10).
//
// The flow of the owner's decisions of 17–18.12.2026: the login, the search
// for storages, then a new storage without a password (none found), its
// password (one with a password), the second-device screen (one without),
// or «Повторить» (a search cut short, finding В6).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/first_run/first_run.dart';
import 'package:mnemos/src/first_run/first_run_providers.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';
import 'package:sodium/sodium_sumo.dart';

import 'fakes.dart';

late CryptoPrimitives crypto;

KeysService fastKeys() => KeysService(
  crypto,
  opsLimit: KeysFormat.minOpsLimit,
  memLimitKiB: KeysFormat.minMemLimitKiB,
);

Uint8List pw(String s) => Uint8List.fromList(utf8.encode(s));

/// [FakeSession] with the hooks these tests need: the channel a
/// [createChannel] makes, a refused [deleteStorage], and a deleted channel
/// that cannot be opened any more (as in Telegram).
class ProbeSession extends FakeSession {
  ProbeSession(super.channels);

  /// Makes the backend of a channel [createChannel] creates.
  InMemoryChannelBackend Function(int chatId)? made;

  /// The next [deleteStorage] fails so (StorageFinder refuses: the owner
  /// changed, a copy changed on the server).
  Object? deleteFails;

  /// Ended in Telegram: TDLib answers every request with an error.
  void _alive() {
    if (step is LoginEnded) throw StateError('401 UNAUTHORIZED');
  }

  @override
  Future<int> createChannel() async {
    _alive();
    final id = await super.createChannel();
    final m = made;
    if (m != null) channels[id] = m(id);
    return id;
  }

  @override
  Future<StorageDeletion> deleteStorage(
    FoundChannel c, {
    Future<void> Function()? beforeDelete,
    bool keepChannel = false,
  }) async {
    final f = deleteFails;
    deleteFails = null;
    if (f != null) throw f;
    return super.deleteStorage(
      c,
      beforeDelete: beforeDelete,
      keepChannel: keepChannel,
    );
  }

  @override
  Future<ChannelBackend> channel(int chatId) async {
    _alive();
    if (deletedStorages.contains(chatId) && !channels.containsKey(chatId)) {
      throw const ChannelNotFound('the channel was deleted');
    }
    return super.channel(chatId);
  }
}

/// A channel whose `keys.bin` upload can be watched, held or failed.
class ProbeChannel extends InMemoryChannelBackend {
  ProbeChannel({required super.chatId});

  /// Called right before a document is sent.
  void Function(String fileName)? beforeDocument;

  /// Holds the upload until completed.
  Completer<void>? gate;

  /// The next upload fails so (the app killed while it ran).
  Object? failDocument;

  /// ПР-14: the next `keys.bin` is sent, then this is thrown instead of
  /// the answer (the answer was lost).
  Object? failAfterKeys;

  /// ПР-14: pinning the next `keys.bin` sent fails so.
  Object? failKeysPin;
  int? _keysToFail;

  @override
  Future<void> setPinned(int msgId, {required bool pinned}) async {
    final f = failKeysPin;
    if (f != null && msgId == _keysToFail) {
      failKeysPin = null;
      throw f;
    }
    return super.setPinned(msgId, pinned: pinned);
  }

  @override
  Future<SentMessage> sendDocumentMessage(
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) async {
    beforeDocument?.call(fileName);
    await gate?.future;
    final f = failDocument;
    failDocument = null;
    if (f != null) throw f;
    final sent = await super.sendDocumentMessage(
      fileName,
      bytes,
      caption: caption,
    );
    if (fileName == keysFileName) {
      _keysToFail = sent.id;
      final lost = failAfterKeys;
      failAfterKeys = null;
      if (lost != null) throw lost;
    }
    return sent;
  }
}

/// A key store whose MK writes can fail (a full or locked system store).
class TestVault implements KeyVault {
  final inner = MemoryKeyVault();
  Map<String, Uint8List> get values => inner.values;
  bool failMasters = false;

  bool hasMasters(String id) =>
      values.containsKey('${ProfileKeyStore.prefix(id)}mk.current');

  @override
  Future<Uint8List?> read(String name) => inner.read(name);
  @override
  Future<void> write(String name, Uint8List value) async {
    if (failMasters && name.contains('.mk.')) {
      throw const FileSystemException('the key store is full');
    }
    return inner.write(name, value);
  }

  @override
  Future<void> delete(String name) => inner.delete(name);
  @override
  Future<void> deletePrefix(String prefix) => inner.deletePrefix(prefix);
  @override
  Future<List<String>> names() => inner.names();
}

FoundChannel found(
  int chatId, {
  StorageChannelKind kind = StorageChannelKind.storage,
  bool owner = true,
  String? title,
  ChannelCheck check = ChannelCheck.fine,
}) => FoundChannel(
  chatId: chatId,
  title: title ?? 'Mnemos $chatId',
  kind: kind,
  isOwner: owner,
  check: check,
);

/// Every `keys.bin` copy in [ch], oldest first.
List<KeysFile> keysFiles(InMemoryChannelBackend ch) => [
  for (final m in ch.messages)
    if (m.fileName == keysFileName) KeysFile.parse(ch.documents[m.id]!),
];

void main() {
  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  late Directory support;
  late TestVault vault;
  late ProfileKeyStore keys;
  late ProbeSession tg;
  late Map<int, InMemoryChannelBackend> channels;
  final finished = <(ProfileRecord, bool)>[];
  final current = <String>[];

  FirstRun wizard({
    bool desktop = false,
    ProfileList existing = const ProfileList([]),
    FakeSessions? sessions,
    Future<void> Function(ProfileRecord r)? onFinish,
  }) => FirstRun(
    telegram: sessions ?? FakeSessions(tg),
    desktop: desktop,
    keys: keys,
    crypto: crypto,
    supportDir: support.path,
    existing: existing,
    keysService: fastKeys(),
    signedInPause: Duration.zero,
    finish: (r, s, {required newStorage, makeCurrent = true}) async {
      // ARCHITECTURE.md 10: the keys are in the system store before the
      // profile is listed.
      final ring = await keys.loadMasters(r.id);
      expect(ring, isNotNull);
      ring?.dispose();
      await onFinish?.call(r);
      finished.add((r, newStorage));
      if (makeCurrent) current.add(r.id);
    },
  );

  setUp(() async {
    support = await Directory.systemTemp.createTemp('mnemos_first_run');
    vault = TestVault();
    keys = ProfileKeyStore(vault, crypto);
    channels = {};
    tg = ProbeSession(channels);
    finished.clear();
    current.clear();
  });
  tearDown(() => support.delete(recursive: true));

  final sep = Platform.pathSeparator;
  String profileDir(String id) => '${support.path}${sep}profiles$sep$id';
  File createdStorages() =>
      File('${support.path}$sep${FirstRun.createdStoragesFile}');

  /// Begins (unless [begun]) and logs in; waits until [until] with nothing
  /// running.
  Future<FirstRun> signIn({
    FirstRunStage until = FirstRunStage.done,
    FirstRun? w,
    bool begun = false,
  }) async {
    w ??= wizard();
    if (!begun) await w.begin();
    expect(w.stage, FirstRunStage.login);
    await tg.submitPhone('+99966');
    await tg.submitCode('22222');
    await pumpUntil(() => w!.stage == until && !w.busy);
    return w;
  }

  /// A storage with [password] in channel [id].
  Future<OpenedStorage> withPassword(int id, String password) async {
    final ch = channels[id] ??= InMemoryChannelBackend(chatId: id);
    final made = await createStorage(
      crypto: crypto,
      channel: ch,
      password: pw(password),
      keysService: fastKeys(),
    );
    made.recoveryKey?.dispose();
    return made;
  }

  /// A storage without a password made by another device in channel [id]
  /// (CRYPTO-4.1-f); its keys stay with that device.
  Future<NewStorage> withoutPassword(int id) async {
    final ch = channels[id] ??= InMemoryChannelBackend(chatId: id);
    final draft = prepareStorage(crypto: crypto, keysService: fastKeys());
    await createStorage(crypto: crypto, channel: ch, prepared: draft);
    return draft;
  }

  /// The first device taps «Защитить» (CRYPTO-4.4-b): a new `keys.bin`
  /// without `pw_unset` replaces the pinned one.
  Future<void> protect(int id, NewStorage first, String password) async {
    final ch = channels[id]!;
    final next = fastKeys().changePassword(
      first.keysFile,
      first.keyRing,
      pw(password),
    );
    for (final m in [...ch.messages]) {
      if (m.fileName == keysFileName) await ch.setPinned(m.id, pinned: false);
    }
    final sent = await ch.sendDocumentMessage(keysFileName, next.encode());
    await ch.setPinned(sent.id, pinned: true);
  }

  /// The app starts again after being killed: what the start-up path runs
  /// (first_run_providers.dart: finishInterrupted, then cleanupOrphans
  /// when the wizard opens).
  Future<List<ProfileRecord>> restartApp([
    ProfileList list = const ProfileList([]),
  ]) async {
    final put = <ProfileRecord>[];
    await finishInterrupted(support.path, list, keys, crypto, (r) async {
      put.add(r);
    });
    var l = list;
    for (final r in put) {
      l = l.put(r);
    }
    await cleanupOrphans(support.path, l, keys, telegram: OrphanSessions());
    return put;
  }

  // ------------------------------------------------------------------
  group('after the login (requirements 8.4)', () {
    test('CRYPTO-4.1-f, CRYPTO-4.2-e: nothing found — a storage without a '
        'password at once, no question; MK and created-storages before '
        'keys.bin (CRYPTO_SPEC.md 10); the profile is listed last', () async {
      final events = <String>[];
      tg.made = (id) => ProbeChannel(chatId: id)
        ..beforeDocument = (name) {
          final id = profileDirId(support)!;
          events.add(
            '$name mk=${vault.hasMasters(id)} '
            'made=${createdStorages().existsSync()}',
          );
        };
      final w = await signIn();
      expect(w.stage, FirstRunStage.done);
      expect(events, ['keys.bin mk=true made=true']);
      expect(finished, hasLength(1));
      final (r, newStorage) = finished.single;
      expect(newStorage, isTrue);
      expect((r.chatId, r.userId, r.testDc), (-200, 777, true));
      expect(tg.created, 1);
      final ch = channels[-200]!;
      final file = keysFiles(ch).single;
      expect(file.passwordUnset, isTrue, reason: 'CRYPTO-4.1-f');
      expect(file.recoveryKeyUnseen, isTrue, reason: 'CRYPTO-4.2-e');
      expect(file.storageId, r.storageId);
      expect(
        await storagePasswordState(channel: ch),
        StoragePasswordState.unset,
      );
      // CRYPTO_SPEC.md 10: only a storage this device made is recreated,
      // and only until its profile is written (review of PR 64, В2).
      expect(createdStorages().existsSync(), isFalse);
      // Finished: no markers, the MK stays, the session is closed for the
      // profile's own client, not logged out.
      expect(vault.hasMasters(r.id), isTrue);
      for (final m in [FirstRun.unfinishedMarker, FirstRun.publishedMarker]) {
        expect(File('${profileDir(r.id)}$sep$m').existsSync(), isFalse);
      }
      expect((tg.closed, tg.loggedOut), (true, false));
      expect(w.leavesChannel, isFalse);
      expect(w.back(), WizardBack.ignored);
    });

    test('finding В6: a search cut short is an error with «Повторить», '
        'never «no storage → create a new one»', () async {
      tg.findFails = const StorageSearchIncomplete();
      final w = await signIn(until: FirstRunStage.searchFailed);
      expect(w.problem, FirstRunProblem.other);
      expect(w.creating, isFalse);
      expect(tg.created, 0);
      expect(finished, isEmpty);
      expect(createdStorages().existsSync(), isFalse);
      // Leaving from here is asked (it logs out).
      expect(w.back(), WizardBack.confirmLeave);
      // No network on «Повторить»: the same screen, said so.
      tg.findFails = const NetworkError('offline');
      await w.findStorages();
      expect(w.stage, FirstRunStage.searchFailed);
      expect(w.problem, FirstRunProblem.network);
      expect(tg.created, 0);
      // «Повторить» finishes: nothing in the account, a new storage.
      await w.findStorages();
      await pumpUntil(() => w.stage == FirstRunStage.done);
      expect(tg.created, 1);
      expect(finished.single.$2, isTrue);
    });

    test('FLOOD_WAIT on a step after the login is a wait with its end, '
        'not «no network» (stage 3 review, minor 3)', () async {
      tg.findFails = const FloodWait(90, 'searchChats');
      final before = DateTime.now();
      final w = await signIn(until: FirstRunStage.searchFailed);
      expect(w.problem, FirstRunProblem.wait);
      final left = w.waitUntil!.difference(before).inSeconds;
      expect(left, inInclusiveRange(89, 91));
      // Telegram did not say how long: a wait without a time.
      tg.findFails = const FloodWait(0);
      await w.findStorages();
      expect(w.problem, FirstRunProblem.wait);
      expect(w.waitUntil, isNull);
      expect(tg.created, 0);
    });

    test('finding В6: a found storage whose keys.bin cannot be read is not '
        '«nothing found»: nothing is created', () async {
      await withPassword(-400, 'password of A!');
      tg
        ..found = [found(-400)]
        ..failChannel = const NetworkError('offline');
      final w = await signIn(until: FirstRunStage.searchFailed);
      expect(w.problem, FirstRunProblem.network);
      expect(tg.created, 0);
      tg.failChannel = null;
      await w.findStorages();
      expect(w.stage, FirstRunStage.unlock);
      expect(w.target!.chatId, -400);
      await w.abandon();
    });

    test('one storage with a password: its password at once; a wrong one '
        'and wrong words are said, the right one opens it', () async {
      final made = await withPassword(-400, 'correct horse battery');
      tg.found = [found(-400)];
      final w = await signIn(until: FirstRunStage.unlock);
      expect(w.target!.chatId, -400);
      expect(w.place.phase, WizardPhase.storage);
      // Not from a list: leaving is asked.
      expect(w.back(), WizardBack.confirmLeave);
      await w.unlock(password: pw('wrong password!'));
      expect(
        (w.stage, w.problem),
        (FirstRunStage.unlock, FirstRunProblem.wrongPassword),
      );
      await w.unlock(words: ['abandon', 'ability']);
      expect(w.problem, FirstRunProblem.wrongRecoveryKey);
      final p = pw('correct horse battery');
      await w.unlock(password: p);
      expect(p.every((b) => b == 0), isTrue, reason: 'wiped');
      expect(w.stage, FirstRunStage.done);
      expect(w.createdHere, isFalse);
      final (r, newStorage) = finished.single;
      expect(newStorage, isFalse);
      expect(r.storageId, made.storageId);
      expect(r.name, 'Mnemos -400');
      expect(vault.hasMasters(r.id), isTrue);
      expect(tg.created, 0);
      made.keys.dispose();
    });

    test('a second tap on «Открыть» while it opens does nothing', () async {
      await withPassword(-400, 'correct horse battery');
      tg.found = [found(-400)];
      final w = await signIn(until: FirstRunStage.unlock);
      final first = w.unlock(password: pw('correct horse battery'));
      expect(w.stage, FirstRunStage.working);
      expect(w.back(), WizardBack.ignored);
      await w.unlock(password: pw('correct horse battery'));
      await first;
      expect(w.stage, FirstRunStage.done);
      expect(finished, hasLength(1));
    });

    test('8.4: «Создать новое хранилище» on the password screen makes a '
        'new one; nothing is deleted', () async {
      await withPassword(-400, 'correct horse battery');
      tg.found = [found(-400)];
      final w = await signIn(until: FirstRunStage.unlock);
      await w.createNew();
      expect(w.stage, FirstRunStage.done);
      expect(finished.single.$1.chatId, -200);
      expect(finished.single.$2, isTrue);
      expect(tg.deletedStorages, isEmpty);
      expect(keysFiles(channels[-400]!), hasLength(1));
    });

    test('CRYPTO-4.3-g: one copy with a password is enough — a planted copy '
        'with pw_unset does not hide the password field', () async {
      await withPassword(-400, 'correct horse battery');
      final planted = prepareStorage(crypto: crypto, keysService: fastKeys());
      final ch = channels[-400]!;
      final m = await ch.sendDocumentMessage(
        keysFileName,
        planted.keysFile.encode(),
      );
      await ch.setPinned(m.id, pinned: true);
      tg.found = [found(-400)];
      final w = await signIn(until: FirstRunStage.unlock);
      expect(w.passwordUnset(w.target!), isFalse);
      await w.abandon();
    });

    test('4.1: one storage without a password made elsewhere — the '
        'second-device screen; «Проверить снова» until «Защитить» on the '
        'first device, then its password', () async {
      final first = await withoutPassword(-400);
      tg.found = [found(-400)];
      final w = await signIn(until: FirstRunStage.secondDevice);
      expect(w.target!.chatId, -400);
      expect(w.passwordUnset(w.target!), isTrue);
      expect(tg.created, 0, reason: 'nothing is created');
      expect(tg.deletedStorages, isEmpty, reason: 'not ours: kept');
      expect(w.back(), WizardBack.confirmLeave);
      await w.checkAgain();
      expect(
        (w.stage, w.problem),
        (FirstRunStage.secondDevice, FirstRunProblem.stillNoPassword),
      );
      await protect(-400, first, 'correct horse battery');
      await w.checkAgain();
      expect(w.stage, FirstRunStage.unlock);
      expect(w.passwordUnset(w.target!), isFalse);
      await w.unlock(password: pw('correct horse battery'));
      expect(w.stage, FirstRunStage.done);
      expect(finished.single.$1.storageId, first.keysFile.storageId);
      expect(finished.single.$2, isFalse);
    });

    test(
      '«Проверить снова» without a network: said, the screen stays',
      () async {
        await withoutPassword(-400);
        tg.found = [found(-400)];
        final w = await signIn(until: FirstRunStage.secondDevice);
        tg.failChannel = const NetworkError('offline');
        await w.checkAgain();
        expect(
          (w.stage, w.problem),
          (FirstRunStage.secondDevice, FirstRunProblem.network),
        );
        expect(w.busy, isFalse);
        await w.abandon();
      },
    );

    test('8.4: an unfinished channel of this account (only the notice) is '
        'finished silently, no new channel', () async {
      final ch = channels[-500] = InMemoryChannelBackend(chatId: -500);
      final notice = await ch.sendText(storageNotice);
      await ch.setPinned(notice.id, pinned: true);
      tg.found = [found(-500, kind: StorageChannelKind.unfinished)];
      await signIn();
      expect(tg.created, 0);
      expect(finished.single.$1.chatId, -500);
      expect(ch.messages.where((m) => m.text == storageNotice), hasLength(1));
      expect(keysFiles(ch).single.passwordUnset, isTrue);
    });

    test('review of PR 102, finding 2 (SYNC-13-d): an unfinished channel '
        'that got a public name is not finished silently — keys.bin never '
        'goes there, a new private channel is made', () async {
      final ch = channels[-500] = InMemoryChannelBackend(chatId: -500);
      final notice = await ch.sendText(storageNotice);
      await ch.setPinned(notice.id, pinned: true);
      tg.found = [found(-500, kind: StorageChannelKind.unfinished)];
      tg.newStorageChecks[-500] = const NewStorageCheck(
        check: ChannelCheck(),
        isPublic: true,
        isEmpty: false,
      );
      await signIn();
      expect(tg.newStorageAsked, contains(-500));
      expect(keysFiles(ch), isEmpty, reason: 'nothing in the public channel');
      expect(tg.created, 1);
      expect(finished.single.$1.chatId, isNot(-500));
    });

    test(
      'SYNC-13-c: Telegram refuses a channel — the user picks one made '
      'by hand; an unfit one and one holding Mnemos data are refused',
      () async {
        tg
          ..restricted = true
          ..found = [
            found(
              -300,
              kind: StorageChannelKind.other,
              check: const ChannelCheck(autoDeleteSeconds: 86400),
            ),
            found(-301, kind: StorageChannelKind.other),
            found(-302, kind: StorageChannelKind.other),
          ];
        // -302 already holds a Mnemos file.
        final busyCh = channels[-302] = InMemoryChannelBackend(chatId: -302);
        await busyCh.sendDocumentMessage('${'ab' * 16}.0.mnm', Uint8List(8));
        final w = await signIn(until: FirstRunStage.storages);
        expect(w.problem, FirstRunProblem.cannotCreateChannel);
        expect(w.restricted, isTrue);
        expect(finished, isEmpty);
        await w.useChannel(tg.found[0]);
        expect(w.problem, FirstRunProblem.channelUnfit);
        await w.useChannel(tg.found[2]);
        expect(
          (w.stage, w.problem),
          (FirstRunStage.storages, FirstRunProblem.channelNotEmpty),
        );
        expect(keysFiles(busyCh), isEmpty);
        await w.useChannel(tg.found[1]);
        expect(w.stage, FirstRunStage.done);
        expect(finished.single.$1.chatId, -301);
        expect(keysFiles(channels[-301]!).single.passwordUnset, isTrue);
      },
    );

    test(
      '8.4: a list — storages with a password are checked, one without '
      'cannot be; it leads to the second-device screen, Back to the list',
      () async {
        await withPassword(-401, 'password of A!');
        await withoutPassword(-402);
        tg.found = [found(-401, title: 'A'), found(-402, title: 'B')];
        final w = await signIn(until: FirstRunStage.storages);
        expect(w.chosen, {-401});
        w.toggle(w.channels.last);
        expect(w.chosen, {-401}, reason: 'without a password: not checkable');
        w.connect(w.channels.last);
        expect(w.stage, FirstRunStage.secondDevice);
        expect(w.back(), WizardBack.stepped);
        expect(w.stage, FirstRunStage.storages);
        expect(w.target, isNull);
        expect(w.back(), WizardBack.confirmLeave);
        w.connectChosen();
        expect(
          (w.stage, w.target!.chatId, w.queueTotal),
          (FirstRunStage.unlock, -401, 1),
        );
        await w.unlock(password: pw('password of A!'));
        expect(w.stage, FirstRunStage.done);
        expect(finished.single.$1.chatId, -401);
      },
    );
  });

  // ------------------------------------------------------------------
  group('«Начать заново» (requirements 4.1, question 3 «б»)', () {
    Future<(FirstRun, NewStorage)> atStartOver({bool owner = true}) async {
      final first = await withoutPassword(-400);
      tg.found = [found(-400, owner: owner)];
      final w = await signIn(until: FirstRunStage.secondDevice);
      w.firstDeviceGone();
      expect(w.stage, FirstRunStage.firstDeviceGone);
      await w.toStartOver();
      expect(w.stage, FirstRunStage.startOver);
      return (w, first);
    }

    test('the copies are read again, the channel deleted, a new storage '
        'made the usual way; Back goes one screen at a time', () async {
      final (w, first) = await atStartOver();
      expect(w.back(), WizardBack.stepped);
      expect(w.stage, FirstRunStage.firstDeviceGone);
      expect(w.back(), WizardBack.stepped);
      expect(w.stage, FirstRunStage.secondDevice);
      // Only from its own screen (after the typed word).
      await w.startOver();
      expect(tg.deletedStorages, isEmpty);
      w.firstDeviceGone();
      await w.toStartOver();
      await w.startOver();
      expect(tg.deletedStorages, [-400]);
      expect(w.keptChannel, isNull);
      expect(w.stage, FirstRunStage.done);
      final r = finished.single.$1;
      expect((r.chatId, finished.single.$2), (-200, true));
      expect(r.storageId, isNot(first.keysFile.storageId));
    });

    test('a copy with a password appeared meanwhile: nothing is deleted, '
        'the password screen opens', () async {
      final (w, first) = await atStartOver();
      await protect(-400, first, 'correct horse battery');
      await w.startOver();
      expect(tg.deletedStorages, isEmpty);
      expect(tg.created, 0);
      expect((w.stage, w.target!.chatId), (FirstRunStage.unlock, -400));
      await w.unlock(password: pw('correct horse battery'));
      expect(w.stage, FirstRunStage.done);
      expect(finished.single.$1.storageId, first.keysFile.storageId);
    });

    test('the account does not own the channel: it is kept (the screen says '
        'how to delete it), a new storage is made', () async {
      final (w, _) = await atStartOver(owner: false);
      await w.startOver();
      expect(tg.deletedStorages, isEmpty);
      expect(w.keptChannel!.chatId, -400);
      expect(keysFiles(channels[-400]!), hasLength(1));
      expect(w.stage, FirstRunStage.done);
      expect(finished.single.$1.chatId, -200);
    });

    test('the deletion is refused (StorageFinder: owner or copies changed): '
        '«не удалось удалить», nothing created', () async {
      final (w, _) = await atStartOver();
      tg.deleteFails = StateError('the owner changed');
      await w.startOver();
      expect(
        (w.stage, w.problem),
        (FirstRunStage.startOver, FirstRunProblem.notDeleted),
      );
      expect(tg.created, 0);
      expect(finished, isEmpty);
      expect(keysFiles(channels[-400]!), hasLength(1));
      await w.abandon();
    });

    test(
      'the copies cannot be read again (no network): nothing deleted',
      () async {
        final (w, _) = await atStartOver();
        tg.failChannel = const NetworkError('offline');
        await w.startOver();
        expect(
          (w.stage, w.problem),
          (FirstRunStage.startOver, FirstRunProblem.network),
        );
        expect(tg.deletedStorages, isEmpty);
        expect(tg.created, 0);
        await w.abandon();
      },
    );
  });

  // ------------------------------------------------------------------
  group('silent recreation (CRYPTO_SPEC.md 10, created-storages)', () {
    Future<NewStorage> ours(int id) async {
      final d = await withoutPassword(id);
      createdStorages().writeAsStringSync(
        '${hexOf(d.keysFile.storageId)}\n',
        mode: FileMode.append,
      );
      return d;
    }

    test('ours, empty, without a password and its MK gone: deleted and '
        'made again without a word', () async {
      final old = await ours(-400);
      tg.found = [found(-400)];
      await signIn();
      expect(tg.deletedStorages, [-400]);
      expect(tg.created, 1);
      final r = finished.single.$1;
      expect(r.chatId, -200);
      expect(r.storageId, isNot(old.keysFile.storageId));
    });

    test('never silently: not made here, holding a file, or not owned — '
        'the second-device screen, nothing deleted', () async {
      // Made on another device.
      await withoutPassword(-400);
      tg.found = [found(-400)];
      var w = await signIn(until: FirstRunStage.secondDevice);
      await w.abandon();
      // Made here, but it holds a file now.
      channels.clear();
      await ours(-401);
      await channels[-401]!.sendDocumentMessage(
        '${'cd' * 16}.0.mnm',
        Uint8List(4),
      );
      tg = ProbeSession(channels)..found = [found(-401)];
      w = await signIn(until: FirstRunStage.secondDevice);
      await w.abandon();
      // Made here, empty, but the account is not the owner.
      channels.clear();
      await ours(-402);
      tg = ProbeSession(channels)..found = [found(-402, owner: false)];
      w = await signIn(until: FirstRunStage.secondDevice);
      expect(tg.deletedStorages, isEmpty);
      expect(finished, isEmpty);
      await w.abandon();
    });
  });

  // ------------------------------------------------------------------
  group('review A of PR 97, В2: created-channels', () {
    File record() => File('${support.path}$sep${FirstRun.createdChannelsFile}');

    /// A line of [FirstRun.createdChannelsFile] of the fake's account.
    String line(int chatId) => '$chatId 777 test';

    test('written when the channel is made, gone once the profile is '
        'listed', () async {
      // The channel is made, then the next request fails.
      tg.failChannel = const NetworkError('down');
      final w = await signIn(until: FirstRunStage.searchFailed);
      expect(record().readAsLinesSync(), [line(-200)]);
      tg.failChannel = null;
      await w.findStorages();
      await pumpUntil(() => w.stage == FirstRunStage.done && !w.busy);
      expect(tg.created, 1);
      expect(finished.single.$1.chatId, -200);
      expect(record().existsSync(), isFalse);
    });

    test('an empty channel only the record names gets the notice and is '
        'finished silently', () async {
      channels[-401] = InMemoryChannelBackend(chatId: -401);
      record().writeAsStringSync('${line(-401)}\n');
      tg.found = [found(-401, kind: StorageChannelKind.other)];
      await signIn();
      expect(tg.created, 0);
      expect(finished.single.$1.chatId, -401);
      final ch = channels[-401]!;
      expect(ch.messages.first.text, storageNotice);
      expect(keysFiles(ch), hasLength(1));
      expect(record().existsSync(), isFalse);
    });

    test('with other storages: on the list as unfinished; «Удалить» '
        'forgets it', () async {
      await withPassword(-400, 'один');
      await withPassword(-402, 'два');
      channels[-401] = InMemoryChannelBackend(chatId: -401);
      record().writeAsStringSync('${line(-401)}\n');
      tg.found = [
        found(-400),
        found(-402),
        found(-401, kind: StorageChannelKind.other),
      ];
      final w = await signIn(until: FirstRunStage.storages);
      final c = w.channels.singleWhere((c) => c.chatId == -401);
      expect(c.kind, StorageChannelKind.unfinished);
      expect(channels[-401]!.pinned, hasLength(1));
      await w.deleteUnfinished(c);
      expect(tg.deleted, [-401]);
      expect(record().existsSync(), isFalse);
      await w.abandon();
    });

    test('В4: the notice sent but not pinned is pinned, not sent again; '
        'the channel is finished silently', () async {
      final ch = channels[-401] = InMemoryChannelBackend(chatId: -401);
      await ch.sendText(storageNotice);
      record().writeAsStringSync('${line(-401)}\n');
      tg.found = [found(-401, kind: StorageChannelKind.other)];
      await signIn();
      expect(finished.single.$1.chatId, -401);
      expect(ch.messages.where((m) => m.text == storageNotice), hasLength(1));
      expect(keysFiles(ch), hasLength(1));
      expect(record().existsSync(), isFalse);
    });

    test('В5: content of the user, or other data — never touched, '
        'forgotten; not owned — left; gone or listed — forgotten; a line '
        'of another account stays', () async {
      // The user posted into the orphan channel.
      final user = channels[-401] = InMemoryChannelBackend(chatId: -401);
      await user.sendText('мои заметки');
      final data = channels[-405] = InMemoryChannelBackend(chatId: -405);
      await data.sendDocumentMessage('${'cd' * 16}.0.mnm', Uint8List(4));
      channels[-402] = InMemoryChannelBackend(chatId: -402);
      channels[-406] = InMemoryChannelBackend(chatId: -406);
      channels[-407] = InMemoryChannelBackend(chatId: -407);
      tg.gone.add(-403);
      record().writeAsStringSync(
        [
          line(-401),
          line(-402),
          line(-403),
          line(-404),
          line(-405),
          '-406 778 test',
          '-407 777 main',
        ].map((l) => '$l\n').join(),
      );
      tg.found = [
        found(-401, kind: StorageChannelKind.other),
        found(-402, kind: StorageChannelKind.other, owner: false),
        found(-405, kind: StorageChannelKind.other),
        found(-406, kind: StorageChannelKind.other),
        found(-407, kind: StorageChannelKind.other),
      ];
      final held = ProfileList.empty.put(
        ProfileRecord(
          id: 'p-00000404',
          name: 'Mnemos',
          chatId: -404,
          storageId: Uint8List(16),
          deviceId: Uint8List(16),
        ),
      );
      final w = wizard(existing: held);
      await w.begin();
      await tg.submitPhone('+99966');
      await tg.submitCode('22222');
      await pumpUntil(() => w.stage == FirstRunStage.done && !w.busy);
      // A new channel was made: none of these was finished.
      expect(finished.single.$1.chatId, -200);
      expect(user.messages.map((m) => m.text), ['мои заметки']);
      expect(keysFiles(user), isEmpty);
      expect(user.pinned, isEmpty);
      expect(data.pinned, isEmpty);
      for (final id in [-402, -406, -407]) {
        expect(channels[id]!.messages, isEmpty);
      }
      expect(record().readAsLinesSync().toSet(), {
        line(-402),
        '-406 778 test',
        '-407 777 main',
      });
    });
  });

  // ------------------------------------------------------------------
  group('review of PR 64', () {
    /// A copy of [first]'s `keys.bin` in a newer format (this version
    /// cannot read it), pinned in [id]: the first device on a newer app
    /// set a password.
    Future<void> newerCopy(int id, NewStorage first) async {
      final ch = channels[id]!;
      final b = Uint8List.fromList(first.keysFile.encode())..[9] += 1;
      final m = await ch.sendDocumentMessage(keysFileName, b);
      await ch.setPinned(m.id, pinned: true);
    }

    test('CRYPTO-4.3-g, requirements 4.1: a keys.bin copy it cannot read (a '
        'newer format) — «Начать заново» deletes nothing and opens the '
        'password screen; a search shows the password, not the '
        'second-device screen', () async {
      final first = await withoutPassword(-400);
      tg.found = [found(-400)];
      final w = await signIn(until: FirstRunStage.secondDevice);
      w.firstDeviceGone();
      await w.toStartOver();
      await newerCopy(-400, first);
      await w.startOver();
      expect(tg.deletedStorages, isEmpty);
      expect(tg.created, 0);
      expect(w.passwordStates[-400], StoragePasswordState.unknown);
      expect((w.stage, w.target!.chatId), (FirstRunStage.unlock, -400));
      await w.abandon();
      // A new search: the password screen at once.
      tg = ProbeSession(channels)..found = [found(-400)];
      final w2 = await signIn(until: FirstRunStage.unlock);
      expect(w2.passwordUnset(w2.target!), isFalse);
      // «Проверить снова» sends there too.
      expect(tg.deletedStorages, isEmpty);
      await w2.abandon();
    });

    test('CRYPTO-4.3-g: an unreadable copy in a channel of ours is never '
        'recreated silently', () async {
      final d = await withoutPassword(-400);
      createdStorages().writeAsStringSync('${hexOf(d.keysFile.storageId)}\n');
      await newerCopy(-400, d);
      tg.found = [found(-400)];
      final w = await signIn(until: FirstRunStage.unlock);
      expect(tg.deletedStorages, isEmpty);
      expect(tg.created, 0);
      await w.abandon();
    });

    test('CRYPTO-4.3-g: «Начать заново» with no keys.bin left deletes '
        'nothing', () async {
      await withoutPassword(-400);
      tg.found = [found(-400)];
      final w = await signIn(until: FirstRunStage.secondDevice);
      w.firstDeviceGone();
      await w.toStartOver();
      final ch = channels[-400]!;
      await ch.deleteMessages([
        for (final m in ch.messages)
          if (m.fileName == keysFileName) m.id,
      ]);
      await w.startOver();
      expect(w.problem, FirstRunProblem.notDeleted);
      expect(tg.deletedStorages, isEmpty);
      expect(tg.created, 0);
      await w.abandon();
    });

    test('CRYPTO-4.3-g: only copies of this storage count — a copy of '
        'another storage with a password does not hide the second-device '
        'screen', () async {
      await withoutPassword(-400);
      final other = prepareStorage(
        crypto: crypto,
        password: pw('password of B!'),
        keysService: fastKeys(),
      );
      addTearDown(other.keyRing.dispose);
      addTearDown(other.recoveryKey.dispose);
      await channels[-400]!.sendDocumentMessage(
        keysFileName,
        other.keysFile.encode(),
      );
      tg.found = [found(-400)];
      final w = await signIn(until: FirstRunStage.secondDevice);
      expect(w.passwordStates[-400], StoragePasswordState.unset);
      await w.abandon();
    });

    test('CRYPTO_SPEC.md 10: a post of the user in a channel of ours: never '
        'recreated silently', () async {
      final d = await withoutPassword(-400);
      createdStorages().writeAsStringSync('${hexOf(d.keysFile.storageId)}\n');
      await channels[-400]!.sendText('my notes');
      tg.found = [found(-400)];
      final w = await signIn(until: FirstRunStage.secondDevice);
      expect(tg.deletedStorages, isEmpty);
      expect(tg.created, 0);
      await w.abandon();
    });

    for (final (what, channel) in [
      (
        'the answer to keys.bin was lost',
        (int id) =>
            ProbeChannel(chatId: id)
              ..failAfterKeys = const NetworkError('offline'),
      ),
      (
        'pinning keys.bin failed',
        (int id) =>
            ProbeChannel(chatId: id)
              ..failKeysPin = const NetworkError('offline'),
      ),
    ]) {
      test('ПР-14: $what — «Повторить» finishes the storage it sent (its MK '
          'is here): no second-device screen, no «канал не пуст», one '
          'keys.bin, pinned', () async {
        tg.made = channel;
        final w = await signIn(until: FirstRunStage.searchFailed);
        expect(w.problem, FirstRunProblem.network);
        final ch = channels[-200]!;
        expect(keysFiles(ch), hasLength(1));
        // The search now finds the channel as a storage without a password.
        tg.found = [found(-200)];
        await w.findStorages();
        await pumpUntil(() => w.stage == FirstRunStage.done);
        expect(tg.created, 1);
        expect(tg.deletedStorages, isEmpty);
        final file = keysFiles(ch).single;
        expect(finished.single.$1.storageId, file.storageId);
        expect(finished.single.$2, isTrue);
        final k = ch.messages.firstWhere((m) => m.fileName == keysFileName);
        expect(await ch.pinnedMessages(), contains(k.id));
      });
    }

    test('ПР-14: «Создать новое хранилище» after keys.bin was sent finishes '
        'that storage too', () async {
      tg.made = (id) =>
          ProbeChannel(chatId: id)..failKeysPin = const NetworkError('offline');
      final w = await signIn(until: FirstRunStage.searchFailed);
      await w.createNew();
      await pumpUntil(() => w.stage == FirstRunStage.done);
      expect(keysFiles(channels[-200]!), hasLength(1));
      expect(tg.created, 1);
    });

    File inPlace() => File('${support.path}$sep${FirstRun.createdInPlaceFile}');

    test('В3: killed after keys.bin was published in a channel the user '
        'made (Telegram refused one), before its marker: the next run never '
        'deletes that channel — the storage is rebuilt in it', () async {
      tg
        ..restricted = true
        ..found = [found(-301, kind: StorageChannelKind.other)];
      final w = wizard();
      await w.begin();
      final id = profileDirId(support)!;
      // The marker cannot be written: as if killed right before it.
      Directory('${profileDir(id)}$sep${FirstRun.publishedMarker}')
          .createSync(recursive: true);
      await signIn(w: w, begun: true, until: FirstRunStage.storages);
      await w.useChannel(tg.found.single);
      await pumpUntil(() => !w.busy);
      final ch = channels[-301]!;
      final old = keysFiles(ch).single;
      expect(old.passwordUnset, isTrue);
      expect(finished, isEmpty);
      expect(createdStorages().existsSync(), isFalse, reason: 'not ours');
      expect(inPlace().readAsLinesSync(), [hexOf(old.storageId)]);
      w.dispose();
      expect(await restartApp(), isEmpty);
      expect(vault.hasMasters(id), isFalse, reason: 'no marker: MK removed');
      // The next run: Telegram still refuses a channel.
      tg = ProbeSession(channels)
        ..restricted = true
        ..found = [found(-301)];
      await signIn();
      expect(tg.deletedStorages, isEmpty);
      expect(tg.created, 0);
      final r = finished.single.$1;
      expect(r.chatId, -301);
      final now = keysFiles(ch).single;
      expect(r.storageId, now.storageId);
      expect(now.storageId, isNot(old.storageId));
      expect(ch.messages.where((m) => m.text == storageNotice), hasLength(1));
      final k = ch.messages.firstWhere((m) => m.fileName == keysFileName);
      expect(await ch.pinnedMessages(), contains(k.id));
      expect(inPlace().existsSync(), isFalse);
    });

    test('В3: a channel of the user listed in created-in-place but holding '
        'a post of the user is neither deleted nor rebuilt', () async {
      final d = await withoutPassword(-301);
      inPlace().writeAsStringSync('${hexOf(d.keysFile.storageId)}\n');
      await channels[-301]!.sendText('my notes');
      tg.found = [found(-301)];
      final w = await signIn(until: FirstRunStage.secondDevice);
      expect(tg.deletedStorages, isEmpty);
      expect(keysFiles(channels[-301]!), hasLength(1));
      await w.abandon();
    });

    for (final (what, post)
        in <(String, void Function(InMemoryChannelBackend))>[
          ('a photo', (c) => c.post(null, service: false)),
          (
            'a video with a caption',
            (c) => c.post(null, caption: 'x', service: false),
          ),
          ('a poll or a sticker', (c) => c.post(null, service: false)),
        ]) {
      test('В2: $what of the user in a channel of ours: never recreated '
          'silently', () async {
        final d = await withoutPassword(-400);
        createdStorages().writeAsStringSync('${hexOf(d.keysFile.storageId)}\n');
        post(channels[-400]!);
        tg.found = [found(-400)];
        final w = await signIn(until: FirstRunStage.secondDevice);
        expect(tg.deletedStorages, isEmpty);
        expect(tg.created, 0);
        await w.abandon();
      });
    }

    test('В2: Telegram service messages ("channel created") do not stop the '
        'silent recreation', () async {
      final d = await withoutPassword(-400);
      channels[-400]!.post(null); // messageSupergroupChatCreate
      createdStorages().writeAsStringSync('${hexOf(d.keysFile.storageId)}\n');
      tg.found = [found(-400)];
      await signIn();
      expect(tg.deletedStorages, [-400]);
      expect(createdStorages().existsSync(), isFalse);
    });

    test('В2: created-storages drops a storage a listed profile holds (a '
        'profile finished by finishInterrupted)', () async {
      final d = await withoutPassword(-400);
      final hex = hexOf(d.keysFile.storageId);
      createdStorages().writeAsStringSync('$hex\n');
      final held = ProfileList([
        ProfileRecord(
          id: 'p-00000001',
          name: 'Mnemos',
          chatId: -400,
          storageId: d.keysFile.storageId,
          deviceId: Uint8List(16),
          userId: 777,
          testDc: true,
        ),
      ]);
      tg.found = [found(-400)];
      await signIn(
        w: wizard(existing: held),
        until: FirstRunStage.storages,
      );
      expect(createdStorages().existsSync(), isFalse);
      expect(tg.deletedStorages, isEmpty);
    });

    // Owner's decision 5б of 18.12.2026: a channel with messages of the
    // user keeps them and itself; only the messages of Mnemos go.
    File startedOver() =>
        File('${support.path}$sep${FirstRun.startedOverFile}');

    /// A storage without a password in channel [id] among the user's own
    /// post and photo, with a journal record: the ids of the two.
    Future<(int, int)> amongPosts(int id, {InMemoryChannelBackend? ch}) async {
      if (ch != null) channels[id] = ch;
      await withoutPassword(id);
      final c = channels[id]!;
      final post = c.post('my own post');
      final photo = c.post(null, service: false);
      c.post('μj1:a journal record');
      return (post, photo);
    }

    Future<FirstRun> atKeptStartOver() async {
      tg.found = [found(-400)];
      final w = await signIn(until: FirstRunStage.secondDevice);
      w.firstDeviceGone();
      await w.toStartOver();
      expect(w.stage, FirstRunStage.startOver);
      expect(w.startOverKeepsChannel, isTrue);
      return w;
    }

    test('decision 5б: a channel with posts of the user — only the messages '
        'of Mnemos are deleted, the posts and the channel stay, a new '
        'storage is made in a new channel', () async {
      final (post, photo) = await amongPosts(-400);
      final w = await atKeptStartOver();
      await w.startOver();
      await pumpUntil(() => w.stage == FirstRunStage.done);
      expect(tg.deletedStorages, isEmpty);
      expect(tg.keptStorages, [-400]);
      expect(channels[-400]!.messages.map((m) => m.id), [post, photo]);
      expect(channels[-400]!.pinned, isEmpty);
      expect(tg.created, 1);
      expect(finished.single.$1.chatId, -200);
      expect(startedOver().existsSync(), isFalse);
    });

    test('decision 5б: a channel of Mnemos only is deleted whole, as '
        'before', () async {
      await withoutPassword(-400);
      tg.found = [found(-400)];
      final w = await signIn(until: FirstRunStage.secondDevice);
      w.firstDeviceGone();
      await w.toStartOver();
      expect(w.startOverKeepsChannel, isFalse);
      await w.startOver();
      await pumpUntil(() => w.stage == FirstRunStage.done);
      expect(tg.deletedStorages, [-400]);
      expect(tg.keptStorages, isEmpty);
      expect(startedOver().existsSync(), isFalse);
    });

    test('decision 5б: a password copy appears meanwhile — nothing is '
        'deleted, the password screen opens', () async {
      final ch = channels[-400] = InMemoryChannelBackend(chatId: -400);
      final first = prepareStorage(crypto: crypto, keysService: fastKeys());
      await createStorage(crypto: crypto, channel: ch, prepared: first);
      ch.post('my own post');
      final w = await atKeptStartOver();
      final before = ch.messages.length;
      await protect(-400, first, 'correct horse battery');
      await w.startOver();
      expect((w.stage, w.target!.chatId), (FirstRunStage.unlock, -400));
      expect(ch.messages, hasLength(before + 1));
      expect(ch.deleted, isEmpty);
      expect(tg.keptStorages, isEmpty);
      expect(tg.created, 0);
      expect(startedOver().existsSync(), isFalse);
      await w.abandon();
    });

    test('decision 5б, ПР-14: the answer of the first deletion (keys.bin and '
        'the notice) lost — «Повторить» deletes the rest, no check refuses '
        'a storage already gone', () async {
      final ch = LossyDeletes(chatId: -400)..loseAt = 1;
      final (post, photo) = await amongPosts(-400, ch: ch);
      final w = await atKeptStartOver();
      await w.startOver();
      expect(w.problem, FirstRunProblem.network);
      expect(w.stage, FirstRunStage.startOver);
      expect(keysFiles(ch), isEmpty);
      expect(ch.messages, hasLength(3), reason: 'the journal record is left');
      expect(startedOver().readAsStringSync().trim(), '-400');
      await w.startOver();
      await pumpUntil(() => w.stage == FirstRunStage.done);
      expect(ch.messages.map((m) => m.id), [post, photo]);
      expect(tg.created, 1);
      expect(finished.single.$1.chatId, -200);
      expect(startedOver().existsSync(), isFalse);
    });

    test('decision 5б, ПР-14: the app killed after keys.bin went, before the '
        'journal — the next search deletes the rest and makes the new '
        'storage', () async {
      final ch = LossyDeletes(chatId: -400)..failAt = 2;
      final (post, photo) = await amongPosts(-400, ch: ch);
      final w = await atKeptStartOver();
      await w.startOver();
      expect(w.problem, FirstRunProblem.other);
      expect(keysFiles(ch), isEmpty);
      expect(ch.messages, hasLength(3));
      // Killed: a new run, the channel no longer a storage.
      await w.abandon();
      tg = ProbeSession(channels)
        ..found = [found(-400, kind: StorageChannelKind.other)];
      final w2 = await signIn();
      expect(tg.finished, [-400]);
      expect(ch.messages.map((m) => m.id), [post, photo]);
      expect(tg.created, 1);
      expect(finished.single.$1.chatId, -200);
      expect(startedOver().existsSync(), isFalse);
      await w2.abandon();
    });

    test('decision 5б, ПР-14: the app killed after the checks, before any '
        'deletion — the next search leaves the storage as it is', () async {
      final ch = LossyDeletes(chatId: -400)..failAt = 1;
      await amongPosts(-400, ch: ch);
      final w = await atKeptStartOver();
      await w.startOver();
      expect(w.problem, FirstRunProblem.other);
      expect(ch.messages, hasLength(5));
      expect(startedOver().existsSync(), isTrue);
      await w.abandon();
      tg = ProbeSession(channels)..found = [found(-400)];
      final w2 = await signIn(until: FirstRunStage.secondDevice);
      expect(tg.finished, isEmpty);
      expect(ch.messages, hasLength(5));
      expect(startedOver().existsSync(), isFalse);
      await w2.abandon();
    });

    test('minor 2: «Начать заново» whose deleteChat answer was lost — '
        '«Повторить» takes the missing channel as deleted and makes the new '
        'storage', () async {
      await withoutPassword(-400);
      tg.found = [found(-400)];
      final w = await signIn(until: FirstRunStage.secondDevice);
      w.firstDeviceGone();
      await w.toStartOver();
      tg.loseDeleteAnswer = true;
      await w.startOver();
      expect(w.problem, FirstRunProblem.network);
      expect(w.stage, FirstRunStage.startOver);
      expect(tg.deletedStorages, [-400]);
      await w.startOver();
      await pumpUntil(() => w.stage == FirstRunStage.done);
      expect(tg.created, 1);
      expect(finished.single.$1.chatId, -200);
    });

    test('minor 2: a channel not found is NOT taken as deleted before this '
        'screen asked to delete it', () async {
      await withoutPassword(-400);
      tg.found = [found(-400)];
      final w = await signIn(until: FirstRunStage.secondDevice);
      w.firstDeviceGone();
      await w.toStartOver();
      tg.failChannel = const ChannelNotFound('Chat not found');
      await w.startOver();
      expect(w.stage, FirstRunStage.startOver);
      expect(w.problem, FirstRunProblem.other);
      expect(tg.created, 0);
      tg.failChannel = null;
      await w.abandon();
    });

    test('minor 2 (verifier): the first try failed on the network before '
        'deleteChat, then a copy is not found (deleted by «Защитить» on the '
        'first device) — nothing taken as deleted, no new storage', () async {
      final ch = channels[-400] = FlakyDownloads(chatId: -400);
      await withoutPassword(-400);
      tg.found = [found(-400)];
      final w = await signIn(until: FirstRunStage.secondDevice);
      w.firstDeviceGone();
      await w.toStartOver();
      // A network failure while the last check reads the copies.
      tg.deleteFails = const NetworkError('offline');
      await w.startOver();
      expect(w.problem, FirstRunProblem.network);
      expect(tg.deletedStorages, isEmpty);
      // The retry: a copy is gone (a message, not the chat).
      ch.failDownload = const ChannelNotFound('message has no document');
      await w.startOver();
      expect(w.stage, FirstRunStage.startOver);
      expect(w.problem, FirstRunProblem.other);
      expect(tg.created, 0);
      expect(tg.deletedStorages, isEmpty);
      await w.abandon();
    });

    test(
      'minor 2 (verifier): deleteChat asked but failed, the channel '
      'kept — a copy not found on the retry is not taken as deleted',
      () async {
        final ch = channels[-400] = FlakyDownloads(chatId: -400);
        await withoutPassword(-400);
        tg.found = [found(-400)];
        final w = await signIn(until: FirstRunStage.secondDevice);
        w.firstDeviceGone();
        await w.toStartOver();
        tg.deleteChatFails = const NetworkError('offline');
        await w.startOver();
        expect(w.problem, FirstRunProblem.network);
        expect(tg.deletedStorages, isEmpty);
        ch.failDownload = const ChannelNotFound('Message not found');
        await w.startOver();
        expect(w.stage, FirstRunStage.startOver);
        expect(w.problem, FirstRunProblem.other);
        expect(tg.created, 0);
        await w.abandon();
      },
    );

    test('В1, minor 5, minor 11: «Начать заново» when the history holds a '
        'copy with a password of another storage_id: the last check before '
        'deleteChat reads every copy — nothing deleted', () async {
      await withoutPassword(-400);
      tg.found = [found(-400)];
      final w = await signIn(until: FirstRunStage.secondDevice);
      w.firstDeviceGone();
      await w.toStartOver();
      final other = prepareStorage(
        crypto: crypto,
        password: pw('password of B!'),
        keysService: fastKeys(),
      );
      addTearDown(other.keyRing.dispose);
      addTearDown(other.recoveryKey.dispose);
      await channels[-400]!.sendDocumentMessage(
        keysFileName,
        other.keysFile.encode(),
      );
      await w.startOver();
      expect(w.problem, FirstRunProblem.notDeleted);
      expect(tg.deletedStorages, isEmpty);
      expect(tg.created, 0);
      await w.abandon();
    });

    test('«Начать заново» of the channel this run made: it is not reused '
        'after its deletion', () async {
      // The run made -200 but could not store the MK: nothing published.
      vault.failMasters = true;
      final w = await signIn(until: FirstRunStage.searchFailed);
      expect(w.leavesChannel, isTrue);
      vault.failMasters = false;
      // Meanwhile -200 holds a storage without a password of another
      // device.
      final other = prepareStorage(crypto: crypto, keysService: fastKeys());
      await createStorage(
        crypto: crypto,
        channel: channels[-200]!,
        prepared: other,
        reuseNotice: true,
      );
      tg.found = [found(-200)];
      await w.findStorages();
      expect(w.stage, FirstRunStage.secondDevice);
      w.firstDeviceGone();
      await w.toStartOver();
      await w.startOver();
      expect(tg.deletedStorages, [-200]);
      await pumpUntil(() => w.stage == FirstRunStage.done);
      expect(finished.single.$1.chatId, -201);
      expect(tg.created, 2);
    });
  });

  // ------------------------------------------------------------------
  group('errors, Back and interruption (ПР-14, ARCHITECTURE.md 10)', () {
    test('a failed creation never hangs; «Повторить» reuses the channel it '
        'made', () async {
      tg.failChannel = const NetworkError('offline');
      final w = await signIn(until: FirstRunStage.searchFailed);
      expect(w.problem, FirstRunProblem.network);
      expect(w.creating, isTrue, reason: '«Не удалось создать»');
      expect(w.leavesChannel, isTrue);
      tg.failChannel = StateError('TDLib said no');
      await w.findStorages();
      expect(
        (w.stage, w.problem),
        (FirstRunStage.searchFailed, FirstRunProblem.other),
      );
      expect(w.busy, isFalse);
      tg.failChannel = null;
      await w.findStorages();
      await pumpUntil(() => w.stage == FirstRunStage.done);
      expect(tg.created, 1, reason: 'one channel «Mnemos», not three');
      expect(w.leavesChannel, isFalse);
    });

    test('the MK cannot be stored: nothing is published; «Повторить» '
        'publishes one keys.bin', () async {
      vault.failMasters = true;
      final w = await signIn(until: FirstRunStage.searchFailed);
      expect(w.problem, FirstRunProblem.other);
      expect(keysFiles(channels[-200]!), isEmpty);
      expect(createdStorages().existsSync(), isFalse);
      vault.failMasters = false;
      await w.findStorages();
      await pumpUntil(() => w.stage == FirstRunStage.done);
      expect(keysFiles(channels[-200]!), hasLength(1));
      expect(tg.created, 1);
    });

    test('«Назад» while «Готовим хранилище…» does nothing; the storage is '
        'finished', () async {
      final gate = Completer<void>();
      tg.made = (id) => ProbeChannel(chatId: id)..gate = gate;
      final w = wizard();
      await w.begin();
      await tg.submitPhone('+99966');
      await tg.submitCode('22222');
      await pumpUntil(() => w.stage == FirstRunStage.working && w.busy);
      expect(w.back(), WizardBack.ignored);
      expect(w.stage, FirstRunStage.working);
      gate.complete();
      await pumpUntil(() => w.stage == FirstRunStage.done);
      expect(finished, hasLength(1));
      expect(w.back(), WizardBack.ignored);
    });

    test('the profile cannot be listed: «Повторить» writes it; Back does '
        'nothing meanwhile (the storage exists)', () async {
      var fail = true;
      final w = wizard(
        onFinish: (r) async {
          if (fail) throw const FileSystemException('disk full');
        },
      );
      await signIn(w: w, until: FirstRunStage.working);
      expect(w.problem, FirstRunProblem.other);
      expect(w.profileWritten, isFalse);
      expect(w.back(), WizardBack.ignored);
      fail = false;
      await w.retryWrite();
      expect(w.stage, FirstRunStage.done);
      expect(finished, hasLength(1));
      expect(tg.created, 1);
    });

    test(
      'killed after the MK was written, before keys.bin: the next start '
      'removes the orphan and its MK; the next run finishes the channel',
      () async {
        tg.made = (id) =>
            ProbeChannel(chatId: id)
              ..failDocument = const FileSystemException('killed');
        final w = await signIn(until: FirstRunStage.searchFailed);
        final id = profileDirId(support)!;
        expect(vault.hasMasters(id), isTrue);
        final ch = channels[-200]!;
        expect(keysFiles(ch), isEmpty);
        final pinned = await ch.getMessages(await ch.pinnedMessages());
        expect(
          storageKindOf(pinned.whereType<ChannelEntry>()),
          StorageChannelKind.unfinished,
          reason: 'only the notice: «недостроенный»',
        );
        w.dispose(); // killed: nothing else runs
        expect(await restartApp(), isEmpty);
        expect(Directory(profileDir(id)).existsSync(), isFalse);
        expect(vault.hasMasters(id), isFalse);
        // The next first run: the unfinished channel is finished silently.
        tg = ProbeSession(channels)
          ..created = 1
          ..found = [found(-200, kind: StorageChannelKind.unfinished)];
        await signIn();
        expect(tg.created, 1, reason: 'no new channel');
        expect(finished.single.$1.chatId, -200);
        expect(ch.messages.where((m) => m.text == storageNotice), hasLength(1));
        expect(keysFiles(ch), hasLength(1));
      },
    );

    test('killed after keys.bin was published, before its marker: the next '
        'start removes the orphan; the next run recreates the storage '
        'silently (created-storages)', () async {
      final w = wizard();
      await w.begin();
      final id = profileDirId(support)!;
      // The marker cannot be written: as if killed right before it.
      Directory('${profileDir(id)}$sep${FirstRun.publishedMarker}')
          .createSync(recursive: true);
      await signIn(w: w, begun: true, until: FirstRunStage.searchFailed);
      final old = keysFiles(channels[-200]!).single;
      expect(old.passwordUnset, isTrue);
      expect(finished, isEmpty);
      w.dispose();
      expect(await restartApp(), isEmpty);
      expect(Directory(profileDir(id)).existsSync(), isFalse);
      expect(vault.hasMasters(id), isFalse);
      tg = ProbeSession(channels)
        ..created = 1
        ..found = [found(-200)];
      await signIn();
      expect(tg.deletedStorages, [-200]);
      final r = finished.single.$1;
      expect(r.chatId, -201);
      expect(r.storageId, isNot(old.storageId));
    });

    test('the marker write failed after keys.bin was published, then '
        '«Повторить» in the same run: the storage is finished, never '
        'recreated — its MK is on the device (CRYPTO_SPEC.md 10)', () async {
      final w = wizard();
      await w.begin();
      final id = profileDirId(support)!;
      final block = Directory(
        '${profileDir(id)}$sep${FirstRun.publishedMarker}',
      )..createSync(recursive: true);
      await signIn(w: w, begun: true, until: FirstRunStage.searchFailed);
      expect(keysFiles(channels[-200]!), hasLength(1));
      block.deleteSync();
      // What the real search now finds: our empty storage without a
      // password (created-storages lists it).
      tg.found = [found(-200)];
      await w.findStorages();
      await pumpUntil(() => !w.busy && w.stage != FirstRunStage.working);
      expect(tg.deletedStorages, isEmpty);
      expect(tg.created, 1);
      expect(w.stage, FirstRunStage.done);
      final r = finished.single.$1;
      final file = keysFiles(channels[-200]!).single;
      expect(r.chatId, -200);
      expect(r.storageId, file.storageId);
      expect(vault.hasMasters(r.id), isTrue);
    });

    test('killed after keys.bin and its marker, before the profile was '
        'listed: finishInterrupted lists it with its accepted keys; '
        'cleanupOrphans never takes it', () async {
      final w = wizard(
        onFinish: (r) async => throw const FileSystemException('killed'),
      );
      await signIn(w: w, until: FirstRunStage.working);
      final id = profileDirId(support)!;
      final marker = File('${profileDir(id)}$sep${FirstRun.publishedMarker}');
      expect(marker.existsSync(), isTrue);
      w.dispose();
      // The wizard's own clean-up first (any order is safe).
      await cleanupOrphans(
        support.path,
        const ProfileList([]),
        keys,
        telegram: OrphanSessions(),
      );
      expect(marker.existsSync(), isTrue);
      expect(vault.hasMasters(id), isTrue);
      final put = await restartApp();
      expect(put, hasLength(1));
      final r = put.single;
      final ch = channels[-200]!;
      final bytes =
          ch.documents[ch.messages
              .firstWhere((m) => m.fileName == keysFileName)
              .id]!;
      expect((r.id, r.chatId, r.userId, r.testDc), (id, -200, 777, true));
      expect(r.storageId, KeysFile.parse(bytes).storageId);
      expect(r.loginKeys!.hash, keysFileHash(crypto, bytes));
      expect(
        r.loginKeys!.flags,
        KeysFormat.flagPwUnset | KeysFormat.flagRkUnseen,
      );
      expect(r.loginKeys!.keyVersion, 1);
      expect(vault.hasMasters(id), isTrue, reason: 'never its MK removed');
      expect(marker.existsSync(), isFalse);
      expect(
        File('${profileDir(id)}$sep${FirstRun.unfinishedMarker}').existsSync(),
        isFalse,
      );
      expect(Directory(profileDir(id)).existsSync(), isTrue);
      // Once listed, a second start does nothing.
      expect(await restartApp(ProfileList([r])), isEmpty);
    });

    test('the wizard opened at start with no other profile (firstRunProvider) '
        'lists a profile killed after its marker before anything else; '
        'its storage is never searched for or recreated', () async {
      final w = wizard(
        onFinish: (r) async => throw const FileSystemException('killed'),
      );
      await signIn(w: w, until: FirstRunStage.working);
      final id = profileDirId(support)!;
      w.dispose();
      final file = MemoryProfilesFile();
      final starts = FakeSessions(tg);
      final container = ProviderContainer(
        overrides: [
          telegramSessionsProvider.overrideWithValue(starts),
          supportDirProvider.overrideWithValue(support.path),
          cryptoProvider.overrideWith((ref) async => crypto),
          keyVaultProvider.overrideWithValue(vault),
          profilesFileProvider.overrideWithValue(file),
          firstRunKeysServiceProvider.overrideWithValue(fastKeys()),
        ],
      );
      addTearDown(container.dispose);
      final sub = container.listen(firstRunProvider.future, (_, _) {});
      final again = await sub.read();
      expect(file.list.profiles.map((p) => p.id), [id]);
      expect(file.list.defaultId, id);
      expect(file.list.profiles.single.chatId, -200);
      expect(vault.hasMasters(id), isTrue);
      expect(Directory(profileDir(id)).existsSync(), isTrue);
      expect(
        File('${profileDir(id)}$sep${FirstRun.publishedMarker}').existsSync(),
        isFalse,
      );
      expect(again.adding, isTrue);
      expect(tg.deletedStorages, isEmpty);
      sub.close();
    });

    test('an unreadable marker: kept as it is, its MK never removed', () async {
      final dir = Directory(profileDir('p-0000abcd'))
        ..createSync(recursive: true);
      // Its MK is here (without one the folder goes: review of PR 64, В7,
      // published_folder_test.dart).
      final ring = KeyRing(crypto, currentVersion: 1)
        ..addMaster(1, crypto.randomKey());
      await keys.saveMasters('p-0000abcd', ring, strict: false);
      ring.dispose();
      File('${dir.path}$sep${FirstRun.unfinishedMarker}').writeAsStringSync('');
      File('${dir.path}$sep${FirstRun.publishedMarker}')
          .writeAsStringSync('{not json');
      expect(await restartApp(), isEmpty);
      expect(dir.existsSync(), isTrue);
      expect(vault.hasMasters('p-0000abcd'), isTrue);
    });

    test('left (Back, closed) after keys.bin was published, before the '
        'profile was listed: the session is kept, not logged out; the next '
        'start lists the profile', () async {
      final w = wizard(
        onFinish: (r) async => throw const FileSystemException('disk full'),
      );
      await signIn(w: w, until: FirstRunStage.working);
      final id = profileDirId(support)!;
      await w.abandon();
      expect((tg.closed, tg.loggedOut), (true, false));
      expect(Directory(profileDir(id)).existsSync(), isTrue);
      expect(vault.hasMasters(id), isTrue);
      final put = await restartApp();
      expect(put.single.id, id);
    });

    test('left on the second-device screen: logged out, the unfinished '
        'profile removed, nothing deleted in Telegram', () async {
      await withoutPassword(-400);
      tg.found = [found(-400)];
      final w = await signIn(until: FirstRunStage.secondDevice);
      final id = profileDirId(support)!;
      await w.abandon();
      expect(w.stage, FirstRunStage.welcome);
      expect((tg.closed, tg.loggedOut), (true, true));
      expect(Directory(profileDir(id)).existsSync(), isFalse);
      expect(vault.values, isEmpty);
      expect(tg.deletedStorages, isEmpty);
      expect(keysFiles(channels[-400]!), hasLength(1));
    });

    test('a written profile survives leaving the wizard: only its session '
        'is closed, nothing logged out or removed', () async {
      final w = await signIn();
      final id = finished.single.$1.id;
      await w.abandon();
      expect((tg.closed, tg.loggedOut), (true, false));
      expect(Directory(profileDir(id)).existsSync(), isTrue);
      expect(vault.hasMasters(id), isTrue);
    });

    /// «Прервать» while the storages are searched; the search answers
    /// [early]: right after the tap, else once leaving is done.
    Future<void> leaveDuringSearch({required bool early}) async {
      final gate = tg.findGate = Completer<void>();
      final w = wizard();
      await w.begin();
      final id = profileDirId(support)!;
      expect(await keys.tdlibKey(id), hasLength(32));
      await tg.submitPhone('+99966');
      await tg.submitCode('22222');
      await pumpUntil(() => w.busy);
      final leaving = w.abandon();
      if (early) gate.complete();
      await leaving;
      if (!early) gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(tg.loggedOut, isTrue);
      expect(Directory(profileDir(id)).existsSync(), isFalse);
      expect(vault.values, isEmpty);
      expect(w.stage, FirstRunStage.welcome);
      expect(tg.created, 0, reason: 'nothing made after leaving');
    }

    test('«Прервать» while the storages are searched: logged out, the '
        'unfinished profile removed, nothing made', () async {
      await leaveDuringSearch(early: false);
    });

    test(
      '«Прервать» while the storages are searched, the search answering '
      'at once: nothing made after leaving',
      () => leaveDuringSearch(early: true),
    );
  });

  // ------------------------------------------------------------------
  group('the login (8.4)', () {
    test('the login ways in their order; the number on a phone, the QR '
        'code on a PC', () {
      final phone = wizard();
      final pc = wizard(desktop: true);
      expect(phone.loginMethods, [LoginMethod.phone, LoginMethod.qr]);
      expect(pc.loginMethods, [LoginMethod.qr, LoginMethod.phone]);
      phone.dispose();
      pc.dispose();
    });

    test(
      'Back inside the login: the number → the cards, «Изменить» → the '
      'code; then leaving is asked; on the welcome screen the app closes',
      () async {
        final w = wizard();
        expect(w.back(), WizardBack.exitApp);
        await w.begin();
        expect(w.back(), WizardBack.confirmLeave);
        w.chooseLogin(LoginMethod.phone);
        expect(w.back(), WizardBack.stepped);
        expect(w.loginMethod, isNull);
        w.changePhone();
        expect(w.back(), WizardBack.stepped);
        expect(w.changingPhone, isFalse);
        await w.abandon();
        w.dispose();
      },
    );

    test('the session ended in Telegram before the storage exists: back to '
        'the login screen, which starts over', () async {
      await withoutPassword(-400);
      tg.found = [found(-400)];
      final w = await signIn(until: FirstRunStage.secondDevice);
      tg.emit(const LoginEnded());
      await Future<void>.delayed(Duration.zero);
      expect(w.stage, FirstRunStage.login);
      tg.step = const LoginPhone();
      await w.restart();
      expect(w.stage, FirstRunStage.login);
      expect(tg.closed, isTrue);
      await w.abandon();
    });

    test(
      'review of D4: «Начать заново» tapped twice makes one new session',
      () async {
        final sessions = FakeSessions(tg);
        final w = wizard(sessions: sessions);
        await w.begin();
        tg.emit(const LoginEnded());
        await Future.wait([w.restart(), w.restart()]);
        expect(sessions.starts, 2, reason: 'the first and one restart');
        expect(w.stage, FirstRunStage.login);
        await w.abandon();
        w.dispose();
      },
    );

    test('review of D4: ended in Telegram while the storages are searched: '
        'the login screen once the request ends', () async {
      final w = wizard();
      await w.begin();
      await tg.submitPhone('+99966');
      final gate = tg.findGate = Completer<void>();
      await tg.submitCode('22222');
      await pumpUntil(() => w.busy);
      tg.emit(const LoginEnded());
      await Future<void>.delayed(Duration.zero);
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await pumpUntil(() => !w.busy);
      expect(w.stage, FirstRunStage.login);
      expect(finished, isEmpty);
      await w.abandon();
      w.dispose();
    });
  });

  test('stage 3 review, minor of «Мастер и профили»: a session ended in '
      'Telegram right as keys.bin goes out still saves the storage it '
      'published (the account id is kept from the login, not read from the '
      'ended session)', () async {
    tg.made = (id) =>
        ProbeChannel(chatId: id)
          ..beforeDocument = (name) => tg.emit(const LoginEnded());
    final w = await signIn();
    expect(tg.created, 1);
    expect(finished, hasLength(1));
    expect(finished.single.$1.userId, 777);
    await w.abandon();
    w.dispose();
  });

  // ------------------------------------------------------------------
  group('4d-2: several storages at once', () {
    /// Storages -401 «A», -402 «B», -403 «C» in the account, each with the
    /// password «password of X!».
    Future<FirstRun> atList(
      FakeSessions sessions, {
      Future<void> Function(ProfileRecord r)? onFinish,
    }) async {
      for (final (id, t) in [(-401, 'A'), (-402, 'B'), (-403, 'C')]) {
        (await withPassword(id, 'password of $t!')).keys.dispose();
      }
      tg.found = [
        for (final (id, t) in [(-401, 'A'), (-402, 'B'), (-403, 'C')])
          found(id, title: t),
      ];
      final w = wizard(sessions: sessions, onFinish: onFinish);
      return signIn(w: w, until: FirstRunStage.storages);
    }

    List<String> profileDirs() =>
        Directory('${support.path}${sep}profiles')
            .listSync()
            .map((e) => e.uri.pathSegments.where((s) => s.isNotEmpty).last)
            .toList();

    test('all are checked; a password for each in turn, «Подключить '
        'позже» puts one off; each its own profile and TDLib client, '
        'logged in by its own ordinary login', () async {
      final sessions = FakeSessions(tg);
      final w = await atList(sessions);
      expect(w.chosen, {-401, -402, -403});
      w.connectChosen();
      expect((w.stage, w.target!.chatId), (FirstRunStage.unlock, -401));
      expect((w.queuePlace, w.queueTotal), (1, 3));
      await w.unlock(password: pw('password of A!'));
      // The first is written at once and becomes the current profile.
      expect(finished.single.$1.name, 'A');
      expect(current, [finished.single.$1.id]);
      expect((w.stage, w.target!.chatId), (FirstRunStage.unlock, -402));
      expect(w.queuePlace, 2);
      // Written already: Back does not undo it; «позже» is the way.
      expect(w.back(), WizardBack.ignored);
      await w.unlock(password: pw('password of A!'));
      expect(w.problem, FirstRunProblem.wrongPassword);
      expect(w.stage, FirstRunStage.unlock);
      await w.later();
      expect((w.stage, w.target!.chatId), (FirstRunStage.unlock, -403));
      await w.unlock(password: pw('password of C!'));
      expect(w.stage, FirstRunStage.extraLogin);
      final extra = sessions.extras.single;
      await extra.submitPhone('+99966');
      await extra.submitCode('22222');
      await pumpUntil(() => w.stage == FirstRunStage.done);
      expect(finished, hasLength(2));
      final c = finished.last.$1;
      expect((c.name, c.chatId, c.userId, c.testDc), ('C', -403, 777, true));
      expect(current, hasLength(1), reason: 'only the first is current');
      expect(c.id, isNot(finished.first.$1.id));
      expect(await keys.loadMasters(c.id), isNotNull);
      // Its own client in its own folder, closed (not logged out) for the
      // profile to open later.
      expect((extra.closed, extra.loggedOut), (true, false));
      expect(
        sessions.extraDirs.single,
        endsWith('profiles$sep${c.id}${sep}tdlib'),
      );
      expect(
        File('${profileDir(c.id)}$sep${FirstRun.unfinishedMarker}')
            .existsSync(),
        isFalse,
      );
      expect(w.connected.map((c) => c.title), ['A', 'C']);
      expect(w.deferred.map((c) => c.title), ['B']);
      expect(w.failed, isEmpty);
      await w.abandon();
    });

    test('a further client that fails to start leaves nothing: the storage '
        'is put off as failed', () async {
      final sessions = FakeSessions(tg)
        ..extraStartFails = const FileSystemException('no room');
      final w = await atList(sessions);
      w.toggle(w.channels.last);
      w.connectChosen();
      await w.unlock(password: pw('password of A!'));
      await w.unlock(password: pw('password of B!'));
      await pumpUntil(() => w.stage == FirstRunStage.done);
      expect(w.failed.map((c) => c.title), ['B']);
      expect(finished, hasLength(1));
      expect(profileDirs(), [finished.single.$1.id]);
      await w.abandon();
    });

    test('a further storage logs in by itself: the login screen for its '
        'own client', () async {
      final sessions = FakeSessions(tg);
      final w = await atList(sessions);
      w.toggle(w.channels.last);
      w.connectChosen();
      await w.unlock(password: pw('password of A!'));
      await w.unlock(password: pw('password of B!'));
      expect(w.stage, FirstRunStage.extraLogin);
      expect(w.extraTarget!.title, 'B');
      final extra = sessions.extras.single;
      expect(w.session, same(extra), reason: 'the login screen drives it');
      expect(w.place.phase, WizardPhase.login);
      // The phone card, then Back: the cards again, still this login.
      w.chooseLogin(LoginMethod.phone);
      expect(w.back(), WizardBack.stepped);
      expect(w.stage, FirstRunStage.extraLogin);
      await extra.submitPhone('+99966');
      await extra.submitCode('22222');
      await pumpUntil(() => w.stage == FirstRunStage.done);
      expect(finished.map((f) => f.$1.name), ['A', 'B']);
      expect(current, [finished.first.$1.id]);
      expect((extra.closed, extra.loggedOut), (true, false));
      expect(w.connected.map((c) => c.title), ['A', 'B']);
      await w.abandon();
    });

    test('another account is refused and logged out; '
        '«Подключить позже» drops the started client', () async {
      final sessions = FakeSessions(tg);
      final w = await atList(sessions);
      w.connectChosen();
      await w.unlock(password: pw('password of A!'));
      await w.unlock(password: pw('password of B!'));
      final other = sessions.extras.single;
      other.emit(const LoginReady(555));
      await pumpUntil(() => w.stage == FirstRunStage.unlock);
      expect(w.problem, FirstRunProblem.otherAccount);
      expect((other.closed, other.loggedOut), (true, true));
      expect(w.failed.map((c) => c.title), ['B']);
      await w.unlock(password: pw('password of C!'));
      expect(w.stage, FirstRunStage.extraLogin);
      await w.later();
      expect(sessions.extras.last.closed, isTrue);
      await pumpUntil(() => w.stage == FirstRunStage.done);
      expect(w.deferred.map((c) => c.title), ['C']);
      expect(finished, hasLength(1));
      expect(profileDirs(), [finished.single.$1.id]);
      await w.abandon();
    });

    test('abandoned during a further login: its client logs out and its '
        'folder goes; the written profile stays', () async {
      final sessions = FakeSessions(tg);
      final w = await atList(sessions);
      w.connectChosen();
      await w.unlock(password: pw('password of A!'));
      await w.unlock(password: pw('password of B!'));
      expect(w.stage, FirstRunStage.extraLogin);
      await w.abandon();
      expect(sessions.extras.single.closed, isTrue);
      expect(profileDirs(), [finished.single.$1.id]);
    });

    test('a failure after the further login (the list not written) logs '
        'its client out and removes its folder and keys', () async {
      final sessions = FakeSessions(tg);
      final w = await atList(
        sessions,
        onFinish: (r) async {
          if (r.name == 'B') throw const FileSystemException('disk full');
        },
      );
      w.connectChosen();
      await w.unlock(password: pw('password of A!'));
      await w.unlock(password: pw('password of B!'));
      final extra = sessions.extras.single;
      final id = sessions.extraDirs.single.split(sep)..removeLast();
      await extra.submitPhone('+99966');
      await extra.submitCode('22222');
      await pumpUntil(() => w.stage == FirstRunStage.unlock);
      expect(w.failed.map((c) => c.title), ['B']);
      expect((extra.closed, extra.loggedOut), (true, true));
      expect(profileDirs(), [finished.first.$1.id]);
      await expectLater(
        keys.tdlibKey(id.last),
        throwsA(isA<ProfileKeyMissing>()),
      );
      await w.abandon();
    });

    test('left while a further client starts: it is logged out and '
        'removed, never listed', () async {
      final sessions = FakeSessions(tg)..extraGate = Completer<void>();
      final w = await atList(sessions);
      w.connectChosen();
      await w.unlock(password: pw('password of A!'));
      final adding = w.unlock(password: pw('password of B!'));
      await pumpUntil(() => sessions.starts == 2);
      final leaving = w.abandon();
      sessions.extraGate!.complete();
      await Future.wait([adding, leaving]);
      expect(sessions.extras.single.loggedOut, isTrue);
      expect(finished, hasLength(1));
      expect(profileDirs(), [finished.single.$1.id]);
    });

    test('left while a further profile is being listed: it is finished '
        'whole, not taken apart under the list', () async {
      final sessions = FakeSessions(tg);
      final gate = Completer<void>();
      final w = await atList(
        sessions,
        onFinish: (r) async {
          if (r.name == 'B') await gate.future;
        },
      );
      w.connectChosen();
      await w.unlock(password: pw('password of A!'));
      final adding = w.unlock(password: pw('password of B!'));
      await pumpUntil(() => sessions.extras.isNotEmpty);
      final extra = sessions.extras.single;
      await extra.submitPhone('+99966');
      await extra.submitCode('22222');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final leaving = w.abandon();
      gate.complete();
      await Future.wait([adding, leaving]);
      expect(finished.map((f) => f.$1.name), ['A', 'B']);
      final b = finished.last.$1;
      expect(await keys.loadMasters(b.id), isNotNull);
      expect(profileDirs()..sort(), ([finished.first.$1.id, b.id]..sort()));
      expect(sessions.extras.single.loggedOut, isFalse);
    });

    test("the wizard's session ended after the first storage: the rest "
        'wait for later', () async {
      final w = await atList(FakeSessions(tg));
      w.connectChosen();
      await w.unlock(password: pw('password of A!'));
      expect(w.stage, FirstRunStage.unlock);
      tg.emit(const LoginEnded());
      await pumpUntil(() => w.stage == FirstRunStage.done);
      expect(w.deferred.map((c) => c.title), ['B', 'C']);
      await w.abandon();
    });

    test('everything put off: the list again; Back before any is written '
        'returns to it as well', () async {
      final w = await atList(FakeSessions(tg));
      w.connectChosen();
      expect(w.back(), WizardBack.stepped);
      expect(w.stage, FirstRunStage.storages);
      w.connectChosen();
      await w.later();
      await w.later();
      await w.later();
      expect(w.stage, FirstRunStage.storages);
      expect(finished, isEmpty);
      expect(w.deferred, isEmpty);
      // Nothing checked: nothing to connect.
      for (final c in w.channels) {
        w.toggle(c);
      }
      w.connectChosen();
      expect(w.stage, FirstRunStage.storages);
      await w.abandon();
    });
  });

  test('4d: adding a profile: storages already on this device (same '
      "account) are not offered again; another account's are", () async {
    ProfileRecord on(int chatId, {int userId = 777}) => ProfileRecord(
      id: 'p-0000000$chatId'.replaceAll('-', ''),
      name: 'x',
      chatId: chatId,
      storageId: Uint8List(16),
      deviceId: Uint8List(16),
      userId: userId,
      testDc: true,
    );
    tg.found = [found(-400), found(-401), found(-402), found(-403)];
    final elsewhere = ProfileRecord(
      id: 'p-00000403',
      name: 'x',
      chatId: -403,
      storageId: Uint8List(16),
      deviceId: Uint8List(16),
      userId: 777,
    );
    final w = wizard(
      existing: ProfileList([
        on(-400),
        on(-401, userId: 5),
        // An old record without the account: counted as this one.
        on(-402, userId: 0),
        // The same chat and account on the real servers: another storage.
        elsewhere,
      ]),
    );
    expect(w.adding, isTrue);
    expect(wizard().adding, isFalse);
    await signIn(w: w, until: FirstRunStage.storages);
    expect(w.channels.map((c) => c.chatId), [-401, -403]);
    expect(w.alreadyHere, 2);
    await w.abandon();
    tg = ProbeSession(channels)..found = [found(-400)];
    final w2 = wizard(existing: ProfileList([on(-400)]));
    // Only the one on this device: the list says so, nothing is created
    // without a word (review of 4d-1).
    await signIn(w: w2, until: FirstRunStage.storages);
    expect(w2.channels, isEmpty);
    expect(w2.alreadyHere, 1);
    expect(tg.created, 0);
    // Leaving mid-way: the new session logs out, its folder and keys go.
    final id = profileDirId(support);
    expect(id, isNotNull);
    await w2.abandon();
    expect(tg.loggedOut, isTrue);
    expect(profileDirId(support), isNull);
    await expectLater(keys.tdlibKey(id!), throwsA(isA<ProfileKeyMissing>()));
    expect(w2.alreadyHere, 0);
  });

  test('cleanupOrphans removes folders and keys of unfinished, unlisted, '
      'unpublished profiles only', () async {
    final root = Directory('${support.path}${sep}profiles');
    for (final id in ['p-00000001', 'p-00000002', 'p-00000003', 'p-4']) {
      await Directory('${root.path}$sep$id').create(recursive: true);
      await keys.tdlibKey(id, create: true);
    }
    // Only an unfinished first run is removed: a profile whose list entry
    // was lost (no marker) is kept, and so is a published one.
    for (final id in ['p-00000001', 'p-00000002', 'p-4']) {
      File('${root.path}$sep$id$sep${FirstRun.unfinishedMarker}')
          .writeAsStringSync('');
    }
    File('${root.path}${sep}p-4$sep${FirstRun.publishedMarker}')
        .writeAsStringSync('{}');
    final list = ProfileList([
      ProfileRecord(
        id: 'p-00000001',
        name: 'a',
        chatId: -1,
        storageId: Uint8List(16),
        deviceId: Uint8List(16),
      ),
    ]);
    await cleanupOrphans(support.path, list, keys, telegram: OrphanSessions());
    expect(Directory('${root.path}${sep}p-00000001').existsSync(), isTrue);
    expect(Directory('${root.path}${sep}p-00000002').existsSync(), isFalse);
    expect(Directory('${root.path}${sep}p-00000003').existsSync(), isTrue);
    expect(Directory('${root.path}${sep}p-4').existsSync(), isTrue);
    expect(await keys.tdlibKey('p-00000001'), hasLength(32));
    expect(await keys.tdlibKey('p-4'), hasLength(32));
    expect(
      () => keys.tdlibKey('p-00000002'),
      throwsA(isA<ProfileKeyMissing>()),
    );
  });

  group('stage 3 review, В8: an orphan leaves no session in Telegram', () {
    String orphan(String id, {bool tdlib = true, bool key = true}) {
      final d = '${support.path}${sep}profiles$sep$id';
      Directory(tdlib ? '$d${sep}tdlib' : d).createSync(recursive: true);
      File('$d$sep${FirstRun.unfinishedMarker}').writeAsStringSync('');
      return d;
    }

    test('a wizard killed after the login: its session is logged out, then '
        'its folder and keys go', () async {
      // Logged in; the search waits on «Повторить» when it is killed.
      tg.findFails = const NetworkError('offline');
      final w = await signIn(until: FirstRunStage.searchFailed);
      final id = profileDirId(support)!;
      // Killed: no abandon. The next start.
      final telegram = OrphanSessions();
      await cleanupOrphans(
        support.path,
        ProfileList.empty,
        keys,
        telegram: telegram,
      );
      expect(telegram.dirs, ['${profileDir(id)}${sep}tdlib']);
      expect(telegram.loggedOut, 1);
      expect(Directory(profileDir(id)).existsSync(), isFalse);
      await expectLater(keys.tdlibKey(id), throwsA(isA<ProfileKeyMissing>()));
      w.dispose();
    });

    test('no network: the folder and its keys are kept, still marked, and '
        'go at a start with one', () async {
      final d = orphan('p-00000007');
      await keys.tdlibKey('p-00000007', create: true);
      for (final t in [
        OrphanSessions(logOutWorks: false),
        // Logged in, but asking who it is failed: not known either.
        OrphanSessions(step: const LoginCheckFailed()),
        OrphanSessions(step: const LoginStarting()),
      ]) {
        await cleanupOrphans(
          support.path,
          ProfileList.empty,
          keys,
          telegram: t,
          wait: const Duration(milliseconds: 10),
        );
        expect(t.dirs, hasLength(1));
        expect(t.sessions.single.closed, isTrue, reason: 'its client closed');
        expect(Directory(d).existsSync(), isTrue);
        expect(File('$d$sep${FirstRun.unfinishedMarker}').existsSync(), isTrue);
        expect(await keys.tdlibKey('p-00000007'), hasLength(32));
      }
      final t = OrphanSessions();
      await cleanupOrphans(support.path, ProfileList.empty, keys, telegram: t);
      expect(t.loggedOut, 1);
      expect(Directory(d).existsSync(), isFalse);
    });

    test('nothing to log out: never logged in, a refused account, an '
        'earlier logout still running, no TDLib folder or no key', () async {
      for (final step in const [
        LoginPhone(),
        LoginCode(delivery: CodeDelivery.sms, length: 5),
        LoginRefused(),
      ]) {
        final d = orphan('p-00000008');
        await keys.tdlibKey('p-00000008', create: true);
        final t = OrphanSessions(step: step);
        await cleanupOrphans(
          support.path,
          ProfileList.empty,
          keys,
          telegram: t,
        );
        expect(t.sessions.single.logOuts, 0, reason: '$step');
        expect(t.sessions.single.closed, isTrue, reason: '$step');
        expect(Directory(d).existsSync(), isFalse, reason: '$step');
      }
      // A logout cut short before: TDLib finishes it.
      final ended = orphan('p-00000009');
      await keys.tdlibKey('p-00000009', create: true);
      final t = OrphanSessions(step: const LoginEnded());
      await cleanupOrphans(support.path, ProfileList.empty, keys, telegram: t);
      expect(t.loggedOut, 1);
      expect(Directory(ended).existsSync(), isFalse);
      // Killed before TDLib started, or its key gone: nothing can be
      // logged in, and nothing could ever log it out.
      final noTdlib = orphan('p-0000000a', tdlib: false);
      await keys.tdlibKey('p-0000000a', create: true);
      final noKey = orphan('p-0000000b');
      final none = OrphanSessions();
      await cleanupOrphans(
        support.path,
        ProfileList.empty,
        keys,
        telegram: none,
      );
      expect(none.dirs, isEmpty);
      expect(Directory(noTdlib).existsSync(), isFalse);
      expect(Directory(noKey).existsSync(), isFalse);
    });
  });
}

String? profileDirId(Directory support) {
  final d = Directory('${support.path}${Platform.pathSeparator}profiles');
  if (!d.existsSync()) return null;
  final l = d.listSync().whereType<Directory>().toList();
  return l.length == 1
      ? l.single.uri.pathSegments.where((s) => s.isNotEmpty).last
      : null;
}

Future<void> pumpUntil(bool Function() done) async {
  for (var i = 0; i < 1000 && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(done(), isTrue);
}

/// A channel whose next document download fails so (a message gone).
/// A channel whose `deleteMessages` calls can fail: [failAt] (counted from
/// 1) is refused before it deletes (the app killed there), [loseAt]
/// deletes and then loses its answer.
class LossyDeletes extends InMemoryChannelBackend {
  LossyDeletes({required super.chatId});

  int deletes = 0;
  int? failAt;
  int? loseAt;

  @override
  Future<void> deleteMessages(List<int> ids) async {
    deletes++;
    if (deletes == failAt) throw Exception('the app was killed');
    await super.deleteMessages(ids);
    if (deletes == loseAt) throw const NetworkError('the answer was lost');
  }
}

class FlakyDownloads extends InMemoryChannelBackend {
  FlakyDownloads({required super.chatId});

  Object? failDownload;

  @override
  Future<Uint8List> downloadDocument(int msgId) async {
    final f = failDownload;
    failDownload = null;
    if (f != null) throw f;
    return super.downloadDocument(msgId);
  }
}
