// The core host connected to the app (plan/STAGE_03.md, 3b «Подключить
// 3d»; docs/ARCHITECTURE.md 10), through the same ProfileSessions the app
// uses, with the real core over an in-memory channel:
//   - AccountStateChanged → the account notices; «ok» resumes transfers;
//   - the user's own logout is not «сеанс завершён»;
//   - «Передача и сеть» reach an open profile at once;
//   - «Данные и обслуживание» → MaintenanceSchedule;
//   - synced settings ↔ the default profile;
//   - a changed key ring is stored (CRYPTO-10-a).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/account/account_state.dart';
import 'package:mnemos/src/account/channel_notice.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/core/sessions.dart';
import 'package:mnemos/src/security/storage_unlock_screen.dart';
import 'package:mnemos/src/transfer_settings.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:sqlite3/sqlite3.dart';

late CryptoPrimitives crypto;

KeysService fastKeys() => KeysService(
  crypto,
  opsLimit: KeysFormat.minOpsLimit,
  memLimitKiB: KeysFormat.minMemLimitKiB,
);

Uint8List pw(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  late InMemoryChannelBackend channel;
  late CoreHost host;
  late SettingsStore store;
  late ProfileSessions sessions;
  late List<AccountStateChanged> account;
  final dbs = <Database>[];
  Future<void> Function(OpenProfile o, KeyRing ring)? keysHook;
  late List<(String, KeysNotice?)> keysNotices;
  late List<(String, KeysCopyKind?)> copyStuck;
  late List<(String, List<ChannelProblem>)> channelChecks;
  late List<(String, List<ChannelProblem>)> lastKnown;

  setUp(() async {
    channel = InMemoryChannelBackend();
    host = CoreHost(crypto: crypto, sleep: (_) async {});
    store = SettingsStore(MemorySettingsFile());
    await store.load();
    account = [];
    sessions = ProfileSessions(
      host: host,
      settings: store,
      onAccountState: account.add,
      onKeysChanged: (o, ring) async => keysHook?.call(o, ring),
      onKeysNotice: (id, n) => keysNotices.add((id, n)),
      onCopyStuck: (id, k) => copyStuck.add((id, k)),
      onChannelCheck: (id, p, _) => channelChecks.add((id, p)),
      onChannelLastKnown: (id, p) => lastKnown.add((id, p)),
    );
    channelChecks = [];
    lastKnown = [];
    keysNotices = [];
    copyStuck = [];
    keysHook = null;
  });

  tearDown(() async {
    sessions.dispose();
    await host.dispose();
    for (final d in dbs) {
      d.close();
    }
    dbs.clear();
  });

  Future<(ProfileRecord, ProfileConfig)> newProfile(String id) async {
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      password: pw('correct horse battery staple'),
      keysService: fastKeys(),
    );
    s.recoveryKey?.dispose();
    final db = sqlite3.openInMemory();
    dbs.add(db);
    final record = ProfileRecord(
      id: id,
      name: 'Личное',
      chatId: channel.chatId,
      storageId: s.storageId,
      deviceId: crypto.randomBytes(16),
    );
    return (
      record,
      ProfileConfig(
        id: id,
        db: db,
        sqlite: sqlite3,
        backend: channel,
        keys: s.keys,
        storageId: s.storageId,
        deviceId: record.deviceId,
        deviceName: 'test',
        sources: (_) => null,
        sinks: (k, {required resumeAt}) async => MemorySink(),
        batchDelay: Duration.zero,
        loginKeys: AcceptedKeys(
          hash: s.keysHash,
          keyVersion: s.keys.currentVersion,
        ),
      ),
    );
  }

  Future<void> settle() async {
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  test('CRYPTO-4.4-a (review of PR 68, second check, М2): a copy given up '
      'on reaches the keys banner after a pass, with the kind of the change; '
      'it goes once the record does', () async {
    final (r, c) = await newProfile('p1');
    final p = await sessions.openProfile(r, c, isDefault: true);
    await p.flush();
    await settle();
    expect(copyStuck.where((e) => e.$2 != null), isEmpty);
    // What a new recovery key leaves after 5 failed later checks: the bytes
    // of the file announced, checked a moment ago (the next check is a
    // day away).
    final (done, rk) = await p.newRecoveryKey(keysService: fastKeys());
    rk.dispose();
    expect(done, KeysUpdateResult.done);
    final current = channel.messages.lastWhere(
      (m) => m.fileName == keysFileName,
    );
    final sql = p.engine.sql;
    sql.setLocal('keys_unv_bytes', await channel.downloadDocument(current.id));
    sql.setLocal('keys_unv_replaced', 0);
    sql.setLocal('keys_unv_bad', Profile.unverifiedMaxChecks);
    sql.setLocal('keys_unv_kind', KeysCopyKind.recoveryKey.index);
    sql.setLocal(
      'keys_unv_tried_s',
      DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    expect(p.keysCopyStuckKind, KeysCopyKind.recoveryKey);
    await p.flush();
    await settle();
    expect(copyStuck.last, ('p1', KeysCopyKind.recoveryKey));
    // The copy confirmed (the record forgotten): the banner goes.
    sql.setLocal('keys_unv_bytes', null);
    await p.flush();
    await settle();
    expect(copyStuck.last, ('p1', null));
  });

  test('stage 3 review, В9: an opening that fails lets go of the TDLib '
      'client, the database and the keys it was given', () async {
    final (record, config) = await newProfile('p-release');
    dbs.remove(config.db);
    await host.dispose(); // host.openProfile now throws.
    await expectLater(
      sessions.openProfile(record, config, isDefault: true),
      throwsStateError,
    );
    expect(sessions[record.id], isNull);
    expect(() => config.keys.dupKey, throwsA(anything)); // disposed
    expect(() => config.db.select('SELECT 1'), throwsA(anything));
    await expectLater(channel.sendText('x'), throwsA(isA<ChannelError>()));
  });

  test('AccountStateChanged reaches the notices; «ok» clears them', () async {
    final (r, c) = await newProfile('p1');
    final p = await sessions.openProfile(r, c, isDefault: true);
    await p.flush();
    channel.restrict(
      RestrictionKind.frozen,
      signal: true,
      appealLink: 'https://t.me/x',
    );
    await settle();
    expect(account.map((e) => e.status), [AccountStatus.frozen]);
    expect(account.single.profile, 'p1');
    expect(account.single.appealLink, 'https://t.me/x');

    // The same events drive the notices provider of the interface.
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notices = container.read(accountNoticesProvider.notifier);
    for (final e in account) {
      notices.onEvent(e);
    }
    expect(
      container.read(accountNoticesProvider)['p1']!.kind,
      AccountNoticeKind.frozen,
    );

    channel.lift(signal: true);
    await settle();
    expect(account.last.status, AccountStatus.ok);
    notices.onEvent(account.last);
    expect(container.read(accountNoticesProvider), isEmpty);
  });

  test('a lift resumes waiting transfers (runTransfers on «ok»)', () async {
    final (r, c) = await newProfile('p1');
    final p = await sessions.openProfile(r, c, isDefault: true);
    await p.flush();
    channel.restrict(RestrictionKind.frozen, signal: true);
    await settle();
    // A folder made while frozen waits on the device.
    p.mkdirs('/Фото');
    await settle();
    expect(p.hasPendingWork, isFalse, reason: 'held writes are not work');
    final before = channel.calls['sendText'] ?? 0;
    channel.lift(signal: true);
    await settle();
    await p.flush();
    expect((channel.calls['sendText'] ?? 0) > before, isTrue);
  });

  test('SYNC-13-b (review A of PR 125, M4): after a restart without '
      'network the banner of a channel last seen public is shown by what '
      'the profile remembers, and that is no answer of a check: nothing is '
      'confirmed and no public channel is seen anew (SYNC-13-e)', () async {
    channel.setCheck(const ChannelCheck(isPublic: true), signal: false);
    final (r, c) = await newProfile('p1');
    await sessions.openProfile(r, c, isDefault: true);
    await settle();
    expect(channelChecks.single.$1, 'p1');
    expect(channelChecks.single.$2, [ChannelProblem.public]);
    expect(lastKnown, isEmpty);
    await sessions.closeAll();
    channelChecks.clear();

    // Started again, offline: the check of the opening does not answer.
    final offline = channel.reopen()..online = false;
    final keys = await openStorage(
      crypto: crypto,
      channel: channel.reopen(),
      password: pw('correct horse battery staple'),
      keysService: fastKeys(),
    );
    await sessions.openProfile(
      r,
      ProfileConfig(
        id: c.id,
        db: c.db,
        sqlite: sqlite3,
        backend: offline,
        keys: keys.keys,
        storageId: c.storageId,
        deviceId: c.deviceId,
        deviceName: 'test',
        sources: (_) => null,
        sinks: (k, {required resumeAt}) async => MemorySink(),
        batchDelay: Duration.zero,
      ),
      isDefault: true,
    );
    await settle();
    expect(lastKnown.single.$1, 'p1');
    expect(lastKnown.single.$2, [ChannelProblem.public]);
    expect(channelChecks, isEmpty, reason: 'no check has answered');

    // The network is back, the app returns to the screen: now an answer.
    offline.online = true;
    sessions.recheckChannels();
    await settle();
    expect(channelChecks.single.$1, 'p1');
    expect(channelChecks.single.$2, [ChannelProblem.public]);
    expect(lastKnown, hasLength(1));
  });

  test('SYNC-13-b, SYNC-13-d: a public channel reaches the channel banner; '
      'private again, the banner goes', () async {
    channel.setCheck(const ChannelCheck(isPublic: true), signal: false);
    final (r, c) = await newProfile('p1');
    await sessions.openProfile(r, c, isDefault: true);
    await settle();
    expect(channelChecks.last.$1, 'p1');
    expect(channelChecks.last.$2, [ChannelProblem.public]);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final n = container.read(channelNoticesProvider.notifier)
      ..onCheck('p1', channelChecks.last.$2);
    expect(container.read(channelNoticesProvider), {
      'p1': ChannelNotice.public,
    });
    channel.setCheck(ChannelCheck.fine);
    await settle();
    expect(channelChecks.last.$2, isEmpty);
    n.onCheck('p1', channelChecks.last.$2);
    expect(container.read(channelNoticesProvider), isEmpty);
    n
      ..onCheck('p1', [ChannelProblem.public])
      ..clear('p1');
    expect(container.read(channelNoticesProvider), isEmpty);
  });

  test('events of a closed profile are dropped; closing clears its '
      'notice', () async {
    final closed = <String>[];
    sessions.dispose();
    sessions = ProfileSessions(
      host: host,
      settings: store,
      onAccountState: account.add,
      onClosed: closed.add,
    );
    final (r, c) = await newProfile('p1');
    await sessions.openProfile(r, c, isDefault: true);
    // The session ends and the profile closes before the host's event is
    // delivered.
    channel.endSession();
    await sessions.closeProfile('p1');
    expect(closed, ['p1']);
    await settle();
    expect(account, isEmpty);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final n = container.read(accountNoticesProvider.notifier)
      ..onEvent(const AccountStateChanged('p1', AccountStatus.spam))
      ..clear('p1');
    expect(container.read(accountNoticesProvider), isEmpty);
    n.clear('p1'); // nothing to clear: fine
  });

  test('«Данные и обслуживание» apply to the open profile at once', () async {
    final (r, c) = await newProfile('p1');
    final p = await sessions.openProfile(r, c, isDefault: true);
    expect(p.schedule.integrityEveryDays, 7);
    await store.set('integrity_every_days', 0);
    await store.set('compact_yearly', false);
    expect(p.schedule.integrityEveryDays, 0);
    expect(p.schedule.compactEveryDays, 0);
  });

  test('settings are re-read only when synced values changed, not after '
      'every sync pass (review)', () async {
    final (r, c) = await newProfile('p1');
    final p = await sessions.openProfile(r, c, isDefault: true);
    var notified = 0;
    store.addListener(() => notified++);
    for (var i = 0; i < 5; i++) {
      await p.sync();
    }
    await settle();
    expect(notified, 0);
    // Another device changes a synced setting: it arrives.
    p.setSetting('profile', 'trash_days', 90);
    await p.flush();
    await p.sync();
    await settle();
    expect(store.value('trash_days'), 90);
  });

  test('a revoked session is shown', () async {
    final (r, c) = await newProfile('p1');
    await sessions.openProfile(r, c, isDefault: true);
    channel.endSession();
    await settle();
    expect(account.map((e) => e.status), [AccountStatus.sessionEnded]);
  });

  test('«Передача и сеть» apply to the open profile at once', () async {
    final (r, c) = await newProfile('p1');
    final p = await sessions.openProfile(r, c, isDefault: true);
    expect(p.scheduler.policy.parallel, 2);
    expect(p.guard.recheck, const Duration(hours: 6));
    await store.set('parallel_transfers', 3);
    await store.set('upload_speed_limit', 5);
    await store.set('restriction_recheck_hours', 12);
    expect(p.scheduler.policy.parallel, 3);
    expect(p.scheduler.policy.uploadBytesPerSecond, 625000);
    expect(p.guard.recheck, const Duration(hours: 12));
    await store.set('caution_mode', 'gentle');
    expect(p.scheduler.policy.parallel, 1);
  });

  test('a profile opens with the policy, recheck and maintenance schedule '
      'of the settings', () async {
    await store.set('parallel_transfers', 4);
    await store.set('restriction_recheck_hours', 24);
    await store.set('integrity_every_days', 30);
    await store.set('compact_yearly', false);
    final (r, c) = await newProfile('p1');
    final p = await sessions.openProfile(r, c, isDefault: false);
    expect(p.scheduler.policy.parallel, 4);
    expect(p.guard.recheck, const Duration(hours: 24));
    expect(p.schedule.integrityEveryDays, 30);
    expect(p.schedule.compactEveryDays, 0);
  });

  test('maintenanceScheduleOf: defaults are 7 days and once a year', () {
    final s = maintenanceScheduleOf(store);
    expect(s.integrityEveryDays, 7);
    expect(s.compactEveryDays, 365);
  });

  test('synced settings: a new storage receives the local «app» values; '
      'profile settings become editable', () async {
    await store.set('theme', 'clio');
    expect(store.canEdit(store.definition('trash_days')!), isFalse);
    final (r, c) = await newProfile('p1');
    final p = await sessions.openProfile(
      r,
      c,
      isDefault: true,
      newStorage: true,
    );
    expect(p.settings('app')['theme'], 'clio');
    expect(store.canEdit(store.definition('trash_days')!), isTrue);
    await store.set('trash_days', 60);
    expect(p.settings('profile')['trash_days'], 60);
    await sessions.closeProfile('p1');
    expect(store.hasStorage, isFalse);
  });

  test('only the default profile carries synced settings', () async {
    final (r, c) = await newProfile('p2');
    await sessions.openProfile(r, c, isDefault: false);
    expect(store.hasStorage, isFalse);
  });

  group('keys in the system key store (CRYPTO-10-a)', () {
    test('MK of every version round-trips; strict mode removes them', () async {
      final vault = MemoryKeyVault();
      final keys = ProfileKeyStore(vault, crypto);
      final ring = KeyRing(crypto, currentVersion: 2)
        ..addMaster(1, crypto.randomKey())
        ..addMaster(2, crypto.randomKey());
      await keys.saveMasters('p1', ring, strict: false);
      expect(
        () => keys.saveMasters('p1', ring, strict: true),
        throwsStateError,
      );
      final back = (await keys.loadMasters('p1'))!;
      expect(back.currentVersion, 2);
      for (final v in [1, 2]) {
        expect(back.master(v).extractBytes(), ring.master(v).extractBytes());
      }
      back.dispose();
      ring.dispose();
      await keys.deleteMasters('p1');
      expect(await keys.loadMasters('p1'), isNull);
      expect(vault.values.keys.where((k) => k.contains('.mk.')), isEmpty);
    });

    test('random keys are made only for a new profile and then kept; a '
        'missing key is an error, never silently a new key (review: a '
        'restored backup without the key store); deleting a profile removes '
        'all of its keys and no other', () async {
      final vault = MemoryKeyVault();
      final keys = ProfileKeyStore(vault, crypto);
      await expectLater(
        keys.databaseKey('p1'),
        throwsA(isA<ProfileKeyMissing>()),
      );
      await expectLater(keys.tdlibKey('p1'), throwsA(isA<ProfileKeyMissing>()));
      final db1 = await keys.databaseKey('p1', create: true);
      expect(await keys.databaseKey('p1'), db1);
      expect(await keys.tdlibKey('p1', create: true), isNot(db1));
      vault.values['mnemos.p1.tdlib'] = Uint8List(5); // damaged
      await expectLater(keys.tdlibKey('p1'), throwsA(isA<ProfileKeyMissing>()));
      await keys.databaseKey('p11', create: true);
      await keys.deleteAll('p1');
      expect(vault.values.keys, ['mnemos.p11.db']);
    });

    test('a damaged or missing current version reads as no keys', () async {
      final vault = MemoryKeyVault();
      final keys = ProfileKeyStore(vault, crypto);
      vault.values['mnemos.p1.mk.current'] = Uint8List.fromList([0xff]);
      expect(await keys.loadMasters('p1'), isNull);
      vault.values['mnemos.p1.mk.current'] = Uint8List.fromList(
        utf8.encode('1'),
      );
      expect(await keys.loadMasters('p1'), isNull);
    });

    test('stage 3 review, minor 10: a missing or damaged old version reads '
        'as no keys (the opener says ProfileKeyMissing), never as a ring '
        'that cannot read the older data', () async {
      final vault = MemoryKeyVault();
      final keys = ProfileKeyStore(vault, crypto);
      final ring = KeyRing(crypto, currentVersion: 3)
        ..addMaster(1, crypto.randomKey())
        ..addMaster(2, crypto.randomKey())
        ..addMaster(3, crypto.randomKey());
      await keys.saveMasters('p1', ring, strict: false);
      ring.dispose();
      final whole = (await keys.loadMasters('p1'))!;
      expect(whole.versions.toSet(), {1, 2, 3});
      whole.dispose();
      final v2 = vault.values['mnemos.p1.mk.2']!;
      vault.values.remove('mnemos.p1.mk.2');
      expect(await keys.loadMasters('p1'), isNull);
      vault.values['mnemos.p1.mk.2'] = Uint8List(5); // damaged
      expect(await keys.loadMasters('p1'), isNull);
      vault.values['mnemos.p1.mk.2'] = v2;
      expect(await keys.loadMasters('p1'), isNotNull);
    });
  });

  group('profiles.json', () {
    ProfileRecord rec(String id) => ProfileRecord(
      id: id,
      name: 'n$id',
      chatId: -100,
      storageId: Uint8List(16),
      deviceId: Uint8List(16),
    );

    test('ids are random and never reused; the first profile is the '
        'default; order is kept', () {
      var l = ProfileList.empty;
      final id = l.newId(crypto.randomBytes);
      expect(id, matches(RegExp(r'^p-[0-9a-f]{8}$')));
      l = l.put(rec('p-b')).put(rec('p-a')).put(rec('p-0000000b'));
      expect(l.profiles.map((p) => p.id), ['p-b', 'p-a', 'p-0000000b']);
      expect(l.defaultProfile!.id, 'p-b');
      l = l.withDefault('p-a').remove('p-a');
      expect(l.defaultProfile!.id, 'p-b');
      // A taken id is drawn again.
      var n = 0;
      final again = l.newId(
        (k) => n++ == 0 ? hexDecode('0000000b') : crypto.randomBytes(k),
      );
      expect(again, isNot('p-0000000b'));
    });

    test('round trip; broken entries are skipped', () {
      final l = ProfileList.empty.put(rec('p1')).put(rec('p2'));
      final back = ProfileList.fromJson(jsonDecode(jsonEncode(l.toJson())));
      expect(back.profiles.map((p) => p.id), ['p1', 'p2']);
      final j = l.toJson();
      (j['profiles']! as List).add({'id': 'p3'});
      expect(ProfileList.fromJson(j).profiles.length, 2);
      // Another format or version is never «no profiles» (review).
      expect(
        () => ProfileList.fromJson({'x': 1}),
        throwsA(isA<ProfilesDamaged>()),
      );
      expect(
        () => ProfileList.fromJson({
          'mnemos_profiles': 2,
          'profiles': <Object>[],
        }),
        throwsA(isA<ProfilesDamaged>()),
      );
    });

    test('a damaged or non-UTF-8 file is an error and stays on disk; a '
        'missing file is an empty list', () async {
      final dir = Directory.systemTemp.createTempSync('mnemos-profiles');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}${Platform.pathSeparator}profiles.json';
      final f = JsonProfilesFile(path);
      expect((await f.read()).isEmpty, isTrue);
      File(path).writeAsStringSync('{"mnemos_profiles": 1, "profiles": [');
      await expectLater(f.read(), throwsA(isA<ProfilesDamaged>()));
      File(path).writeAsBytesSync([0xff, 0xfe, 0x00]);
      await expectLater(f.read(), throwsA(isA<ProfilesDamaged>()));
      expect(File(path).existsSync(), isTrue);
      await f.write(ProfileList.empty.put(rec('p-1')));
      expect((await f.read()).profiles.single.id, 'p-1');
      expect(File('$path.tmp').existsSync(), isFalse);
    });
  });

  test('CRYPTO-4.3-g, requirements 8.5: the password state of a storage is '
      'kept in its record — when it opens, and when «Защитить» sets the '
      'password — so the wipe sees it while the profile is closed', () async {
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      prepared: prepareStorage(crypto: crypto, keysService: fastKeys()),
    );
    s.recoveryKey?.dispose();
    expect(s.passwordUnset, isTrue);
    final db = sqlite3.openInMemory();
    dbs.add(db);
    final record = ProfileRecord(
      id: 'p-0000000c',
      name: 'Работа',
      chatId: channel.chatId,
      storageId: s.storageId,
      deviceId: crypto.randomBytes(16),
    );
    final file = MemoryProfilesFile(ProfileList([record]));
    final c = ProviderContainer(
      overrides: [profilesFileProvider.overrideWithValue(file)],
    );
    addTearDown(c.dispose);
    final own = ProfileSessions(
      host: host,
      settings: store,
      onAccountState: account.add,
      onFlagsChanged: (o) => rememberPasswordState(
        c.read(profilesProvider.notifier),
        o.record.id,
        unset: o.profile.passwordUnset,
        accepted: o.profile.keysAccepted,
      ),
    );
    addTearDown(own.dispose);
    expect(record.storagePasswordUnset, isNull, reason: 'not known yet');
    final p = await own.openProfile(
      record,
      ProfileConfig(
        id: record.id,
        db: db,
        sqlite: sqlite3,
        backend: channel,
        keys: s.keys,
        storageId: s.storageId,
        deviceId: record.deviceId,
        deviceName: 'test',
        sources: (_) => null,
        sinks: (k, {required resumeAt}) async => MemorySink(),
        batchDelay: Duration.zero,
        loginKeys: AcceptedKeys(
          hash: s.keysHash,
          keyVersion: s.keys.currentVersion,
          flags: s.flags,
        ),
      ),
      isDefault: false,
    );
    await p.flush();
    await settle();
    expect(file.list.byId(record.id)!.passwordUnset, isTrue);
    expect(
      await p.changePassword(
        pw('a brand new long password'),
        keysService: fastKeys(),
      ),
      KeysUpdateResult.done,
    );
    await p.flush();
    await settle();
    expect(p.passwordUnset, isFalse);
    expect(file.list.byId(record.id)!.passwordUnset, isFalse);
    // Kept across a restart: profiles.json carries it.
    final back = ProfileList.fromJson(
      jsonDecode(jsonEncode(file.list.toJson())),
    );
    expect(back.byId(record.id)!.storagePasswordUnset, isFalse);
    await own.closeProfile(record.id);
  });

  group('CRYPTO-10-a: a changed key ring is stored', () {
    late MemoryKeyVault vault;
    late ProfileKeyStore keys;
    late MemoryProfilesFile file;

    Future<(ProfileRecord, ProfileConfig)> start({bool strict = false}) async {
      vault = MemoryKeyVault();
      keys = ProfileKeyStore(vault, crypto);
      final (r0, c) = await newProfile('p1');
      final r = r0.copyWith(strict: strict);
      file = MemoryProfilesFile(ProfileList([r], defaultId: r.id));
      if (!strict) await keys.saveMasters(r.id, c.keys, strict: false);
      keysHook = (o, ring) => storeChangedKeys(keys, file, o, ring: ring);
      return (r, c);
    }

    /// The app restarts: the profile opens with the ring from the vault,
    /// on its own database.
    Future<Profile> restart(ProfileRecord r, ProfileConfig c) async {
      await sessions.closeProfile(r.id);
      final ring = await keys.loadMasters(r.id);
      expect(ring, isNotNull);
      final again = channel.reopen();
      final p = await sessions.openProfile(
        r,
        c.copyWith(backend: again, keys: ring, loginKeys: null),
        isDefault: true,
      );
      await p.flush();
      return p;
    }

    test('own rotation: stored only once decided; a restart opens '
        'without the password', () async {
      final (r, c) = await start();
      final p = await sessions.openProfile(r, c, isDefault: true);
      await p.flush();
      channel.injectFailure(
        const NetworkError('down'),
        op: 'sendText',
        times: 1000,
      );
      final res = await p.rotate(
        pw('a brand new password'),
        keysService: fastKeys(),
      );
      res.recoveryKey?.dispose();
      expect(res.pending, isTrue);
      await settle();
      var saved = (await keys.loadMasters(r.id))!;
      expect(saved.currentVersion, 1, reason: 'undecided: the old key works');
      expect(saved.hasVersion(2), isFalse);
      saved.dispose();
      // Decided at the next opening (the network is back): stored then,
      // while the profile was being opened.
      final p2 = await restart(r, c);
      await settle();
      expect(p2.rotationPending, isFalse);
      expect(p2.engine.keyVersion, 2);
      saved = (await keys.loadMasters(r.id))!;
      expect(saved.currentVersion, 2);
      expect(saved.hasVersion(1), isTrue, reason: 'old objects still read');
      saved.dispose();
      final p3 = await restart(r, c);
      expect(p3.needsPassword, isFalse);
      expect(p3.keysHeld, isFalse);
      expect(p3.engine.keyVersion, 2);
    });

    test('V11: a rotation decided by the last pass while the profile closes '
        'is stored all the same', () async {
      final (r, c) = await start();
      // Heard before the sessions hear it: the profile is closed right as
      // the change is announced (a switch, the app lock of a strict
      // profile, quitting), while the pass that decided it still runs.
      Future<void>? closing;
      var armed = false;
      final sub = host.events.listen((e) {
        if (armed && e is KeysChanged) {
          armed = false;
          closing = sessions.closeProfile(r.id);
        }
      });
      addTearDown(sub.cancel);
      final p = await sessions.openProfile(r, c, isDefault: true);
      await p.flush();
      channel.injectFailure(
        const NetworkError('down'),
        op: 'sendText',
        times: 1000,
      );
      final res = await p.rotate(
        pw('a brand new password'),
        keysService: fastKeys(),
      );
      res.recoveryKey?.dispose();
      expect(res.pending, isTrue);
      await settle();
      channel.clearFailures();
      armed = true;
      await p.flush().catchError((_) {});
      expect(closing, isNotNull, reason: 'the rotation was decided');
      await closing;
      await settle();
      expect(p.rotationPending, isFalse, reason: 'forgotten in the database');
      final saved = (await keys.loadMasters(r.id))!;
      expect(saved.currentVersion, 2, reason: 'the decided key is kept');
      saved.dispose();
    });

    test('another device won the rotation: stored after its password; a '
        'restart opens without it', () async {
      final (r, c) = await start();
      var p = await sessions.openProfile(r, c, isDefault: true);
      await p.flush();
      // Device B of the same storage, outside the app's sessions.
      final opened = await openStorage(
        crypto: crypto,
        channel: channel,
        password: pw('correct horse battery staple'),
        keysService: fastKeys(),
      );
      final dbB = sqlite3.openInMemory();
      dbs.add(dbB);
      final b = await host.openProfile(
        ProfileConfig(
          id: 'B',
          db: dbB,
          sqlite: sqlite3,
          backend: channel,
          keys: opened.keys,
          storageId: c.storageId,
          deviceId: crypto.randomBytes(16),
          deviceName: 'B',
          sources: (_) => null,
          sinks: (k, {required resumeAt}) async => MemorySink(),
          batchDelay: Duration.zero,
          loginKeys: AcceptedKeys(
            hash: opened.keysHash,
            keyVersion: opened.keys.currentVersion,
          ),
        ),
      );
      await b.flush();
      final res = await b.rotate(
        pw('the password of device B'),
        keysService: fastKeys(),
      );
      res.recoveryKey?.dispose();
      expect(res.won, isTrue);
      await p.flush();
      await settle();
      expect(p.needsPassword, isTrue);
      // B4: the app is told, so the banner asks for the password.
      expect(keysNotices.last, (r.id, KeysNotice.passwordNeeded));
      var saved = (await keys.loadMasters(r.id))!;
      expect(saved.hasVersion(2), isFalse, reason: 'not before the password');
      saved.dispose();
      // Review of PR 68, 3b: the core says it once per run; a profile that
      // opens already waiting is reported again, straight after the open.
      await sessions.closeProfile(r.id);
      keysNotices.clear();
      final again = channel.reopen();
      p = await sessions.openProfile(
        r,
        c.copyWith(
          backend: again,
          keys: (await keys.loadMasters(r.id))!,
          loginKeys: null,
        ),
        isDefault: true,
      );
      expect(p.needsPassword, isTrue);
      expect(keysNotices, [(r.id, KeysNotice.passwordNeeded)]);
      // Through the screen's own path (ProfileKeysUnlock → Profile.unlock).
      await expectLater(
        ProfileKeysUnlock(p, crypto).withPassword(pw('the old password')),
        throwsA(isA<WrongPasswordException>()),
      );
      // Review of PR 68, 5: the password accepted, the sync after it fails
      // (the network gone): a success all the same, not «no network».
      final offline = host.events.listen((e) {
        if (e is KeysChanged) again.online = false;
      });
      await ProfileKeysUnlock(
        p,
        crypto,
      ).withPassword(pw('the password of device B'));
      await offline.cancel();
      again.online = true;
      await settle();
      // Second review, А: once it waits for nothing, the same failure is
      // an error again (no success, no PIN tries reset).
      expect(p.needsPassword || p.keysHeld, isFalse);
      final offlineAgain = host.events.listen((e) {
        if (e is KeysChanged) again.online = false;
      });
      await expectLater(
        ProfileKeysUnlock(
          p,
          crypto,
        ).withPassword(pw('the password of device B')),
        throwsA(isA<ChannelException>()),
      );
      await offlineAgain.cancel();
      again.online = true;
      await settle();
      expect(keysNotices.last, (r.id, null), reason: 'the banner goes');
      expect(p.needsPassword, isFalse);
      saved = (await keys.loadMasters(r.id))!;
      expect(saved.currentVersion, 2);
      saved.dispose();
      await host.closeProfile('B');
      final p2 = await restart(r, c);
      expect(p2.needsPassword, isFalse);
      expect(p2.engine.keyVersion, 2);
    });

    test('CRYPTO-4.3-f, B4 (review of PR 68, 3a): a login with an old copy '
        'put back is held; the app is told keysNotAccepted, and the current '
        'password through the screen path clears it', () async {
      final (r, c) = await start();
      var p = await sessions.openProfile(r, c, isDefault: true);
      await p.flush();
      final oldMsg = channel.messages.lastWhere(
        (m) => m.fileName == keysFileName,
      );
      final oldBytes = await channel.downloadDocument(oldMsg.id);
      expect(
        await p.changePassword(
          pw('the current password'),
          keysService: fastKeys(),
        ),
        KeysUpdateResult.done,
      );
      await p.flush();
      await sessions.closeProfile(r.id);
      final ch = channel.reopen();
      // The attacker puts the old file back (pinned: tried first).
      final back = ch.post(null, fileName: keysFileName, bytes: oldBytes);
      await ch.setPinned(back, pinned: true);
      // This device's data is gone: a new login with the old password.
      final login = await openStorage(
        crypto: crypto,
        channel: ch,
        password: pw('correct horse battery staple'),
        keysService: fastKeys(),
      );
      final db = sqlite3.openInMemory();
      dbs.add(db);
      keysNotices.clear();
      p = await sessions.openProfile(
        r,
        ProfileConfig(
          id: r.id,
          db: db,
          sqlite: sqlite3,
          backend: ch,
          keys: login.keys,
          storageId: c.storageId,
          deviceId: crypto.randomBytes(16),
          deviceName: 'test',
          sources: (_) => null,
          sinks: (k, {required resumeAt}) async => MemorySink(),
          batchDelay: Duration.zero,
          loginKeys: AcceptedKeys(
            hash: login.keysHash,
            keyVersion: login.keys.currentVersion,
          ),
        ),
        isDefault: true,
      );
      await p.flush();
      await settle();
      expect(p.keysHeld, isTrue);
      expect(keysNotices.last, (r.id, KeysNotice.keysNotAccepted));
      await expectLater(
        ProfileKeysUnlock(
          p,
          crypto,
        ).withPassword(pw('correct horse battery staple')),
        throwsA(isA<WrongPasswordException>()),
      );
      await ProfileKeysUnlock(
        p,
        crypto,
      ).withPassword(pw('the current password'));
      await settle();
      expect(p.keysHeld, isFalse);
      expect(keysNotices.last, (r.id, null), reason: 'the banner goes');
    });

    test('turned strict while written: the key goes again; a profile '
        'gone from the list stores nothing', () async {
      final (r, c) = await start();
      final p = await sessions.openProfile(r, c, isDefault: true);
      await p.flush();
      await keys.deleteMasters(r.id);
      final flipping = _FlipToStrict(file.list);
      await storeChangedKeys(keys, flipping, sessions[r.id]!);
      expect(await keys.loadMasters(r.id), isNull);
      final gone = MemoryProfilesFile();
      await storeChangedKeys(keys, gone, sessions[r.id]!);
      expect(await keys.loadMasters(r.id), isNull);
    });

    test('never for a strict profile', () async {
      final (r, c) = await start(strict: true);
      final p = await sessions.openProfile(r, c, isDefault: true);
      await p.flush();
      final res = await p.rotate(
        pw('a brand new password'),
        keysService: fastKeys(),
      );
      res.recoveryKey?.dispose();
      expect(res.won, isTrue);
      await settle();
      expect(await keys.loadMasters(r.id), isNull);
    });
  });
}

/// The list, turned strict after its first read (strict mode switched on
/// while the keys were being stored).
final class _FlipToStrict implements ProfilesFile {
  _FlipToStrict(this.list);
  ProfileList list;
  var _reads = 0;

  @override
  Future<ProfileList> read() async {
    final now = list;
    if (_reads++ == 0) {
      list = ProfileList([
        for (final p in list.profiles) p.copyWith(strict: true),
      ], defaultId: list.defaultId);
    }
    return now;
  }

  @override
  Future<void> write(ProfileList l) async => list = l;
}
