// SYNC-13-f, INVARIANTS.md #31 (review А of PR 116, 6): an opening nobody
// asked for reads the profile's stored FLOOD_WAIT pause before it makes a
// TDLib client. On the real opener, with a TDLib stand-in that counts.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profile_opener.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/first_run/telegram_session.dart' show TelegramBuild;
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:sqlite3/sqlite3.dart';

final class _ClientAsked implements Exception {}

/// Counts what the opener asks of TDLib and gives it no client.
final class _Td implements TdJsonApi, TdEventSource {
  int receivers = 0;
  int clients = 0;
  final _events = StreamController<Map<String, dynamic>>();

  @override
  int createClientId() {
    clients++;
    throw _ClientAsked();
  }

  @override
  void send(int clientId, String request) => throw UnimplementedError();
  @override
  String? receive(double timeout) => throw UnimplementedError();
  @override
  String? execute(String request) => jsonEncode({'@type': 'ok'});
  @override
  Stream<Map<String, dynamic>> get events => _events.stream;
  @override
  Future<void> stop() => _events.close();
}

void main() {
  late CryptoPrimitives crypto;
  late Directory support;
  late ProfileKeyStore keys;
  late _Td fake;
  late TdlibProfileOpener opener;
  late File dbFile;
  var nowMs = 1800000000000;

  final sep = Platform.pathSeparator;
  final record = ProfileRecord(
    id: 'p1',
    name: 'One',
    chatId: -1001,
    storageId: Uint8List(16),
    deviceId: Uint8List(16),
    userId: 7,
  );

  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  /// The profile's database as the opener opens it, for [f].
  Future<void> withDb(void Function(Database db) f) async {
    final key = await keys.databaseKey(record.id, create: true);
    final hex = key.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    final db = sqlite3.open(dbFile.path);
    try {
      db.execute('PRAGMA key = "x\'$hex\'"');
      f(db);
    } finally {
      db.close();
    }
  }

  Future<void> storePause(Object? value) => withDb(
    (db) => db.execute(
      "INSERT OR REPLACE INTO sync_state(key, value) VALUES ('flood_wait', ?)",
      [cborEncode(value)],
    ),
  );

  setUp(() async {
    support = await Directory.systemTemp.createTemp('mnemos_opener_flood');
    keys = ProfileKeyStore(MemoryKeyVault(), crypto);
    final ring = KeyRing(crypto, currentVersion: 1)
      ..addMaster(1, crypto.randomKey());
    await keys.saveMasters(record.id, ring, strict: false);
    ring.dispose();
    (await keys.tdlibKey(record.id, create: true)).fillRange(0, 32, 0);
    fake = _Td();
    opener = TdlibProfileOpener(
      td: TdJson.custom(fake, () async {
        fake.receivers++;
        return fake;
      }),
      build: const TelegramBuild(apiId: 1, apiHash: 'x', testDc: true),
      keys: keys,
      supportDir: support.path,
      nowMs: () => nowMs,
    );
    final dir = Directory('${support.path}${sep}profiles$sep${record.id}')
      ..createSync(recursive: true);
    dbFile = File('${dir.path}${sep}profile.db');
    await withDb(
      (db) => db.execute(
        'CREATE TABLE sync_state(key TEXT PRIMARY KEY, value BLOB NOT NULL)',
      ),
    );
  });
  tearDown(() => support.delete(recursive: true));

  test('SYNC-13-f (review А #116, 6): an unattended opening inside the '
      'stored pause makes no TDLib client and leaves the database closed; '
      'after the pause it opens', () async {
    await storePause({'u': nowMs + 3600 * 1000, 'n': 3600});

    await expectLater(
      opener.config(record, unattended: true),
      throwsA(
        isA<FloodPaused>().having((e) => e.leftMs, 'leftMs', 3600 * 1000),
      ),
    );
    nowMs += 3599 * 1000;
    await expectLater(
      opener.config(record, unattended: true),
      throwsA(isA<FloodPaused>().having((e) => e.leftMs, 'leftMs', 1000)),
    );
    expect(fake.clients, 0, reason: 'rule 31: no Telegram client in a pause');
    expect(fake.receivers, 0);
    // Nothing holds the database: the file can be renamed (Windows).
    final moved = dbFile.renameSync('${dbFile.path}.moved');
    moved.renameSync(dbFile.path);
    // The pause is as it was stored: asking does not spend or stretch it.
    await withDb((db) => expect(floodPauseLeftMs(db, nowMs: nowMs), 1000));

    nowMs += 1000;
    await expectLater(
      opener.config(record, unattended: true),
      throwsA(isA<_ClientAsked>()),
    );
    expect(fake.clients, 1);
  });

  test('SYNC-13-f (review А #116, note A): a clock set back does not keep '
      'unattended openings out for longer than the wait', () async {
    // Stored while the clock was a month ahead.
    await storePause({'u': nowMs + 30 * 86400 * 1000, 'n': 3600});
    await expectLater(
      opener.config(record, unattended: true),
      throwsA(
        isA<FloodPaused>().having((e) => e.leftMs, 'leftMs', 3600 * 1000),
      ),
    );
    nowMs += 3000 * 1000;
    await expectLater(
      opener.config(record, unattended: true),
      throwsA(isA<FloodPaused>().having((e) => e.leftMs, 'leftMs', 600 * 1000)),
    );
    nowMs += 600 * 1000;
    await expectLater(
      opener.config(record, unattended: true),
      throwsA(isA<_ClientAsked>()),
    );
    expect(fake.clients, 1);
  });

  test('SYNC-13-f: the user opens the profile inside the pause as before; '
      'without a pause, or with a damaged one, an unattended opening goes '
      'on', () async {
    await expectLater(
      opener.config(record, unattended: true),
      throwsA(isA<_ClientAsked>()),
    );
    expect(fake.clients, 1);

    await storePause({'u': nowMs + 3600 * 1000, 'n': 3600});
    await expectLater(
      opener.config(record, unattended: false),
      throwsA(isA<_ClientAsked>()),
    );
    expect(fake.clients, 2);

    await storePause('not a pause');
    await expectLater(
      opener.config(record, unattended: true),
      throwsA(isA<_ClientAsked>()),
    );
    expect(fake.clients, 3);
  });
}
