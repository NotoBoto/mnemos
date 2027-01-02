// The core host (docs/ARCHITECTURE.md 3): storage creation and opening,
// profiles, commands and queries, sync on events, journal blocks, fresh
// messages for the clock check (SYNC-5.7-c, carried over from 2c), errors
// caught into the diagnostic log, and the bait test of the log
// (MNEMOS_REQUIREMENTS.md 8.6).
import 'dart:async';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/baits.dart';
import '../support/crypto_env.dart';

const day = 24 * 3600;

void main() {
  setUpAll(initCrypto);

  late InMemoryChannelBackend channel;
  late CoreHost host;
  late int nowMs;

  /// While set, the host's pauses (a FLOOD_WAIT) last until it completes.
  Completer<void>? paused;
  late Map<String, LocalSource> files;
  late Map<String, MemorySink> sinks;
  final dbs = <Database>[];
  final events = <HostEvent>[];
  StreamSubscription<HostEvent>? sub;

  setUp(() {
    channel = InMemoryChannelBackend(random: null);
    nowMs = channel.clock * 1000;
    host = CoreHost(
      crypto: crypto,
      nowMs: () => nowMs,
      sleep: (_) async => paused?.future,
    );
    files = {};
    sinks = {};
    events.clear();
    sub = host.events.listen(events.add);
  });

  tearDown(() async {
    await sub?.cancel();
    await host.dispose();
    for (final d in dbs) {
      d.close();
    }
    dbs.clear();
  });

  Future<OpenedStorage> create() => createStorage(
    crypto: crypto,
    channel: channel,
    password: pw('correct horse battery'),
    keysService: fastKeys(),
  );

  Future<Profile> open(
    String id,
    OpenedStorage s, {
    InMemoryChannelBackend? on,
    DiagLog? log,
    bool noLogin = false,
    Database? reuse,
  }) {
    final db = reuse ?? sqlite3.openInMemory();
    if (reuse == null) dbs.add(db);
    return host.openProfile(
      ProfileConfig(
        id: id,
        db: db,
        sqlite: sqlite3,
        backend: on ?? channel,
        keys: s.keys,
        storageId: s.storageId,
        deviceId: crypto.randomBytes(16),
        deviceName: id,
        sources: (k) => files[k],
        sinks: (k, {required resumeAt}) async =>
            sinks.putIfAbsent(k, MemorySink.new),
        batchDelay: Duration.zero,
        log: log,
        loginKeys: noLogin
            ? null
            : AcceptedKeys(
                hash: s.keysHash,
                keyVersion: s.keys.currentVersion,
                flags: s.flags,
              ),
      ),
    );
  }

  Future<OpenedStorage> login(String password) => openStorage(
    crypto: crypto,
    channel: channel,
    password: pw(password),
    keysService: fastKeys(),
  );

  List<int> keysCopies() => [
    for (final m in channel.messages)
      if (m.fileName == keysFileName) m.id,
  ];

  Future<OpenedStorage> join() => openStorage(
    crypto: crypto,
    channel: channel,
    password: pw('correct horse battery'),
    keysService: fastKeys(),
  );

  test('one host per process', () {
    expect(() => CoreHost(crypto: crypto), throwsStateError);
  });

  test('a storage is created in an empty channel and opened with the '
      'password', () async {
    final s = await create();
    expect(s.recoveryKey, isNotNull);
    expect(channel.pinned, hasLength(2)); // notice and keys.bin
    final j = await join();
    expect(j.storageId, s.storageId);
    expect(j.keysHash, s.keysHash);
    await expectLater(
      openStorage(
        crypto: crypto,
        channel: channel,
        password: pw('wrong password here'),
        keysService: fastKeys(),
      ),
      throwsA(isA<WrongPasswordException>()),
    );
    await expectLater(create(), throwsStateError); // not empty
    s.keys.dispose();
    j.keys.dispose();
    s.recoveryKey!.dispose();
  });

  test('SYNC-4.5-i, item 4: a profile reads the channel before it resumes a '
      'container whose answer was lost: files another device registered '
      'meanwhile get no second node', () async {
    channel = _LostAnswer();
    final s = await create();
    s.recoveryKey!.dispose();
    final a = await open('A', s);
    await a.flush();
    final batch = a.newUploadBatch();
    for (var i = 0; i < 3; i++) {
      files['f$i'] = MemorySource(patternBytes(1000, 1 + i));
      a.putFile('f$i', 'f$i.bin', batch: batch);
    }
    (channel as _LostAnswer).loseAnswer = true;
    expect(await a.runTransfers(), 0);
    channel.liveEvents = false; // A learns of nothing by itself
    final b = await open('B', await join());
    await b.flush();
    await Recovery(engine: b.engine, channel: channel).fromCaptions();
    await b.flush();
    files.remove('f2');
    await a.runTransfers();
    await a.flush();
    await b.flush();
    expect(
      b.engine.sql.select('SELECT 1 FROM nodes WHERE kind = 2'),
      hasLength(3),
    );
    expect(a.transfers.pendingUploads(), isEmpty);
    expect(a.engine.stateHash(), b.engine.stateHash());
  });

  test('CRYPTO-4.3-f: login takes the first keys.bin that opens; a planted '
      'one that does not open is not a wrong password; ATTACK', () async {
    final s = await create();
    final realId = channel.pinned.last;
    // Planted: same storage, version 2, another password (pinned, so it is
    // tried first), and an oversized one that is never downloaded.
    final planted = fastKeys().rotate(
      KeysFile.parse(await channel.downloadDocument(realId)),
      s.keys,
      pw('a different long password'),
    );
    planted.recoveryKey.dispose();
    planted.newMasterKey!.dispose();
    final p = channel.post(
      null,
      fileName: keysFileName,
      bytes: planted.keysFile.encode(),
    );
    await channel.setPinned(p, pinned: true);
    // A file of another storage with a higher version (pinned): it must
    // not hide the real ones (review of PR 3, M6).
    final foreignChannel = InMemoryChannelBackend(random: null, chatId: -1077);
    final foreign = await createStorage(
      crypto: crypto,
      channel: foreignChannel,
      password: pw('a different long password'),
      keysService: fastKeys(),
    );
    final foreignV2 = fastKeys().rotate(
      KeysFile.parse(
        await foreignChannel.downloadDocument(foreignChannel.pinned.last),
      ),
      foreign.keys,
      pw('a different long password'),
    );
    foreignV2.recoveryKey.dispose();
    foreignV2.newMasterKey!.dispose();
    foreign.keys.dispose();
    foreign.recoveryKey!.dispose();
    final f = channel.post(
      null,
      fileName: keysFileName,
      bytes: foreignV2.keysFile.encode(),
    );
    await channel.setPinned(f, pinned: true);
    final big = channel.post(
      null,
      fileName: keysFileName,
      bytes: Uint8List(maxKeysFileBytes + 1),
    );
    await channel.setPinned(big, pinned: true);
    final j = await join();
    expect(j.keysHash, s.keysHash);
    j.keys.dispose();
    await expectLater(
      openStorage(
        crypto: crypto,
        channel: channel,
        password: pw('wrong password here'),
        keysService: fastKeys(),
      ),
      throwsA(isA<WrongPasswordException>()),
    );
    // The real file lost its pin: it is found in the history.
    await channel.setPinned(realId, pinned: false);
    final h = await join();
    expect(h.keysHash, s.keysHash);
    h.keys.dispose();
    s.keys.dispose();
    s.recoveryKey!.dispose();
  });

  test('CRYPTO-4.3-f, CRYPTO-4.3-g (review of PR 64, minor 4): planted '
      'copies with pw_unset do not use up the attempts of a password '
      'login; ATTACK', () async {
    final s = await create();
    // More pinned copies than maxKeysAttempts, a higher key version each,
    // so they come first in the order of CRYPTO-4.3-c.
    for (var i = 0; i < maxKeysAttempts + 4; i++) {
      final planted = KeysFile(
        storageId: s.storageId,
        currentKeyVersion: 2 + i,
        opsLimit: KeysFormat.minOpsLimit,
        memLimitKiB: KeysFormat.minMemLimitKiB,
        salt: Uint8List(16),
        wrapPw: Uint8List(KeysFormat.wrapSize),
        wrapRk: Uint8List(KeysFormat.wrapSize),
        oldKeys: const [],
        keysMac: Uint8List(KeysFormat.macSize),
        flags: KeysFormat.flagPwUnset,
      ).encode();
      final p = channel.post(null, fileName: keysFileName, bytes: planted);
      await channel.setPinned(p, pinned: true);
    }
    final j = await join();
    expect(j.keysHash, s.keysHash);
    j.keys.dispose();
    await expectLater(
      openStorage(
        crypto: crypto,
        channel: channel,
        password: pw('wrong password here'),
        keysService: fastKeys(),
      ),
      throwsA(isA<WrongPasswordException>()),
    );
    s.keys.dispose();
    s.recoveryKey!.dispose();
  });

  test('SYNC-1-a, SYNC-13-a: a channel with Telegram service messages and '
      'foreign '
      'posts is empty for a new storage; one with Mnemos data is not (review '
      'C6)', () async {
    channel.post(null); // "channel created" (messageSupergroupChatCreate)
    channel.post('a post of the channel owner');
    final s = await create();
    final j = await join();
    expect(j.storageId, s.storageId);
    for (final mnemos in <void Function(InMemoryChannelBackend)>[
      (c) => c.post('μj1:AAAA'),
      (c) => c.post(storageNotice),
      (c) => c.post(null, fileName: keysFileName, bytes: Uint8List(10)),
      (c) => c.post(null, fileName: '${'00' * 16}.0.mnm', bytes: Uint8List(10)),
      (c) => c.post(null, fileName: 'x', caption: 'μ1:AAAA'),
    ]) {
      final other = InMemoryChannelBackend(random: null, chatId: -1009);
      other.post(null);
      mnemos(other);
      await expectLater(
        createStorage(
          crypto: crypto,
          channel: other,
          password: pw('correct horse battery'),
          keysService: fastKeys(),
        ),
        throwsStateError,
      );
    }
    s.keys.dispose();
    j.keys.dispose();
    s.recoveryKey!.dispose();
  });

  group('first run (stage 3b): keys before the channel, unfinished '
      'channels', () {
    test('storageKindOf: a pinned keys.bin, only the notice, nothing', () {
      ChannelEntry e({String? text, String? file}) =>
          ChannelEntry(id: 1, date: 1, text: text, fileName: file);
      expect(
        storageKindOf([e(text: storageNotice), e(file: keysFileName)]),
        StorageChannelKind.storage,
      );
      expect(
        storageKindOf([e(text: storageNotice)]),
        StorageChannelKind.unfinished,
      );
      expect(storageKindOf([e(text: 'hello')]), StorageChannelKind.other);
      expect(storageKindOf(const []), StorageChannelKind.other);
    });

    test('CRYPTO-4.2-e (review of PR 64, minor 6): without a password the '
        'recovery key is wiped as soon as wrap_rk is made, before any '
        'network step; the storage still opens', () async {
      final draft = prepareStorage(crypto: crypto, keysService: fastKeys());
      expect(
        () => draft.recoveryKey.toWords(),
        throwsA(isA<CryptoUsageError>()),
      );
      expect(draft.keysFile.recoveryKeyUnseen, isTrue);
      final s = await createStorage(
        crypto: crypto,
        channel: channel,
        prepared: draft,
      );
      expect(s.storageId, draft.keysFile.storageId);
      expect(s.passwordUnset, isTrue);
      s.keys.dispose();
    });

    test('the recovery key exists before the channel is touched; the '
        'storage made from it opens with the key and the password', () async {
      final draft = prepareStorage(
        crypto: crypto,
        password: pw('correct horse battery'),
        keysService: fastKeys(),
      );
      expect(channel.messages, isEmpty);
      final words = draft.recoveryKey.toWords();
      final s = await createStorage(
        crypto: crypto,
        channel: channel,
        prepared: draft,
      );
      expect(s.storageId, draft.keysFile.storageId);
      final byKey = await openStorage(
        crypto: crypto,
        channel: channel,
        recoveryKey: RecoveryKey.fromWords(crypto, words),
        keysService: fastKeys(),
      );
      expect(byKey.storageId, s.storageId);
      final byPw = await join();
      expect(byPw.keysHash, s.keysHash);
      await expectLater(
        createStorage(
          crypto: crypto,
          channel: InMemoryChannelBackend(random: null),
          password: pw('x'),
          prepared: draft,
        ),
        throwsArgumentError,
      );
      for (final k in [s.keys, byKey.keys, byPw.keys]) {
        k.dispose();
      }
    });

    test('an unfinished channel (only the notice) is ended with '
        'reuseNotice: no second notice, the old one pinned again; without '
        'reuseNotice, or with keys.bin, it is refused', () async {
      channel.post(null);
      final notice = channel.post(storageNotice);
      expect(
        storageKindOf([
          for (final m in channel.messages)
            if (channel.pinned.contains(m.id))
              ChannelEntry(
                id: m.id,
                date: m.date,
                text: m.text,
                fileName: m.fileName,
              ),
        ]),
        StorageChannelKind.other,
      );
      await expectLater(create(), throwsStateError);
      final s = await createStorage(
        crypto: crypto,
        channel: channel,
        password: pw('correct horse battery'),
        reuseNotice: true,
        keysService: fastKeys(),
      );
      expect(
        channel.messages.where((m) => m.text == storageNotice),
        hasLength(1),
      );
      expect(channel.pinned, contains(notice));
      expect(
        storageKindOf([
          for (final m in channel.messages)
            if (channel.pinned.contains(m.id))
              ChannelEntry(
                id: m.id,
                date: m.date,
                text: m.text,
                fileName: m.fileName,
              ),
        ]),
        StorageChannelKind.storage,
      );
      final j = await join();
      expect(j.storageId, s.storageId);
      await expectLater(
        createStorage(
          crypto: crypto,
          channel: channel,
          password: pw('correct horse battery'),
          reuseNotice: true,
          keysService: fastKeys(),
        ),
        throwsStateError,
      );
      for (final k in [s.keys, j.keys]) {
        k.dispose();
      }
      s.recoveryKey!.dispose();
    });
  });

  group('SYNC-5.5-r: a rollback of the channel is seen at each sync '
      '(review C3)', () {
    /// Ids of journal records in the channel, oldest first.
    List<int> records() => [
      for (final m in channel.messages)
        if (m.text?.startsWith('μj1:') ?? false) m.id,
    ];

    test('the newest record vanished, then new messages came: the warning '
        'stays until the user decides', () async {
      final s = await create();
      final a = await open('A', s);
      final b = await open('B', await join());
      await a.flush();
      await b.flush();
      b.mkdirs('Из B/1');
      await b.flush();
      await a.flush();
      expect(a.rollbackSuspected, isFalse);
      // Telegram (or someone) drops the tail; then B writes again.
      final tail = records().last;
      events.clear();
      await channel.deleteMessages([tail]);
      b.mkdirs('Из B/2');
      await b.flush();
      await a.flush();
      expect(a.rollbackSuspected, isTrue);
      // B's own record vanished too.
      expect(
        events.whereType<RollbackSuspected>().map((e) => e.profile).toSet(),
        {'A', 'B'},
      );
      // Another sync: no new event, the mark stays.
      events.clear();
      await a.flush();
      expect(a.rollbackSuspected, isTrue);
      expect(events.whereType<RollbackSuspected>(), isEmpty);
      // The user sends the state anew.
      final snapsBefore = channel.messages.length;
      await a.resolveRollback(republish: true);
      expect(a.rollbackSuspected, isFalse);
      expect(channel.messages.length, greaterThan(snapsBefore));
      await a.flush();
      expect(a.rollbackSuspected, isFalse);
    });

    test('an own record vanished under newer ones of another device', () async {
      final s = await create();
      final a = await open('A', s);
      final b = await open('B', await join());
      await a.flush();
      await b.flush();
      a.mkdirs('Из A');
      await a.flush();
      final own = records().last;
      b.mkdirs('Из B');
      await b.flush();
      await a.flush();
      await channel.deleteMessages([own]);
      await a.flush();
      expect(a.rollbackSuspected, isTrue);
      await a.resolveRollback(republish: false);
      expect(a.rollbackSuspected, isFalse);
    });

    test('missing seq of another device is warned at sync, not only in '
        'the integrity check (SYNC-5.5-g)', () async {
      final s = await create();
      final a = await open('A', s);
      final b = await open('B', await join());
      await a.flush();
      await b.flush();
      await a.flush();
      // A misses the live stream while B writes two records; the first one
      // is lost before A reads the history.
      channel.liveEvents = false;
      b.mkdirs('Из B/1');
      await b.flush();
      final lost = records().last;
      b.mkdirs('Из B/2');
      await b.flush();
      await channel.deleteMessages([lost]);
      channel.liveEvents = true;
      await a.flush();
      expect(events.whereType<SeqGapsWarning>(), isEmpty);
      expect(a.rollbackSuspected, isFalse, reason: 'A never saw it');
      nowMs += 11 * 60 * 1000;
      channel.clock += 11 * 60;
      b.mkdirs('Из B/3');
      await b.flush();
      await a.flush();
      final w = events.whereType<SeqGapsWarning>().single;
      expect(w.devices.values.single, 1);
    });
  });

  test('two devices: folders, upload, download, rename, trash', () async {
    final s = await create();
    final a = await open('A', s);
    await a.flush();
    final b = await open('B', await join());
    await b.flush();
    final data = patternBytes(2 * 1024 * 1024 + 3, 4);
    files['k1'] = MemorySource(data);
    a.putFile('k1', 'Photos/2026/img.jpg');
    expect(await a.runTransfers(), 1);
    await b.sync();
    expect(b.list('Photos/2026').single.name, 'img.jpg');
    expect(b.stat('Photos/2026/img.jpg')!.size, data.length);
    b.download('Photos/2026/img.jpg', 'out');
    await b.runTransfers();
    expect(Uint8List.fromList(sinks['out']!.bytes), data);

    b.rename('Photos/2026/img.jpg', 'beach.jpg');
    b.trash('Photos/2026');
    await b.flush();
    await a.sync();
    expect(a.list('Photos'), isEmpty);
    expect(a.stat('Photos/2026/beach.jpg', includeTrashed: true), isNotNull);
    expect(a.engine.stateHash(), b.engine.stateHash());
    expect(events.whereType<SyncProgress>(), isNotEmpty);
  });

  test('SYNC-8-a: settings set on one device appear on another; null '
      'removes', () async {
    final s = await create();
    final a = await open('A', s);
    await a.flush();
    final b = await open('B', await join());
    await b.flush();
    a.setSetting('app', 'theme', 'urania');
    a.setSetting('profile', 'trash_days', 7);
    // Not yet in the channel: the own change is already visible.
    expect(a.settings('app'), {'theme': 'urania'});
    await a.flush();
    await b.sync();
    expect(b.settings('app'), {'theme': 'urania'});
    expect(b.settings('profile'), {'trash_days': 7});
    expect(b.maintenance.settings.trashDays, 7);
    b.setSetting('profile', 'trash_days', null);
    await b.flush();
    await a.sync();
    expect(a.settings('profile'), isEmpty);
    expect(() => a.setSetting('device', 'x', 1), throwsArgumentError);
    expect(() => a.settings('device'), throwsArgumentError);
  });

  test('profiles are independent (own channel, database, keys)', () async {
    final s1 = await create();
    final other = InMemoryChannelBackend(random: null, chatId: -1002);
    final s2 = await createStorage(
      crypto: crypto,
      channel: other,
      password: pw('another long password'),
      keysService: fastKeys(),
    );
    final p1 = await open('one', s1);
    final p2 = await open('two', s2, on: other);
    p1.mkdirs('only-in-one');
    p2.mkdirs('only-in-two');
    await p1.flush();
    await p2.flush();
    expect(p1.list('').map((n) => n.name), ['only-in-one']);
    expect(p2.list('').map((n) => n.name), ['only-in-two']);
    expect(host.profiles, hasLength(2));
    await host.closeProfile('one');
    expect(host.profile('one'), isNull);
  });

  test('a big burst of operations goes as a journal block (SYNC-4.4-a); '
      'another device reads it through the host', () async {
    final s = await create();
    final a = await open('A', s);
    // Random names: similar ones compress into one text message, and the
    // test would not see a block at all.
    for (var i = 0; i < 150; i++) {
      a.mkdirs(hexOf(crypto.randomBytes(24)));
    }
    await a.flush();
    int blocks(Profile p) =>
        p.engine.sql.one('SELECT count(*) AS n FROM journal_blocks')!['n']!
            as int;
    expect(blocks(a), greaterThan(0));
    final b = await open('B', await join());
    await b.flush();
    expect(blocks(b), blocks(a));
    expect(b.list(''), hasLength(150));
    expect(b.engine.stateHash(), a.engine.stateHash());
  });

  // Verification of PR #128, N1: `sync()` returns without an error when
  // the apply stopped; a repack job without a queued record (a database
  // from an old copy) would then give up a live new container.
  test('a read that stopped at an unavailable journal block is not «read '
      'to the end»: the maintenance and «Сжать историю» go neither to the '
      'repack nor to deletions (SYNC-7.3-d «Свой новый контейнер без '
      'записи», SYNC-4.4-b)', () async {
    final s = await create();
    final a = await open('A', s);
    final b = await open('B', await join());
    await b.flush();
    expect(b.repacker.readToEnd(), isTrue);
    channel.liveEvents = false; // B misses the live stream
    for (var i = 0; i < 150; i++) {
      a.mkdirs(hexOf(crypto.randomBytes(24)));
    }
    await a.flush();
    final part =
        a.engine.sql.one('SELECT part_msg FROM journal_blocks')!['part_msg']!
            as int;
    channel.deleteExternally(part);
    channel.liveEvents = true;
    final again = b;
    await again.sync();
    expect(again.list(''), isEmpty, reason: 'the block was not applied');
    expect(again.repacker.readToEnd(), isFalse);
    final deleted = channel.deleted.length;
    final sent = channel.messages.length;
    expect(await again.runMaintenance(unmeteredOrPc: true), isEmpty);
    expect(await again.compactNow(), isFalse);
    expect(channel.deleted, hasLength(deleted));
    expect(channel.messages, hasLength(sent));
  });

  group('fresh messages and the clock (SYNC-5.7-c, SYNC-5.7-b)', () {
    test('history alone does not trust the clock; a live message and an '
        'own confirmed send do', () async {
      final s = await create();
      // Old history: the device joins a week later.
      channel.clock += 7 * day;
      nowMs = channel.clock * 1000;
      final a = await open('A', s);
      await a.sync();
      // Its own device.register went out: the confirmed send is fresh.
      expect(a.maintenance.clockTrusted(nowMs ~/ 1000), isTrue);

      final b = await open('B', await join());
      await b.flush(); // B's own device.register: fresh now
      expect(b.maintenance.clockTrusted(nowMs ~/ 1000), isTrue);
      // Two hours later. Messages reach the channel while B is not
      // connected: B reads them from history only.
      channel.clock += 2 * 3600;
      nowMs = channel.clock * 1000;
      channel.online = false;
      final missed = channel.post(null);
      channel.online = true;
      await b.sync();
      expect(b.engine.sql.local('fresh_msg'), isNotNull);
      expect(b.engine.appliedUpto, greaterThanOrEqualTo(missed));
      expect(
        b.maintenance.clockTrusted(nowMs ~/ 1000),
        isFalse,
        reason: 'history alone does not refresh the clock check',
      );
      // Another device writes: the message arrives live.
      a.mkdirs('x');
      await a.flush();
      expect(b.maintenance.clockTrusted(nowMs ~/ 1000), isTrue);
      // An hour later without news the clock is not trusted any more.
      nowMs += 2 * 3600 * 1000;
      expect(b.maintenance.clockTrusted(nowMs ~/ 1000), isFalse);
    });

    test('forgetLocalCopy of the profile reaches the backend through the '
        'scheduler and the account guard (SYNC-7.3-e)', () async {
      final s = await create();
      final a = await open('A', s);
      expect(identical(a.repacker.channel, a.maintenance.channel), isTrue);
      channel.forgotten.clear();
      await a.repacker.channel.forgetLocalCopy(7);
      expect(channel.forgotten, [7]);
      channel.injectFailure(const ChannelError(400, 'NOPE'), op: 'forget');
      await expectLater(
        a.maintenance.channel.forgetLocalCopy(8),
        throwsA(isA<ChannelException>()),
      );
      expect(channel.forgotten, [7]);
    });

    test('the trash is emptied by its term only with fresh messages', () async {
      final s = await create();
      final a = await open('A', s);
      a.mkdirs('old');
      await a.flush();
      a.trash('old');
      await a.flush();
      // 31 days later; the channel was silent meanwhile.
      channel.clock += 31 * day;
      nowMs = channel.clock * 1000;
      a.engine.sql.setLocal('fresh_msg', null);
      expect(
        await a.runMaintenance(unmeteredOrPc: true),
        isNot(contains('node.purge')),
      );
      // Any confirmed own send (here: device.seen of this run) or live
      // message makes the clock trusted: the next run purges.
      channel.post(null); // someone posts: arrives live
      final ops = await a.runMaintenance(unmeteredOrPc: true);
      expect(ops, contains('node.purge'));
      expect(a.stat('old', includeTrashed: true), isNull);
    });
  });

  test('a failing background sync is logged (scrubbed) and reported', () async {
    final store = MemoryDiagStore();
    final log = DiagLog(
      crypto: crypto,
      key: crypto.randomKey(),
      store: store,
      nowMs: () => nowMs,
    );
    final s = await create();
    final a = await open('A', s, log: log);
    await a.flush();
    channel.injectFailure(
      const ChannelError(400, r'CHANNEL_INVALID at C:\Users\alice\x.db'),
      op: 'history',
    );
    channel.post(null); // live message → sync → fails
    await Future<void>.delayed(Duration.zero);
    await a.sync().catchError((_) {});
    expect(
      events.whereType<HostError>().map((e) => e.kind),
      contains('channel'),
    );
    final r = log.report();
    expect(r, contains('task failed'));
    expect(r, isNot(contains('alice')));
    log.dispose();
  });

  test('bait test: the log of upload, sharing link, login and a crash with '
      'a path holds none of the known strings (INVARIANTS.md #25)', () async {
    final store = MemoryDiagStore();
    final log = DiagLog(
      crypto: crypto,
      key: crypto.randomKey(),
      store: store,
      nowMs: () => nowMs,
    );
    final s = await create();
    final a = await open('A', s, log: log);
    files[baits[2]] = MemorySource(patternBytes(1000));
    a.putFile(baits[2], '${baits[1]}/${baits[0]}');
    await a.runTransfers();
    // Login and sharing code of the app log through the wrappers.
    log.info('login', {
      'phone': Redact.phone(baits[6]),
      'chat': Redact.chat(baits[7]),
    });
    log.info('share link created', {'link': Redact.link(baits[8])});
    // A crash whose message carries a path and a file name.
    try {
      throw StateError(
        'cannot read ${baits[3]} (${baits[4]}) for ${baits[0]} '
        'token ${baits[11]} key ${baits[10]}',
      );
    } on StateError catch (e, st) {
      log.error('crash', e, st);
    }
    final report = log.report();
    expect(report, contains('upload queued'));
    expectNoBaits(report);
    log.dispose();
  });
  test('the maintenance window brings the last copy of a file back before it '
      'collects and repacks (SYNC-10-e, SYNC-7.2-e)', () async {
    final s = await create();
    final a = await open('A', s);
    final batch = a.transfers.newBatch();
    for (final (i, n) in ['one', 'two'].indexed) {
      files[n] = MemorySource(patternBytes(1000, i + 1));
      a.transfers.enqueueUpload(assetKey: n, name: n, batch: batch);
    }
    await a.runTransfers();
    await a.flush();
    final one = a.stat('one')!, two = a.stat('two')!;
    final box = a.engine.sql.one(
      'SELECT container FROM objects WHERE object_id = ?',
      [one.objectId],
    )!['container'];
    expect(box, isNotNull);
    Future<void> send(List<KnownOp> ops) async {
      a.engine.enqueue(ops, nowMs: nowMs);
      await a.flush();
    }

    // Collected, then named by the late operation of an offline device.
    await send([
      for (final f in [one, two]) KnownOp('node.purge', {'node_id': f.nodeId}),
    ]);
    await send([
      for (final f in [one, two])
        KnownOp('object.gc', {'object_id': f.objectId}),
    ]);
    await send([
      KnownOp('node.create', {
        'node_id': crypto.randomBytes(16),
        'parent_id': null,
        'kind': 2,
        'name': 'again',
        'object_id': one.objectId,
        'modified_at': 1,
      }),
    ]);
    int state(Object? id) =>
        a.engine.sql.one('SELECT state FROM objects WHERE object_id = ?', [
              id,
            ])!['state']!
            as int;
    expect(state(a.stat('again')!.objectId), 3);
    channel.clock += 31 * day;
    nowMs = channel.clock * 1000;
    for (var i = 0; i < 3; i++) {
      channel.post(null); // a trusted clock
      await a.runMaintenance(unmeteredOrPc: true);
      expect(state(a.stat('again')!.objectId), 0);
    }
    expect(state(box), 3);
    expect(
      await a.maintenance.verifyForFreeSpace(a.stat('again')!.objectId!),
      isTrue,
    );
  });

  test('SYNC-7.3-c by range reads: a big file is checked by the first and '
      'last segment of each part, a small one by its cid', () async {
    final s = await create();
    final a = await open('A', s);
    files['big'] = MemorySource(patternBytes(60 * 1024 * 1024, 2));
    files['small'] = MemorySource(patternBytes(3 * 1024 * 1024 + 5, 3));
    a.putFile('big', 'big.bin');
    a.putFile('small', 'small.bin');
    expect(await a.runTransfers(), 2);
    final big = a.stat('big.bin')!.objectId!;
    final small = a.stat('small.bin')!.objectId!;

    var before = channel.bytesReceived;
    expect(await a.maintenance.verifyForFreeSpace(big), isTrue);
    expect(
      channel.bytesReceived - before,
      lessThan(3 * 1024 * 1024),
      reason: 'header, first and last segment only',
    );
    expect(channel.calls['download'], isNull, reason: 'no whole-part reads');

    before = channel.bytesReceived;
    expect(await a.maintenance.verifyForFreeSpace(small), isTrue);
    expect(channel.bytesReceived - before, greaterThan(3 * 1024 * 1024));

    // A damaged last segment fails the check.
    channel.onDownload = (id, b) {
      if (b.length > 1000) b[b.length - 1] ^= 1;
      return b;
    };
    a.engine.sql.exec('DELETE FROM verified_objects');
    expect(await a.maintenance.verifyForFreeSpace(big), isFalse);
    expect(await a.maintenance.verifyForFreeSpace(small), isFalse);
    expect(a.engine.sql.exists('SELECT 1 FROM verified_objects'), isFalse);
  });

  test('maintenance schedule: integrity check weekly, compaction not on '
      'the first run, requests paced by FLOOD_WAIT', () async {
    final s = await create();
    final a = await open('A', s);
    await a.flush();
    await a.runMaintenance(unmeteredOrPc: true);
    final fscks = channel.calls['top'];
    expect(fscks, isNotNull, reason: 'the first run checks integrity');
    expect(a.engine.sql.local('compact_from_s'), nowMs ~/ 1000);
    expect(
      a.engine.pendingOps().where((o) => o.type == 'history.compact'),
      isEmpty,
    );

    nowMs += 3 * day * 1000;
    await a.runMaintenance(unmeteredOrPc: true);
    expect(channel.calls['top'], fscks, reason: 'not again within 7 days');
    nowMs += 5 * day * 1000;
    await a.runMaintenance(unmeteredOrPc: true);
    expect(channel.calls['top'], greaterThan(fscks!));

    // Snapshot uploads go through the scheduler: FLOOD_WAIT is waited out.
    channel.injectFailure(const FloodWait(3), op: 'sendDocument');
    await a.snapshotNow();
    expect(a.scheduler.floodWaits, 1);
  });

  test('lost or stolen (7.5): device.retire, Mnemos sessions offered for '
      'ending, main key rotation advised', () async {
    final s = await create();
    final a = await open('A', s);
    await a.flush();
    final b = await open('B', await join());
    await b.flush();
    await a.sync();
    AccountSession session(int id, String app, {bool current = false}) =>
        AccountSession(
          id: id,
          applicationName: app,
          deviceModel: 'm',
          platform: 'p',
          isCurrent: current,
          lastActiveDate: 0,
        );
    channel.sessions.addAll([
      session(1, 'Mnemos', current: true),
      session(2, 'Mnemos'),
      session(3, 'Telegram Desktop'),
    ]);
    expect(() => a.reportLostDevice(a.config.deviceId), throwsArgumentError);
    final r = await a.reportLostDevice(b.config.deviceId);
    expect(r.sessions.map((x) => x.id), [2]);
    expect(r.rotateMainKey, isTrue);
    await a.terminateSession(2);
    expect(channel.terminated, [2]);
    expect(
      a.engine.sql.exists(
        'SELECT 1 FROM devices WHERE device_id = ? AND retired = 1',
        [b.config.deviceId],
      ),
      isTrue,
    );
  });
  test('SYNC-7.5-a: a retired device that still works sends nothing, says '
      'so, and reconnects as a new device with the password without losing '
      'its operations (review C2)', () async {
    final s = await create();
    final a = await open('A', s);
    final b = await open('B', await join());
    await a.flush();
    await b.flush();
    await a.flush();
    final oldId = b.config.deviceId;
    events.clear();
    await a.reportLostDevice(oldId);
    await b.flush();
    expect(b.retired, isTrue);
    expect(events.whereType<DeviceRetired>().map((e) => e.profile), ['B']);
    // Its new work stays local: nothing goes out.
    final before = channel.messages.length;
    b.mkdirs('Сделано после отключения');
    await b.flush();
    expect(channel.messages.length, before);
    expect(b.engine.pendingOps().map((o) => o.type), ['node.create']);
    await a.flush();
    expect(a.children(null).map((n) => n.name), isEmpty);
    // The master key on the device is not enough: the password is asked.
    await expectLater(
      b.prepareReconnect(
        password: pw('not the password at all'),
        keysService: fastKeys(),
      ),
      throwsA(isA<WrongPasswordException>()),
    );
    expect(() => a.prepareReconnect(password: pw('x')), throwsStateError);
    final r = await b.prepareReconnect(
      password: pw('correct horse battery'),
      keysService: fastKeys(),
    );
    expect(r.keptOps, 1);
    expect(b.engine.sql.select('SELECT 1 FROM own_records'), isEmpty);
    expect(hexOf(r.deviceId), isNot(hexOf(oldId)));
    // The app keeps the new id and opens the profile again.
    final config = b.config;
    await host.closeProfile('B');
    await host.closeProfile('A');
    final again = channel.reopen();
    final b2 = await host.openProfile(
      config.copyWith(
        deviceId: r.deviceId,
        keys: r.storage.keys,
        backend: again,
      ),
    );
    await b2.flush();
    expect(b2.retired, isFalse);
    expect(b2.engine.pendingOps(), isEmpty);
    final a2 = await open(
      'A2',
      await openStorage(
        crypto: crypto,
        channel: again,
        password: pw('correct horse battery'),
        keysService: fastKeys(),
      ),
      on: again,
    );
    await a2.flush();
    expect(a2.children(null).map((n) => n.name), ['Сделано после отключения']);
    final devices = {
      for (final d in a2.engine.sql.select(
        'SELECT device_id, retired FROM devices',
      ))
        hexOf(d['device_id']! as Uint8List): d['retired'],
    };
    expect(devices[hexOf(oldId)], 1);
    expect(devices[hexOf(r.deviceId)], 0);
    expect(a2.engine.stateHash(), b2.engine.stateHash());
  });

  test('a failing open-time sync does not hang callers in another zone; '
      'the profile goes idle', () async {
    final s = await create();
    channel.injectFailure(const NetworkError('down'), op: 'history', times: 50);
    final a = await open('A', s);
    // Joins the sync started by the background task (a guarded zone).
    await expectLater(
      a.flush().timeout(const Duration(seconds: 10)),
      throwsA(isA<NetworkError>()),
    );
    await pumpEventQueue();
    expect(a.isIdle, isTrue);
    expect(events.whereType<HostError>(), isNotEmpty);
    await host.closeProfile('A'); // must not hang either
  });

  test('a record left «sent» by an earlier run goes again after the '
      'channel is read (SYNC-4.1-d)', () async {
    final s = await create();
    final db = sqlite3.openInMemory();
    dbs.add(db);
    final device = crypto.randomBytes(16);
    ProfileConfig config(OpenedStorage st, InMemoryChannelBackend on) =>
        ProfileConfig(
          id: 'A',
          db: db,
          sqlite: sqlite3,
          backend: on,
          keys: st.keys,
          storageId: st.storageId,
          deviceId: device,
          deviceName: 'A',
          sources: (k) => files[k],
          sinks: (k, {required resumeAt}) async =>
              sinks.putIfAbsent(k, MemorySink.new),
          batchDelay: Duration.zero,
        );
    var a = await host.openProfile(config(s, channel));
    await a.flush();
    // The run is cut off between marking the record sent and sending it.
    a.engine.enqueue([
      KnownOp('node.create', {
        'node_id': newUuidV7(crypto, nowMs),
        'parent_id': null,
        'kind': 1,
        'name': 'kept',
        'modified_at': nowMs,
      }),
    ], nowMs: nowMs);
    expect(a.engine.nextOutgoing(caughtUp: true, nowMs: nowMs), isNotNull);
    final later = channel.reopen();
    final keys = await join(); // before close: closing A closes channel
    await host.closeProfile('A');

    a = await host.openProfile(config(keys, later));
    await a.flush();
    expect(a.engine.pendingOps(), isEmpty, reason: 'sent and confirmed');
    expect(a.list('').map((n) => n.name), contains('kept'));
    expect(
      later.messages.where((m) => m.text?.startsWith('μj1:') ?? false),
      isNotEmpty,
    );
  });

  test('SYNC-6.6-c: a state_hash mismatch after «Сжать историю» rebuilds from '
      'S, not from message 0 (review A2)', () async {
    final s = await create();
    final a = await open('A', s);
    await a.flush();
    final b = await open('B', await join());
    await b.flush();
    a.mkdirs('Old');
    await a.flush();
    await b.sync();
    var started = false;
    for (var k = 0; k < 3 && !started; k++) {
      started = await a.compactNow(); // the first asks for a checkpoint
      await b.sync();
    }
    expect(started, isTrue);
    await b.runMaintenance(unmeteredOrPc: true); // device.seen after compact
    await a.runMaintenance(unmeteredOrPc: true); // step 5: old journal gone
    final start = a.engine.sql.meta('history_start_msg')! as int;
    expect(
      channel.messages.where(
        (m) => m.id < start && (m.text?.startsWith('μj1:') ?? false),
      ),
      isEmpty,
      reason: 'the journal before S is deleted',
    );
    a.mkdirs('New');
    await a.flush();
    await b.sync();

    // B's database goes wrong (for example a broken copy): its state no
    // longer matches the next checkpoint.
    b.engine.sql.exec("UPDATE nodes SET name = 'broken' WHERE name = 'Old'");
    await a.snapshotNow(); // snapshot + checkpoint
    events.clear();
    await b.sync();
    expect(b.engine.readOnly, isFalse, reason: '${b.engine.readOnlyReason}');
    expect(b.engine.stateHash(), a.engine.stateHash());
    expect(b.list('').map((n) => n.name), containsAll(['Old', 'New']));

    // Pending work of B still goes out after the rebuild.
    b.mkdirs('From B');
    await b.flush();
    await a.sync();
    expect(a.list('').map((n) => n.name), contains('From B'));
  });

  test('SYNC-6.6-c: no snapshot left after the compaction → read-only, not '
      'a rebuild from message 0', () async {
    final s = await create();
    final a = await open('A', s);
    await a.flush();
    a.mkdirs('Old');
    await a.flush();
    var started = false;
    for (var k = 0; k < 3 && !started; k++) {
      started = await a.compactNow();
    }
    expect(started, isTrue);
    await a.runMaintenance(unmeteredOrPc: true);
    final b = await open('B', await join());
    await b.flush();
    await a.sync();
    a.engine.sql.exec("UPDATE nodes SET name = 'broken' WHERE name = 'Old'");
    await b.snapshotNow(); // snapshot + checkpoint
    // Every snapshot in the channel is gone (deleted outside Mnemos).
    for (final m in [...channel.messages]) {
      if (m.fileName?.endsWith('.mnm') ?? false) {
        await channel.deleteMessages([m.id]);
      }
    }
    await a.sync();
    expect(a.engine.readOnly, isTrue);
    expect(a.engine.readOnlyReason, contains('no snapshot left'));
  });

  group('CRYPTO-4.3-g flags of the accepted keys.bin (CRYPTO-4.1-f, '
      'CRYPTO-4.2-e)', () {
    test('a storage without a password: both flags until a password is set '
        'here; the other device logs in with it and sees the recovery key '
        'still unseen; a new recovery key clears it on both, each told '
        'by KeysFlagsChanged', () async {
      final s = await createStorage(
        crypto: crypto,
        channel: channel,
        prepared: prepareStorage(crypto: crypto, keysService: fastKeys()),
      );
      s.recoveryKey!.dispose();
      final a = await open('A', s);
      expect(a.passwordUnset, isTrue, reason: 'login flags before the sync');
      expect(a.recoveryKeyUnseen, isTrue);
      await a.flush();
      expect(a.engine.acceptedKeys!.passwordUnset, isTrue);
      expect(a.passwordUnset, isTrue);
      expect(
        await storagePasswordState(channel: channel),
        StoragePasswordState.unset,
      );
      events.clear();
      final r = await a.changePassword(
        pw('a long storage password'),
        keysService: fastKeys(),
      );
      expect(r, KeysUpdateResult.done);
      expect(a.passwordUnset, isFalse);
      expect(a.recoveryKeyUnseen, isTrue);
      expect(events.whereType<KeysFlagsChanged>(), hasLength(1));
      expect(
        await storagePasswordState(channel: channel),
        StoragePasswordState.set,
      );
      final b = await open('B', await login('a long storage password'));
      await b.flush();
      expect(b.passwordUnset, isFalse);
      expect(b.recoveryKeyUnseen, isTrue);
      events.clear();
      final (r2, key) = await a.newRecoveryKey(keysService: fastKeys());
      key.dispose();
      expect(r2, KeysUpdateResult.done);
      expect(a.recoveryKeyUnseen, isFalse);
      await b.flush();
      expect(b.recoveryKeyUnseen, isFalse);
      expect(
        events.whereType<KeysFlagsChanged>().map((e) => e.profile).toSet(),
        {'A', 'B'},
      );
    });

    test('review of PR 64, Б1: neither an accepted file nor login keys '
        '(a new storage, its journal empty): the flags are not known, never '
        'taken as «a password is set»', () async {
      final s = await createStorage(
        crypto: crypto,
        channel: channel,
        prepared: prepareStorage(crypto: crypto, keysService: fastKeys()),
      );
      s.recoveryKey!.dispose();
      final a = await open('A', s, noLogin: true);
      await a.flush();
      expect(a.keysAccepted, isFalse);
      expect(a.acceptedKeysFlags, isNull);
      expect(a.passwordUnset, isNull);
      expect(a.recoveryKeyUnseen, isFalse);
    });

    test('login keys only: their flags until the journal is read, then those '
        'of the accepted file', () async {
      final s = await createStorage(
        crypto: crypto,
        channel: channel,
        prepared: prepareStorage(crypto: crypto, keysService: fastKeys()),
      );
      s.recoveryKey!.dispose();
      final a = await open('A', s);
      expect(a.keysAccepted, isFalse);
      expect(a.passwordUnset, isTrue);
      await a.flush();
      expect(a.keysAccepted, isTrue);
      expect(a.passwordUnset, isTrue);
    });

    test('review of PR 64, Б1: login keys a record kept too long (killed '
        'before it dropped them) are ignored once a file is accepted: no '
        'false «keys changed», the password set since stands', () async {
      final s = await createStorage(
        crypto: crypto,
        channel: channel,
        prepared: prepareStorage(crypto: crypto, keysService: fastKeys()),
      );
      s.recoveryKey!.dispose();
      final db = sqlite3.openInMemory();
      dbs.add(db);
      final a = await open('A', s, reuse: db);
      await a.flush();
      expect(
        await a.changePassword(
          pw('a long storage password'),
          keysService: fastKeys(),
        ),
        KeysUpdateResult.done,
      );
      await host.closeProfile('A');
      final again = await open('A', s, reuse: db, on: channel.reopen());
      await again.flush();
      expect(again.keysHeld, isFalse);
      expect(again.passwordUnset, isFalse);
    });

    test('a rotation is refused while no password is set', () async {
      final s = await createStorage(
        crypto: crypto,
        channel: channel,
        prepared: prepareStorage(crypto: crypto, keysService: fastKeys()),
      );
      s.recoveryKey!.dispose();
      final a = await open('A', s);
      await a.flush();
      await expectLater(
        a.rotate(pw('a long storage password'), keysService: fastKeys()),
        throwsA(anything),
      );
      expect(a.passwordUnset, isTrue);
    });
  });

  // INVARIANTS.md #31: the app closes the Telegram client of a profile in
  // the background as soon as it has nothing to do.
  group('whenIdle', () {
    /// A profile that has settled, its channel then held by [hold].
    Future<Profile> settled(OpenedStorage s) async {
      final a = await open('A', s);
      await a.flush();
      await pumpEventQueue();
      expect(a.isIdle, isTrue);
      return a;
    }

    /// From now on every request waits for the returned completer.
    Completer<void> hold() {
      final gate = Completer<void>();
      channel
        ..latency = const Duration(milliseconds: 1)
        ..sleep = (_) => gate.future;
      return gate;
    }

    Future<void> command(Profile a, String name) => switch (name) {
      'sync' => a.sync(),
      'folder' => Future(() => a.mkdirs('папка')).then((_) => a.flush()),
      'transfers' => Future(() {
        files['k'] = MemorySource(Uint8List(200000));
        a.putFile('k', 'папка/файл');
      }).then((_) => a.runTransfers()),
      'password' => a.changePassword(
        pw('another good password'),
        keysService: fastKeys(),
      ),
      'check password' => a.checkPassword(pw('correct horse battery')),
      'check recovery key' => a.checkRecoveryKey(List.filled(24, 'abandon')),
      'unlock' => a.unlock(
        password: pw('correct horse battery'),
        keysService: fastKeys(),
      ),
      'reencrypt' => a.reencrypt(),
      'snapshot' => a.snapshotNow(),
      'fsck' => a.fsck(),
      'maintenance' => a.runMaintenance(unmeteredOrPc: true),
      'compact' => a.compactNow(),
      'terminate session' => a.terminateSession(1),
      _ => throw ArgumentError(name),
    };

    for (final name in [
      'sync',
      'folder',
      'transfers',
      'password',
      'check password',
      'check recovery key',
      'unlock',
      'reencrypt',
      'snapshot',
      'fsck',
      'maintenance',
      'compact',
      'terminate session',
    ]) {
      test(
        '$name: busy while it runs, several waiters told after it',
        () async {
          final s = await create();
          s.recoveryKey!.dispose();
          final a = await settled(s);
          final gate = hold();
          final work = command(a, name);
          unawaited(work.then((_) {}, onError: (_) {}));
          await pumpEventQueue();
          expect(a.isIdle, isFalse);
          var told = 0;
          final waits = [
            for (var i = 0; i < 3; i++) a.whenIdle().then((_) => told++),
          ];
          await pumpEventQueue();
          expect(told, 0);
          channel.latency = Duration.zero;
          gate.complete();
          // How it ends is not the point (no such session, other words).
          await work.then((_) {}, onError: (_) {});
          await Future.wait<void>(waits).timeout(const Duration(seconds: 10));
          expect(a.isIdle, isTrue);
        },
      );
    }

    test('idle already: at once', () async {
      final s = await create();
      s.recoveryKey!.dispose();
      final a = await settled(s);
      var told = false;
      unawaited(a.whenIdle().then((_) => told = true));
      await Future<void>.delayed(Duration.zero);
      expect(told, isTrue);
    });

    test('a task that fails ends the wait, without an error', () async {
      final s = await create();
      s.recoveryKey!.dispose();
      final a = await settled(s);
      final gate = hold();
      final work = a.sync();
      unawaited(expectLater(work, throwsA(isA<ChannelError>())));
      await pumpEventQueue();
      final wait = a.whenIdle();
      channel.injectFailure(const ChannelError(400, 'no'));
      channel.latency = Duration.zero;
      gate.complete();
      await wait.timeout(const Duration(seconds: 10));
      expect(a.isIdle, isTrue);
    });

    test('a closed profile does not leave a wait hanging', () async {
      final s = await create();
      s.recoveryKey!.dispose();
      final a = await settled(s);
      hold();
      unawaited(a.sync().then((_) {}, onError: (_) {}));
      await pumpEventQueue();
      expect(a.isIdle, isFalse);
      final wait = a.whenIdle();
      await host.closeProfile('A', keysWait: Duration.zero);
      await wait.timeout(const Duration(seconds: 5));
      await a.whenIdle().timeout(const Duration(seconds: 5));
    });

    test('a hanging check of the channel is not a task', () async {
      final s = await create();
      s.recoveryKey!.dispose();
      final a = await settled(s);
      channel.checkGate = Completer<void>().future;
      nowMs += Profile.recheckMinMs;
      a.recheckChannel();
      await pumpEventQueue();
      await a.whenIdle().timeout(const Duration(seconds: 5));
    });

    test('SYNC-13-f: a FLOOD_WAIT pause that begins ends the wait: nothing '
        'goes out until it is over', () async {
      final s = await create();
      s.recoveryKey!.dispose();
      final a = await settled(s);
      final gate = hold();
      unawaited(a.sync().then((_) {}, onError: (_) {}));
      await pumpEventQueue();
      final wait = a.whenIdle();
      paused = Completer<void>();
      channel.injectFailure(const FloodWait(3600));
      channel.latency = Duration.zero;
      gate.complete();
      await wait.timeout(const Duration(seconds: 5));
      expect(a.isIdle, isFalse);
      expect(a.scheduler.floodRemainingMs, greaterThan(0));
      nowMs += 3600 * 1000;
      paused!.complete();
      paused = null;
    });
  });

  group('keys flows (CRYPTO-4.3-f, 4.4, 4.5; decision 6 of the stage 2 '
      'review)', () {
    const oldPw = 'correct horse battery';
    const newPw = 'another long storage password';

    test('checkPassword: the storage password of the current keys.bin '
        'opens it, another does not; after a change only the new one; '
        'nothing changes; the password is zeroed', () async {
      final s = await create();
      s.recoveryKey!.dispose();
      final a = await open('A', s);
      await a.flush();
      final before = channel.messages.length;
      final right = pw(oldPw);
      expect(await a.checkPassword(right), isTrue);
      expect(right.every((b) => b == 0), isTrue);
      expect(await a.checkPassword(pw('not the password')), isFalse);
      expect(channel.messages.length, before, reason: 'read only');
      await a.changePassword(pw(newPw), keysService: fastKeys());
      expect(await a.checkPassword(pw(oldPw)), isFalse);
      expect(await a.checkPassword(pw(newPw)), isTrue);
    });

    // Stage 3 review, Б3: a key change is an active task; closing the
    // profile meanwhile (a switch, the app lock) waits for it to end.
    for (final kind in ['password', 'recovery key', 'rotation']) {
      test('stage 3 review Б3: a $kind change keeps the profile busy, a '
          'close waits for it and it ends whole; no change starts on a '
          'closing profile', () async {
        final s = await create();
        s.recoveryKey!.dispose();
        final a = await open('A', s);
        await a.flush();
        await pumpEventQueue();
        expect(a.isIdle, isTrue);
        final Future<bool> change = switch (kind) {
          'password' =>
            a
                .changePassword(pw(newPw), keysService: fastKeys())
                .then((r) => r == KeysUpdateResult.done),
          'recovery key' => a.newRecoveryKey(keysService: fastKeys()).then((r) {
            r.$2.dispose();
            return r.$1 == KeysUpdateResult.done;
          }),
          _ => a.rotate(pw(newPw), keysService: fastKeys()).then((r) {
            r.recoveryKey?.dispose();
            return r.won && r.verified;
          }),
        };
        expect(a.isIdle, isFalse);
        var ended = false;
        unawaited(change.whenComplete(() => ended = true));
        final close = host.closeProfile('A').then((_) => ended);
        await Future<void>.delayed(Duration.zero);
        await expectLater(
          a.changePassword(pw('yet another password'), keysService: fastKeys()),
          throwsStateError,
        );
        expect(await change, isTrue);
        expect(await close, isTrue, reason: 'closed after the change ended');
        // The change is in the channel: a login with the new password
        // works (for the recovery key the old password still does).
        final c = await openStorage(
          crypto: crypto,
          channel: channel.reopen(),
          password: pw(kind == 'recovery key' ? oldPw : newPw),
          keysService: fastKeys(),
        );
        expect(c.keys.currentVersion, kind == 'rotation' ? 2 : 1);
        c.keys.dispose();
        expect(keysCopies(), hasLength(1), reason: 'old copies deleted');
      });
    }

    // Review of PR 102, finding 1: offline a key change never ends (TDLib
    // holds the send). A close waits for it only a bounded time — not at
    // all for the local data wipe — and then wipes the keys anyway.
    for (final wait in [Duration.zero, const Duration(milliseconds: 200)]) {
      test('review of PR 102, finding 1: a key change whose send never ends '
          'does not hold a close (wait ${wait.inMilliseconds} ms); the '
          'keys are wiped', () async {
        final s = await create();
        s.recoveryKey!.dispose();
        final a = await open('A', s);
        await a.flush();
        await pumpEventQueue();
        // Every request from now on hangs, as a send offline does.
        channel.latency = const Duration(milliseconds: 1);
        channel.sleep = (_) => Completer<void>().future;
        final change = a.changePassword(pw(newPw), keysService: fastKeys());
        unawaited(change.then((_) {}, onError: (_) {}));
        await pumpEventQueue();
        expect(a.isIdle, isFalse);
        // No wall clock: a Stopwatch may read a little less than the timer
        // the close waits on (CI, Linux: 199.6 ms for 200 ms). With a wait,
        // the close is still pending once the event queue has run; it then
        // ends by itself, well before the timeout.
        var done = false;
        final closing = host
            .closeProfile('A', keysWait: wait)
            .whenComplete(() => done = true);
        await pumpEventQueue();
        expect(done, wait == Duration.zero, reason: 'waits only with a bound');
        await closing.timeout(const Duration(seconds: 5));
        expect(host.profile('A'), isNull);
        expect(
          () => s.keys.master(1),
          throwsA(anything),
          reason: 'the MK is not left in memory',
        );
      });
    }

    // The same for an ordinary sync: offline its push never ends.
    for (final wait in [Duration.zero, const Duration(milliseconds: 200)]) {
      test('review of PR 102: a sync whose push never ends does not hold a '
          'close (wait ${wait.inMilliseconds} ms); the keys are wiped, the '
          'record stays queued in the database', () async {
        final s = await create();
        s.recoveryKey!.dispose();
        final db = sqlite3.openInMemory();
        dbs.add(db);
        final a = await open('A', s, reuse: db);
        await a.flush();
        await pumpEventQueue();
        channel.latency = const Duration(milliseconds: 1);
        channel.sleep = (_) => Completer<void>().future;
        a.mkdirs('офлайн');
        unawaited(a.flush().then((_) {}, onError: (_) {}));
        await pumpEventQueue();
        expect(a.isIdle, isFalse);
        // No wall clock: a Stopwatch may read a little less than the timer
        // the close waits on (CI, Linux: 199.6 ms for 200 ms). With a wait,
        // the close is still pending once the event queue has run; it then
        // ends by itself, well before the timeout.
        var done = false;
        final closing = host
            .closeProfile('A', keysWait: wait)
            .whenComplete(() => done = true);
        await pumpEventQueue();
        expect(done, wait == Duration.zero, reason: 'waits only with a bound');
        await closing.timeout(const Duration(seconds: 5));
        expect(
          () => s.keys.master(1),
          throwsA(anything),
          reason: 'the MK is not left in memory',
        );
        expect(
          db.select('SELECT 1 FROM pending_ops'),
          isNotEmpty,
          reason: 'sent at the next opening',
        );
        await pumpEventQueue();
      });
    }

    test('CRYPTO-4.4-b: a password change is announced, read back, old '
        'copies go; the other device accepts it; the old password no longer '
        'opens', () async {
      final s = await create();
      s.recoveryKey!.dispose();
      final a = await open('A', s);
      final b = await open('B', await login(oldPw));
      await a.flush();
      await b.flush();
      expect(a.engine.acceptedKeys!.hash, s.keysHash);
      final r = await a.changePassword(pw(newPw), keysService: fastKeys());
      expect(r, KeysUpdateResult.done);
      expect(keysCopies(), hasLength(1), reason: 'old copies deleted');
      expect(channel.pinned, contains(keysCopies().single));
      await b.flush();
      expect(b.keysHeld, isFalse);
      expect(
        hexOf(b.engine.acceptedKeys!.hash),
        hexOf(a.engine.acceptedKeys!.hash),
      );
      await expectLater(login(oldPw), throwsA(isA<WrongPasswordException>()));
      final c = await login(newPw);
      expect(hexOf(c.keysHash), hexOf(a.engine.acceptedKeys!.hash));
      c.keys.dispose();
      b.mkdirs('после смены');
      await b.flush();
      await a.flush();
      expect(hexOf(a.engine.stateHash()), hexOf(b.engine.stateHash()));
    });

    test('CRYPTO-4.4-a, V12: a new copy that does not open when read back '
        'is published again with the same bytes; the bad copy goes once one '
        'opens', () async {
      final s = await create();
      s.recoveryKey!.dispose();
      final a = await open('A', s);
      await a.flush();
      final first = keysCopies().toSet();
      final spoiled = <int>{};
      channel.onDownload = (id, b) {
        final isKeys = channel.messages.any(
          (m) => m.id == id && m.fileName == keysFileName,
        );
        // The first new copy always reads back damaged; later ones not.
        if (isKeys && !first.contains(id) && spoiled.isEmpty) spoiled.add(id);
        if (spoiled.contains(id)) b[b.length ~/ 2] ^= 1;
        return b;
      };
      final r = await a.changePassword(pw(newPw), keysService: fastKeys());
      channel.onDownload = null;
      expect(r, KeysUpdateResult.done);
      expect(keysCopies(), hasLength(1), reason: 'old and bad copies gone');
      expect(keysCopies().single, isNot(spoiled.single));
      expect(channel.pinned, contains(keysCopies().single));
      final c = await login(newPw);
      expect(hexOf(c.keysHash), hexOf(a.engine.acceptedKeys!.hash));
      c.keys.dispose();
    });

    test('CRYPTO-4.4-a, V12: no copy opens even published again: '
        'verifyFailed, old copies stay, the new recovery key is returned and '
        'is the one in force', () async {
      final s = await create();
      final oldRk = s.recoveryKey!;
      final a = await open('A', s);
      await a.flush();
      final first = keysCopies().toSet();
      channel.onDownload = (id, b) {
        if (!first.contains(id) &&
            channel.messages.any(
              (m) => m.id == id && m.fileName == keysFileName,
            )) {
          b[b.length ~/ 2] ^= 1;
        }
        return b;
      };
      final (r, rk) = await a.newRecoveryKey(keysService: fastKeys());
      channel.onDownload = null;
      expect(r, KeysUpdateResult.verifyFailed);
      expect(
        keysCopies().toSet().containsAll(first),
        isTrue,
        reason: 'old copies stay',
      );
      expect(keysCopies().length, first.length + 3, reason: 'two republished');
      // The announced file opens with the new key: it must not be lost.
      final viaNew = await openStorage(
        crypto: crypto,
        channel: channel,
        recoveryKey: rk,
        keysService: fastKeys(),
      );
      expect(hexOf(viaNew.keysHash), hexOf(a.engine.announcedKeysHash!));
      viaNew.keys.dispose();
      rk.dispose();
      oldRk.dispose();
    });

    /// A change whose new copies all read back damaged, for good: the
    /// copies made during it stay damaged, later ones are sound.
    Future<
      (OpenedStorage, Database, Set<int>, Uint8List Function(int, Uint8List))
    >
    unverifiedChange() async {
      final s = await create();
      s.recoveryKey!.dispose();
      final db = sqlite3.openInMemory();
      dbs.add(db);
      final a = await open('A', s, reuse: db);
      await a.flush();
      final first = keysCopies().toSet();
      final bad = <int>{};
      var damaging = true;
      Uint8List hook(int id, Uint8List b) {
        final isKeys = channel.messages.any(
          (m) => m.id == id && m.fileName == keysFileName,
        );
        if (isKeys && !first.contains(id) && damaging) bad.add(id);
        if (bad.contains(id)) b[b.length ~/ 2] ^= 1;
        return b;
      }

      channel.onDownload = hook;
      final r = await a.changePassword(pw(newPw), keysService: fastKeys());
      // The app is closed before any later pass could republish (set
      // before any await: a background pass may run at once).
      channel.injectFailure(
        const NetworkError('down'),
        op: 'sendDocument',
        times: 1000,
      );
      damaging = false;
      expect(r, KeysUpdateResult.verifyFailed);
      expect(a.keysCopyUnverified, isTrue, reason: 'kept for later');
      // The MK for the next opening (a password change keeps it).
      final s2 = await login(oldPw);
      await host.closeProfile('A');
      expect(keysCopies(), hasLength(first.length + 3), reason: 'unrepaired');
      nowMs += Profile.unverifiedRetrySeconds * 1000;
      return (s2, db, bad, hook);
    }

    List<int> copiesOn(InMemoryChannelBackend ch) => [
      for (final m in ch.messages)
        if (m.fileName == keysFileName) m.id,
    ];

    test('CRYPTO-4.4-a (review of PR 68, 4): no copy verified, the app '
        'restarts: the next pass publishes the same bytes again, confirms '
        'them, and the replaced and damaged copies go', () async {
      final (s2, db, bad, hook) = await unverifiedChange();
      expect(bad, hasLength(3));
      final ch = channel.reopen()..onDownload = hook;
      final b = await open('A', s2, reuse: db, on: ch, noLogin: true);
      await b.flush();
      expect(b.keysCopyUnverified, isFalse);
      final left = copiesOn(ch);
      expect(left, hasLength(1), reason: 'old and damaged copies gone');
      expect(bad, isNot(contains(left.single)));
      expect(ch.pinned, contains(left.single));
      expect(
        hexOf(b.engine.acceptedKeys!.hash),
        hexOf(b.engine.announcedKeysHash!),
      );
      final viaNew = await openStorage(
        crypto: crypto,
        channel: ch,
        password: pw(newPw),
        keysService: fastKeys(),
      );
      expect(hexOf(viaNew.keysHash), hexOf(b.engine.announcedKeysHash!));
      viaNew.keys.dispose();
      await expectLater(
        openStorage(
          crypto: crypto,
          channel: ch,
          password: pw(oldPw),
          keysService: fastKeys(),
        ),
        throwsA(isA<WrongPasswordException>()),
        reason: 'the old password opens nothing left',
      );
      s2.keys.dispose();
    });

    test('CRYPTO-4.4-a (review of PR 68, 4): the repair cut at each step '
        '(send, pin, delete, read back) goes on at the next due pass, at '
        'most once an hour', () async {
      final (s2, db, bad, hook) = await unverifiedChange();
      final ch = channel.reopen()..onDownload = hook;
      // Cut before the opening's own pass gets to it.
      ch.injectFailure(
        const NetworkError('cut'),
        op: 'sendDocument',
        times: 1000,
      );
      final b = await open('A', s2, reuse: db, on: ch, noLogin: true);
      for (final op in ['sendDocument', 'pin', 'delete', 'download']) {
        ch.injectFailure(const NetworkError('cut'), op: op, times: 1000);
        await b.flush().catchError((_) {});
        ch.clearFailures();
        expect(b.keysCopyUnverified, isTrue, reason: 'cut at $op');
        // Not again within the hour.
        final before = ch.messages.length;
        await b.flush();
        expect(b.keysCopyUnverified, isTrue, reason: 'waits, $op');
        expect(ch.messages.length, before, reason: 'nothing sent, $op');
        nowMs += Profile.unverifiedRetrySeconds * 1000;
      }
      await b.flush();
      expect(b.keysCopyUnverified, isFalse);
      final left = copiesOn(ch);
      expect(left, hasLength(1));
      expect(bad, isNot(contains(left.single)));
      expect(ch.pinned, contains(left.single));
      s2.keys.dispose();
    });

    test('CRYPTO-4.4-a (review of PR 68, second check, Г): a change that '
        'starts while a repair runs keeps its own record', () async {
      final (s2, db, _, hook) = await unverifiedChange();
      final ch = channel.reopen();
      ch.injectFailure(const NetworkError('cut'), op: 'sendDocument');
      final b = await open('A', s2, reuse: db, on: ch, noLogin: true);
      expect(b.keysCopyUnverified, isTrue);
      nowMs += Profile.unverifiedRetrySeconds * 1000;
      // The new change writes its record while the repair reads back.
      final mine = Uint8List.fromList(List.filled(64, 7));
      final mineHash = keysFileHash(crypto, mine);
      var armed = true;
      final top = ch.messages.map((m) => m.id).reduce((x, y) => x > y ? x : y);
      ch.onDownload = (id, bytes) {
        // The copy the repair republished, read back.
        if (armed && id > top) {
          armed = false;
          b.engine.sql.setLocal('keys_unv_bytes', mine);
          b.engine.sql.setLocal('keys_sent_hash', mineHash);
          // Its keys.update queued and not sent yet (offline for text).
          ch.injectFailure(
            const NetworkError('down'),
            op: 'sendText',
            times: 1000,
          );
          b.engine.enqueue([
            KnownOp('keys.update', {
              'key_version': b.engine.keyVersion,
              'keys_hash': mineHash,
            }),
          ], nowMs: nowMs);
        }
        return hook(id, bytes);
      };
      await b.flush().catchError((_) {});
      expect(armed, isFalse, reason: 'the repair ran');
      expect(b.engine.sql.local('keys_unv_bytes'), mine);
      // The repair finished the old file and left the new change's mark:
      // its unannounced copy is still found and deleted later (a fake
      // record with no keys.update is then forgotten by a later pass, as
      // any never-announced change).
      expect(b.engine.sql.local('keys_sent_hash'), mineHash);
      expect(
        hexOf(b.engine.acceptedKeys!.hash),
        hexOf(b.engine.announcedKeysHash!),
      );
      s2.keys.dispose();
    });

    test('CRYPTO-4.4-a (review of PR 68, second check, М3): a clock set '
        'back does not hold the repair', () async {
      final (s2, db, _, hook) = await unverifiedChange();
      final ch = channel.reopen()..onDownload = hook;
      ch.injectFailure(const NetworkError('cut'), op: 'sendDocument');
      final b = await open('A', s2, reuse: db, on: ch, noLogin: true);
      expect(b.keysCopyUnverified, isTrue, reason: 'the first try cut');
      nowMs -= 2 * Profile.unverifiedRetrySeconds * 1000;
      await b.flush();
      expect(b.keysCopyUnverified, isFalse);
      s2.keys.dispose();
    });

    List<int> newCopies(InMemoryChannelBackend ch, Set<int> old) => [
      for (final id in copiesOn(ch))
        if (!old.contains(id)) id,
    ];

    /// [unverifiedChange], reopened with every copy of the new file
    /// damaged for good when read back (the old copies read fine). The
    /// first later check is made here.
    Future<(Profile, InMemoryChannelBackend, Set<int>, OpenedStorage)>
    stablyDamaged() async {
      final (s2, db, bad, _) = await unverifiedChange();
      final old = copiesOn(channel).toSet().difference(bad);
      final ch = channel.reopen();
      ch.onDownload = (id, b) {
        if (!old.contains(id) && copiesOn(ch).contains(id)) {
          b[b.length ~/ 2] ^= 1;
        }
        return b;
      };
      final b = await open('A', s2, reuse: db, on: ch, noLogin: true);
      // The first later check: a full search (the closing pass cut a
      // send), then a new copy that reads back damaged too.
      await b.flush();
      expect(b.keysCopyUnverified, isTrue);
      expect(newCopies(ch, old), hasLength(1));
      return (b, ch, old, s2);
    }

    test('CRYPTO-4.4-a (review of PR 68, second check, М1, М2): a repair '
        'attempt reads only the recorded messages, never the whole history; '
        'one damaged pinned copy at a time; after 5 failed later checks no '
        'new copy goes out, the last one is checked once a day', () async {
      final (b, ch, old, s2) = await stablyDamaged();
      var checks = 1; // made by stablyDamaged
      while (!b.keysCopyStuck) {
        expect(checks, lessThan(Profile.unverifiedMaxChecks));
        nowMs += Profile.unverifiedRetrySeconds * 1000;
        final reads = ch.fullReads;
        final sends = ch.calls['sendDocument'] ?? 0;
        await b.flush();
        checks++;
        expect(ch.fullReads, reads, reason: 'no whole-history read, $checks');
        expect(ch.calls['sendDocument'], sends + 1, reason: 'one new copy');
        final mine = newCopies(ch, old);
        expect(mine, hasLength(1), reason: 'the older damaged copies go');
        expect(ch.pinned, contains(mine.single));
      }
      expect(checks, Profile.unverifiedMaxChecks);
      expect(events.whereType<KeysCopyStuck>(), hasLength(1));
      expect(
        events.whereType<KeysCopyStuck>().single.kind,
        KeysCopyKind.password,
      );
      expect(b.keysCopyStuckKind, KeysCopyKind.password);
      final last = newCopies(ch, old).single;
      // Past the limit: an hour later nothing; a day later only a check.
      final sends = ch.calls['sendDocument'];
      nowMs += Profile.unverifiedRetrySeconds * 1000;
      // The pass reads the pinned copies anyway (_checkKeys): that many
      // downloads are the baseline of a pass without a repair.
      var downloads = ch.calls['download'] ?? 0;
      await b.flush();
      final baseline = (ch.calls['download'] ?? 0) - downloads;
      expect(ch.calls['sendDocument'], sends, reason: 'not due');
      nowMs += Profile.unverifiedStuckRetrySeconds * 1000;
      final reads = ch.fullReads;
      downloads = ch.calls['download'] ?? 0;
      await b.flush();
      expect(
        ch.calls['download'],
        downloads + baseline + 1,
        reason: 'the last copy read back',
      );
      expect(ch.calls['sendDocument'], sends, reason: 'no new copy');
      expect(ch.fullReads, reads);
      expect(newCopies(ch, old), [last]);
      expect(ch.pinned, contains(last));
      expect(b.keysCopyStuck, isTrue);
      expect(events.whereType<KeysCopyStuck>(), hasLength(1));
      // The fault goes away: the next daily check confirms that copy.
      ch.onDownload = null;
      nowMs += Profile.unverifiedStuckRetrySeconds * 1000;
      await b.flush();
      expect(b.keysCopyUnverified, isFalse);
      expect(b.keysCopyStuck, isFalse);
      expect(b.keysCopyStuckKind, isNull);
      expect(ch.calls['sendDocument'], sends);
      expect(copiesOn(ch), [last], reason: 'old copies gone');
      expect(
        hexOf(b.engine.acceptedKeys!.hash),
        hexOf(b.engine.announcedKeysHash!),
      );
      s2.keys.dispose();
    });

    test(
      'CRYPTO-4.4-a (review of PR 68, fourth check, 2): a pass cut while '
      'deleting the older damaged copies leaves them to the next one',
      () async {
        final (b, ch, old, s2) = await stablyDamaged();
        nowMs += Profile.unverifiedRetrySeconds * 1000;
        ch.injectFailure(const NetworkError('cut'), op: 'delete', times: 1000);
        await b.flush().catchError((_) {});
        ch.clearFailures();
        expect(newCopies(ch, old), hasLength(2), reason: 'not deleted yet');
        nowMs += Profile.unverifiedRetrySeconds * 1000;
        await b.flush();
        expect(newCopies(ch, old), hasLength(1), reason: 'picked up later');
        expect(ch.pinned, contains(newCopies(ch, old).single));
        s2.keys.dispose();
      },
    );

    test('CRYPTO-4.4-a (review of PR 68, fourth check, 3): the announced '
        'keys.bin not found is looked for at most once an hour', () async {
      final (b, ch, old, s2) = await stablyDamaged();
      var downloads = ch.calls['download'] ?? 0;
      await b.flush();
      expect(ch.calls['download'] ?? 0, downloads, reason: 'nothing due');
      nowMs += Profile.unverifiedRetrySeconds * 1000;
      downloads = ch.calls['download'] ?? 0;
      await b.flush();
      // The pinned copies looked at again, and the repair's own check.
      expect(ch.calls['download'] ?? 0, greaterThan(downloads + 1));
      s2.keys.dispose();
    });

    test('CRYPTO-4.4-a (review of PR 68, second check, М1): the recorded '
        'copies deleted from the channel — the whole history is searched, '
        'then a new copy is published', () async {
      final (b, ch, old, s2) = await stablyDamaged();
      for (final id in newCopies(ch, old)) {
        ch.deleteExternally(id);
      }
      ch.onDownload = null;
      nowMs += Profile.unverifiedRetrySeconds * 1000;
      final reads = ch.fullReads;
      final sends = ch.calls['sendDocument'] ?? 0;
      await b.flush();
      expect(ch.fullReads, greaterThan(reads), reason: 'a full search');
      expect(ch.calls['sendDocument'], sends + 1);
      expect(b.keysCopyUnverified, isFalse);
      expect(copiesOn(ch), hasLength(1));
      s2.keys.dispose();
    });

    test('CRYPTO-4.4-a (review of PR 68, second check, М1): killed after a '
        'send, before its message is recorded — the next attempt searches '
        'the whole history, finds and pins that copy, sends nothing', () async {
      final (b, ch, old, s2) = await stablyDamaged();
      final bytes = b.engine.sql.local('keys_unv_bytes')! as Uint8List;
      // What a kill leaves: the mark set, the copy sent, not recorded.
      b.engine.sql.setLocal('keys_unv_sending', 1);
      final lost = ch.post(null, fileName: keysFileName, bytes: bytes);
      old.add(lost); // reads back sound
      nowMs += Profile.unverifiedRetrySeconds * 1000;
      final reads = ch.fullReads;
      final sends = ch.calls['sendDocument'] ?? 0;
      await b.flush();
      expect(ch.fullReads, greaterThan(reads), reason: 'a full search');
      expect(ch.calls['sendDocument'] ?? 0, sends, reason: 'nothing sent');
      expect(b.keysCopyUnverified, isFalse);
      expect(copiesOn(ch), [lost]);
      expect(ch.pinned, contains(lost));
      s2.keys.dispose();
    });

    test('CRYPTO-4.4-a (review of PR 68, В): a later republished copy of '
        'the replaced file goes with it', () async {
      final s = await create();
      s.recoveryKey!.dispose();
      final a = await open('A', s);
      await a.flush();
      final original = keysCopies().single;
      // A republication of the current file, as the repair makes.
      final dup = channel.post(
        null,
        fileName: keysFileName,
        bytes: await channel.downloadDocument(original),
      );
      await channel.setPinned(dup, pinned: true);
      final r = await a.changePassword(pw(newPw), keysService: fastKeys());
      expect(r, KeysUpdateResult.done);
      expect(keysCopies(), hasLength(1), reason: 'both copies of the old file');
      expect(keysCopies().single, isNot(anyOf(original, dup)));
      await expectLater(login(oldPw), throwsA(isA<WrongPasswordException>()));
    });

    test(
      'CRYPTO-4.4-b (review of PR 64, minor 3): a change killed between '
      'sending its keys.bin and the pin leaves a copy nobody announces; '
      'the first pass after a restart deletes it (crash bench, '
      'keys_crash_test.dart) — the forgotten password opens nothing',
      () async {
        final s = await create();
        s.recoveryKey!.dispose();
        final a = await open('A', s);
        await a.flush();
        // The pin never happens: the process is "killed" there.
        channel.injectFailure(
          const ChannelError(400, 'killed'),
          op: 'pin',
          times: 1000,
        );
        await expectLater(
          a.changePassword(
            pw('a forgotten long password'),
            keysService: fastKeys(),
          ),
          throwsA(isA<ChannelException>()),
        );
        expect(keysCopies(), hasLength(2), reason: 'the unannounced copy');
        expect(a.keysCopyUnverified, isTrue, reason: 'kept before the send');
        final config = a.config;
        await host.closeProfile('A');
        final again = channel.reopen();
        channel = again;
        final ring = (await login(oldPw)).keys;
        final a2 = await host.openProfile(
          config.copyWith(backend: again, keys: ring),
        );
        await a2.flush();
        // Review of PR 68, 4: never announced — never republished; the copy
        // goes at once, not at the next change (it would be the newest
        // pinned copy a new device logs in with, CRYPTO-4.3-f).
        expect(a2.keysCopyUnverified, isFalse);
        expect(keysCopies(), hasLength(1), reason: 'the unannounced copy gone');
        await expectLater(
          login('a forgotten long password'),
          throwsA(isA<WrongPasswordException>()),
        );
        final r = await a2.changePassword(pw(newPw), keysService: fastKeys());
        expect(r, KeysUpdateResult.done);
        expect(keysCopies(), hasLength(1));
        await expectLater(
          login('a forgotten long password'),
          throwsA(isA<WrongPasswordException>()),
        );
        final c = await login(newPw);
        c.keys.dispose();
      },
    );

    test('CRYPTO-4.4-c: a new recovery key opens the storage, the old one '
        'does not', () async {
      final s = await create();
      final oldRk = s.recoveryKey!;
      final a = await open('A', s);
      await a.flush();
      final (r, rk) = await a.newRecoveryKey(keysService: fastKeys());
      expect(r, KeysUpdateResult.done);
      final viaNew = await openStorage(
        crypto: crypto,
        channel: channel,
        recoveryKey: rk,
        keysService: fastKeys(),
      );
      viaNew.keys.dispose();
      await expectLater(
        openStorage(
          crypto: crypto,
          channel: channel,
          recoveryKey: oldRk,
          keysService: fastKeys(),
        ),
        throwsA(isA<WrongRecoveryKeyException>()),
      );
      rk.dispose();
      oldRk.dispose();
    });

    test('review of PR 64 (verifier): newRecoveryKey calls beforeSend only '
        'when its keys.bin is about to go out — a sync failing before it '
        'leaves nothing sent and beforeSend not called', () async {
      final s = await create();
      s.recoveryKey!.dispose();
      final a = await open('A', s);
      await a.flush();
      final sentBefore = channel.messages.length;
      channel.online = false;
      var called = 0;
      await expectLater(
        a.newRecoveryKey(keysService: fastKeys(), beforeSend: () => called++),
        throwsA(isA<NetworkError>()),
      );
      expect(called, 0);
      expect(channel.messages.length, sentBefore);
      channel.online = true;
      final (r, rk) = await a.newRecoveryKey(
        keysService: fastKeys(),
        beforeSend: () => called++,
      );
      rk.dispose();
      expect(r, KeysUpdateResult.done);
      expect(called, 1);
    });

    test(
      'CRYPTO-4.3-f: a login with an old copy (rollback) is held after '
      'catch-up and sends nothing until the current password; ATTACK',
      () async {
        final s = await create();
        s.recoveryKey!.dispose();
        final a = await open('A', s);
        await a.flush();
        final oldBytes = await channel.downloadDocument(keysCopies().single);
        await a.changePassword(pw(newPw), keysService: fastKeys());
        // The attacker puts the old file back (pinned: tried first).
        final back = channel.post(
          null,
          fileName: keysFileName,
          bytes: oldBytes,
        );
        await channel.setPinned(back, pinned: true);
        events.clear();
        final c = await open('C', await login(oldPw));
        await c.flush();
        expect(c.keysHeld, isTrue);
        expect(
          events.whereType<KeysNotAccepted>().single.decision,
          KeysDecision.rejectUnannounced, // a new device knows no older file
        );
        final before = channel.messages.length;
        c.mkdirs('не уйдёт');
        await c.flush();
        files['held'] = MemorySource(patternBytes(3000, 1));
        c.putFile('held', 'held.bin');
        expect(await c.runTransfers(), 0, reason: 'no part uploads');
        await expectLater(c.snapshotNow(), throwsStateError);
        expect(channel.messages.length, before, reason: 'nothing is sent');
        await expectLater(
          c.unlock(password: pw(oldPw), keysService: fastKeys()),
          throwsA(isA<WrongPasswordException>()),
        );
        await c.unlock(password: pw(newPw), keysService: fastKeys());
        expect(c.keysHeld, isFalse);
        await a.flush();
        expect(a.children(null).map((n) => n.name), ['не уйдёт']);
      },
    );

    test('CRYPTO-4.5, CRYPTO-10-a: a rotation wins (KeysChanged: the app '
        'stores the ring), the other device asks for the new password and '
        'goes on (KeysChanged after it); objects are re-encrypted; states '
        'converge', () async {
      final s = await create();
      s.recoveryKey!.dispose();
      final a = await open('A', s);
      final b = await open('B', await login(oldPw));
      files['f'] = MemorySource(patternBytes(5000, 7));
      a.putFile('f', 'Документы/f.bin');
      await a.runTransfers();
      await b.flush();
      events.clear();
      final r = await a.rotate(pw(newPw), keysService: fastKeys());
      expect(r.won, isTrue);
      expect(r.verified, isTrue);
      r.recoveryKey!.dispose();
      expect(events.whereType<KeysChanged>().map((e) => e.profile), ['A']);
      expect(a.engine.keyVersion, 2);
      expect(keysCopies(), hasLength(1));
      await b.flush();
      expect(b.needsPassword, isTrue);
      expect(events.whereType<PasswordNeeded>().map((e) => e.profile), ['B']);
      b.mkdirs('во время ротации');
      await expectLater(
        b.unlock(password: pw(oldPw), keysService: fastKeys()),
        throwsA(isA<WrongPasswordException>()),
      );
      expect(events.whereType<KeysChanged>().map((e) => e.profile), [
        'A',
      ], reason: 'not on the wrong password, not while asked');
      await b.unlock(password: pw(newPw), keysService: fastKeys());
      expect(b.needsPassword, isFalse);
      expect(events.whereType<KeysChanged>().map((e) => e.profile), ['A', 'B']);
      expect(await a.reencrypt(), 1);
      expect(a.rotationStatus().remaining, 0);
      await b.flush();
      await a.flush();
      expect(hexOf(a.engine.stateHash()), hexOf(b.engine.stateHash()));
      expect(a.children(null).map((n) => n.name).toSet(), {
        'Документы',
        'во время ротации',
      });
      b.download('Документы/f.bin', 'out');
      await b.runTransfers();
      expect(sinks['out']!.bytes, patternBytes(5000, 7));
    });

    test('SYNC-4.3-g, item 2: the maintenance window re-encrypts what only '
        'this device knows to be old, nothing else', () async {
      final s = await create();
      s.recoveryKey!.dispose();
      final a = await open('A', s);
      files['old'] = MemorySource(patternBytes(5000, 7));
      files['late'] = MemorySource(patternBytes(6000, 8));
      a.putFile('old', 'old.bin');
      await a.runTransfers();
      final r = await a.rotate(pw(newPw), keysService: fastKeys());
      expect(r.won, isTrue);
      r.recoveryKey!.dispose();
      a.putFile('late', 'late.bin');
      await a.runTransfers();
      await a.flush();
      // As if the caption had been sealed before the switch of the key.
      a.engine.sql.exec(
        'UPDATE own_parts SET sent_version = 1 WHERE msg_id = '
        '(SELECT max(msg_id) FROM own_parts)',
      );
      expect(a.rotationStatus().remaining, 2);
      await a.runMaintenance(unmeteredOrPc: true);
      expect(a.rotationStatus().remaining, 1);
      expect(await a.reencrypt(), 1);
      expect(a.rotationStatus().remaining, 0);
    });

    test('SYNC-4.1-e, item 4: the maintenance window seals own captions '
        'again and rebuilds an own snapshot that readers reject after a '
        'rotation, the snapshot only without a metered network', () async {
      final s = await create();
      s.recoveryKey!.dispose();
      final a = await open('A', s);
      final r = await a.rotate(pw(newPw), keysService: fastKeys());
      r.recoveryKey!.dispose();
      files['late'] = MemorySource(patternBytes(6000, 8));
      a.putFile('late', 'late.bin');
      await a.runTransfers();
      await a.snapshotNow();
      // As if both had been sealed before the switch of the key.
      a.engine.sql
        ..exec('UPDATE own_parts SET key_version = 1')
        ..setLocal('own_snapshots', [
          for (final e in a.engine.sql.local('own_snapshots')! as List)
            [(e as List)[0], e[1], 1, e[3]],
        ]);
      final parts = Reencryptor(engine: a.engine, channel: channel);
      final stale = a.snapshots.ownSnapshotsToRebuild().single;
      expect(parts.partsToReseal(), isNotEmpty);
      await a.runMaintenance(unmeteredOrPc: false);
      expect(parts.partsToReseal(), isEmpty);
      expect(a.snapshots.ownSnapshotsToRebuild(), hasLength(1));
      await a.runMaintenance(unmeteredOrPc: true);
      expect(a.snapshots.ownSnapshotsToRebuild(), isEmpty);
      expect(await channel.getMessages(stale), everyElement(isNull));
      expect(await a.snapshots.findSnapshots(), hasLength(1));
    });

    test('CRYPTO-4.5-g: Profile.reencrypt moves the files of a container '
        'into a new one with new keys; the other device reads them from '
        'there and the old container is left without live files', () async {
      final s = await create();
      s.recoveryKey!.dispose();
      final a = await open('A', s);
      final b = await open('B', await login(oldPw));
      final batch = a.newUploadBatch();
      for (var i = 0; i < 3; i++) {
        files['s$i'] = MemorySource(patternBytes(700 + i, 20 + i));
        a.putFile('s$i', 'Мелкие/s$i.bin', batch: batch);
      }
      await a.runTransfers();
      await b.flush();
      Map<String, Object?> box() => a.engine.sql.one(
        'SELECT object_id, fk FROM objects WHERE type = 7 AND state = 0 AND '
        'EXISTS (SELECT 1 FROM objects f WHERE f.container = '
        'objects.object_id AND f.state = 0)',
      )!;
      final before = box();
      final fks = a.engine.sql
          .select('SELECT fk FROM objects WHERE type = 1 AND state = 0')
          .map((r) => hexOf(r['fk']! as Uint8List))
          .toSet();
      expect(fks, hasLength(3));

      final r = await a.rotate(pw(newPw), keysService: fastKeys());
      expect(r.won, isTrue);
      r.recoveryKey!.dispose();
      await b.flush();
      await b.unlock(password: pw(newPw), keysService: fastKeys());
      expect(a.rotationStatus().remaining, 3);
      expect(await a.reencrypt(), 3);
      expect(a.rotationStatus().remaining, 0);
      expect(await a.reencrypt(), 0);
      await b.flush();
      await a.flush();
      expect(hexOf(a.engine.stateHash()), hexOf(b.engine.stateHash()));
      final after = box();
      expect(after['object_id'], isNot(before['object_id']));
      expect(after['fk'], isNot(before['fk']));
      final live = b.engine.sql.select(
        'SELECT fk, container FROM objects WHERE type = 1 AND state = 0',
      );
      expect(live, hasLength(3));
      for (final f in live) {
        expect(f['container'], after['object_id']);
        expect(fks, isNot(contains(hexOf(f['fk']! as Uint8List))));
      }
      expect(a.repacker.hasJobs, isFalse);
      for (var i = 0; i < 3; i++) {
        b.download('Мелкие/s$i.bin', 'out$i');
      }
      await b.runTransfers();
      for (var i = 0; i < 3; i++) {
        expect(sinks['out$i']!.bytes, patternBytes(700 + i, 20 + i));
      }
    });

    test('CRYPTO-4.5-d: two rotations at once: the first wins, the loser '
        'drops its file and key and enters the winner password', () async {
      final s = await create();
      s.recoveryKey!.dispose();
      final a = await open('A', s);
      final b = await open('B', await login(oldPw));
      await a.flush();
      await b.flush();
      final results = await Future.wait([
        a.rotate(pw(newPw), keysService: fastKeys()),
        b.rotate(pw('the password of device B'), keysService: fastKeys()),
      ]);
      expect(results.where((r) => r.won), hasLength(1));
      final (winner, loser) = results[0].won ? (a, b) : (b, a);
      final winPw = results[0].won ? newPw : 'the password of device B';
      for (final r in results) {
        r.recoveryKey?.dispose();
      }
      await loser.flush();
      expect(loser.needsPassword, isTrue);
      expect(keysCopies(), hasLength(1), reason: 'loser file deleted');
      // CRYPTO-10-a: the winner once; the loser only after the password.
      Iterable<String> changed() =>
          events.whereType<KeysChanged>().map((e) => e.profile);
      await winner.flush();
      expect(changed(), [winner.id]);
      await loser.unlock(password: pw(winPw), keysService: fastKeys());
      expect(changed(), [winner.id, loser.id]);
      loser.mkdirs('после гонки');
      await loser.flush();
      await winner.flush();
      expect(hexOf(winner.engine.stateHash()), hexOf(loser.engine.stateHash()));
      expect(winner.engine.keyVersion, 2);
      expect(loser.engine.keyVersion, 2);
    });

    test('CRYPTO-4.5-d, CRYPTO-10-a: a rotation interrupted after it was '
        'queued is decided after a restart; the new key is not lost (review '
        'of PR 3, H1); KeysChanged only once decided', () async {
      final s = await create();
      s.recoveryKey!.dispose();
      final a = await open('A', s);
      await a.flush();
      channel.injectFailure(
        const NetworkError('down'),
        op: 'sendText',
        times: 1000,
      );
      final r = await a.rotate(pw(newPw), keysService: fastKeys());
      expect(r.pending, isTrue);
      r.recoveryKey!.dispose();
      expect(events.whereType<KeysChanged>(), isEmpty, reason: 'undecided');
      expect(a.rotationPending, isTrue);
      expect(a.engine.keyVersion, 1);
      final config = a.config;
      await host.closeProfile('A');
      final again = channel.reopen();
      final ring = (await openStorage(
        crypto: crypto,
        channel: again,
        password: pw(oldPw),
        keysService: fastKeys(),
      )).keys;
      final a2 = await host.openProfile(
        config.copyWith(backend: again, keys: ring),
      );
      await a2.flush();
      expect(a2.rotationPending, isFalse);
      expect(events.whereType<KeysChanged>().map((e) => e.profile), ['A']);
      expect(a2.engine.keyVersion, 2);
      expect(a2.engine.keys.hasVersion(2), isTrue);
      expect(a2.needsPassword, isFalse);
      a2.mkdirs('после перезапуска');
      await a2.flush();
      final b = await open(
        'B',
        await openStorage(
          crypto: crypto,
          channel: again,
          password: pw(newPw),
          keysService: fastKeys(),
        ),
        on: again,
      );
      await b.flush();
      expect(b.children(null).map((n) => n.name), ['после перезапуска']);
    });

    test('CRYPTO-4.4-a: two password changes at once: the file announced '
        'last is never deleted (review of PR 3, H2, M1)', () async {
      final s = await create();
      s.recoveryKey!.dispose();
      final a = await open('A', s);
      final b = await open('B', await login(oldPw));
      await a.flush();
      await b.flush();
      const pa = 'password of device A here';
      const pb = 'password of device B here';
      await Future.wait([
        a.changePassword(pw(pa), keysService: fastKeys()),
        b.changePassword(pw(pb), keysService: fastKeys()),
      ]);
      await a.flush();
      await b.flush();
      final announced = a.engine.announcedKeysHash!;
      expect(hexOf(b.engine.announcedKeysHash!), hexOf(announced));
      // Whichever won, its password logs in and opens the announced file.
      OpenedStorage? opened;
      for (final p in [pa, pb]) {
        try {
          final o = await login(p);
          if (hexOf(o.keysHash) == hexOf(announced)) {
            opened = o;
          } else {
            o.keys.dispose();
          }
        } on WrongPasswordException {
          continue;
        }
      }
      expect(opened, isNotNull, reason: 'the announced file is in the channel');
      opened!.keys.dispose();
      await expectLater(login(oldPw), throwsA(isA<WrongPasswordException>()));
    });
  });
}

/// The next document arrives, its answer is lost.
final class _LostAnswer extends InMemoryChannelBackend {
  _LostAnswer() : super(random: null);
  bool loseAnswer = false;

  @override
  Future<SentMessage> sendPart(
    String fileName,
    int length,
    Stream<List<int>> bytes, {
    required Future<String> Function() caption,
  }) async {
    final sent = await super.sendPart(
      fileName,
      length,
      bytes,
      caption: caption,
    );
    if (!loseAnswer) return sent;
    loseAnswer = false;
    throw const ChannelNotFound('reported failed after it arrived');
  }
}
