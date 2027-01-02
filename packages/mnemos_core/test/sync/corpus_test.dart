// Compatibility corpus (INDEX_SYNC_SPEC.md 5.8, SYNC-5.8-c): recorded
// journals with the expected state_hash after every journal message. The
// current code must reproduce them exactly; a difference is either a bug or
// a reason for a new rules version (INVARIANTS.md rules 9 and 19).
//
// The files in test-corpus/ are written once per format/rules version by
// `bash tools/gen_corpus.sh` (MNEMOS_WRITE_CORPUS=1) and never rewritten
// after the format freeze.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

const corpusDir = '../../test-corpus';

void main() {
  setUpAll(initCrypto);

  final write = Platform.environment['MNEMOS_WRITE_CORPUS'] == '1';

  for (final (name, scenario) in <(String, Future<SimNet> Function())>[
    ('journal-v1-rules1-all-ops', _allOpsScenario),
    ('journal-v1-rules1-unknown-op', _unknownOpScenario),
    ('journal-v1-rules1-channel-switch', _channelSwitchScenario),
    ('journal-v1-rules1-containers', _containersScenario),
    ('journal-v1-rules1-containers-moved', _containersMovedScenario),
    ('journal-v1-rules1-hidden', _hiddenScenario),
    ('journal-v1-rules1-purged-place', _purgedPlaceScenario),
    ('journal-v1-rules1-hidden-purged', _hiddenPurgedScenario),
  ]) {
    final file = File('$corpusDir/$name.json');
    test('corpus $name (SYNC-5.8-c)', () async {
      if (write) {
        final net = await scenario();
        file.writeAsStringSync(await _record(net, name));
        return;
      }
      expect(
        file.existsSync(),
        isTrue,
        reason: 'missing corpus file: run bash tools/gen_corpus.sh',
      );
      await _replay(
        (jsonDecode(file.readAsStringSync()) as Map).cast<String, Object?>(),
      );
    });
  }

  // A frozen v1 snapshot file (SYNC-6.1-a, SYNC-9-a): built once from the
  // all-ops journal; every later version must open it (migrating the
  // schema if needed) and get the recorded state_hash.
  final snapFile = File('$corpusDir/snapshot-v1-schema1.json');
  test('corpus snapshot-v1-schema1 opens with its state_hash (SYNC-6.1-b)', () async {
    final journal = (jsonDecode(
      File('$corpusDir/journal-v1-rules1-all-ops.json').readAsStringSync(),
    ) as Map).cast<String, Object?>();
    if (write) {
      late Uint8List gz;
      await _replay(
        journal,
        atEnd: (e) => gz = e.buildSnapshot(sqlite3, appVersion: 'corpus'),
      );
      final info = openSnapshotFile(sqlite: sqlite3, crypto: crypto, gz: gz);
      try {
        snapFile.writeAsStringSync(
          '${const JsonEncoder.withIndent(' ').convert({'format': 'mnemos-snapshot-corpus', 'corpus_version': 1, 'from': 'journal-v1-rules1-all-ops', 'schema_version': info.info.schemaVersion, 'rules_version': info.info.rulesVersion, 'applied_upto_msg': info.info.appliedUpto, 'state_hash': hexOf(info.info.stateHash), 'snapshot_gz': base64.encode(gz)})}\n',
        );
      } finally {
        info.close();
      }
      return;
    }
    expect(snapFile.existsSync(), isTrue, reason: 'run tools/gen_corpus.sh');
    final c = (jsonDecode(snapFile.readAsStringSync()) as Map)
        .cast<String, Object?>();
    final opened = openSnapshotFile(
      sqlite: sqlite3,
      crypto: crypto,
      gz: base64.decode(c['snapshot_gz']! as String),
    );
    try {
      expect(hexOf(opened.info.stateHash), c['state_hash']);
      expect(opened.info.appliedUpto, c['applied_upto_msg']);
      expect(opened.info.schemaVersion, c['schema_version']);
      // The same state the journal corpus records after that message.
      final hashes = ((journal['expect']! as Map)['hashes']! as Map)
          .cast<String, Object?>();
      final at =
          hashes['${c['applied_upto_msg']}'] ??
          (journal['expect']! as Map)['final_state_hash'];
      expect(c['state_hash'], at);
    } finally {
      opened.close();
    }
  });

  // Snapshot files a reader refuses (SYNC-6.1-c, SYNC-6.1-d): the frozen
  // snapshot above, changed with SQLite. The bytes depend on the SQLite
  // version, so they are written once into the corpus, not regenerated.
  final negFile = File('$corpusDir/snapshot-v1-schema1-negative.json');
  test('corpus snapshot-v1-schema1-negative is refused (SYNC-6.1-c, 6.1-d)', () async {
    if (write) {
      final c = (jsonDecode(snapFile.readAsStringSync()) as Map)
          .cast<String, Object?>();
      final db = gunzipBounded(
        base64.decode(c['snapshot_gz']! as String),
        1 << 30,
      );
      final cases = <Map<String, Object?>>[];
      for (final (id, rule, sql, _) in _snapshotMutations) {
        cases.add({
          'id': id,
          'rule': rule,
          'sql': sql,
          'expect': 'reject',
          'snapshot_gz': base64.encode(gzipBytes(_mutateDb(db, sql))),
        });
      }
      negFile.writeAsStringSync(
        '${const JsonEncoder.withIndent(' ').convert({'format': 'mnemos-snapshot-negative-corpus', 'corpus_version': 1, 'from': 'snapshot-v1-schema1', 'description': 'Snapshot files a reader refuses (INDEX_SYNC_SPEC.md SYNC-6.1-c, SYNC-6.1-d): the frozen snapshot changed by the given SQL', 'cases': cases})}\n',
      );
      return;
    }
    expect(negFile.existsSync(), isTrue, reason: 'run tools/gen_corpus.sh');
    final c = (jsonDecode(negFile.readAsStringSync()) as Map)
        .cast<String, Object?>();
    final cases = (c['cases']! as List).cast<Map<String, Object?>>();
    expect(cases.length, _snapshotMutations.length);
    for (final k in cases) {
      // The reason each case must be refused for, not just any refusal.
      final why = _snapshotMutations.firstWhere((m) => m.$1 == k['id']).$4;
      expect(
        () => openSnapshotFile(
          sqlite: sqlite3,
          crypto: crypto,
          gz: base64.decode(k['snapshot_gz']! as String),
        ).close(),
        throwsA(
          isA<SnapshotRejected>().having(
            (e) => e.reason,
            'reason',
            contains(why),
          ),
        ),
        reason: '${k['rule']} ${k['id']}',
      );
    }
  });
}

/// Changes of the frozen snapshot that a reader refuses, with the reason the
/// core gives. After the change `state_hash` is recomputed where the tables
/// still allow it, so that each case is refused by its own rule and not by
/// a stale hash.
const _snapshotMutations = <(String, String, String, String)>[
  (
    'no-rules-version',
    'SYNC-6.1-c',
    "DELETE FROM meta WHERE key = 'rules_version'",
    'no rules_version',
  ),
  (
    'extra-table',
    'SYNC-6.1-d',
    'CREATE TABLE extra(a INTEGER)',
    'unexpected table',
  ),
  (
    'view',
    'SYNC-6.1-d',
    'CREATE VIEW v AS SELECT 1',
    'unexpected schema object',
  ),
  (
    'trigger',
    'SYNC-6.1-d',
    'CREATE TRIGGER t AFTER INSERT ON meta BEGIN SELECT 1; END',
    'unexpected schema object',
  ),
  (
    'extra-column',
    'SYNC-6.1-d',
    'ALTER TABLE nodes ADD COLUMN extra TEXT',
    'columns differ',
  ),
  (
    'missing-column',
    'SYNC-6.1-d',
    'ALTER TABLE nodes DROP COLUMN conflict_of',
    'columns differ',
  ),
  (
    'generated-column',
    'SYNC-6.1-d',
    'ALTER TABLE texts ADD COLUMN g INTEGER GENERATED ALWAYS AS (idx + 1) VIRTUAL',
    'columns differ',
  ),
  (
    'reordered-columns',
    'SYNC-6.1-d',
    'ALTER TABLE texts RENAME TO texts_old; '
        'CREATE TABLE texts(pack_id BLOB, object_id BLOB PRIMARY KEY, idx INTEGER); '
        'INSERT INTO texts(object_id, pack_id, idx) '
        'SELECT object_id, pack_id, idx FROM texts_old; '
        'DROP TABLE texts_old',
    'columns differ',
  ),
  (
    'without-rowid',
    'SYNC-6.1-d',
    'ALTER TABLE synced_settings RENAME TO ss_old; '
        'CREATE TABLE synced_settings(scope TEXT NOT NULL, key TEXT NOT NULL, '
        'value BLOB, PRIMARY KEY (scope, key)) WITHOUT ROWID; '
        'INSERT INTO synced_settings SELECT scope, key, value FROM ss_old; '
        'DROP TABLE ss_old',
    'not an ordinary rowid table',
  ),
  (
    'virtual-table',
    'SYNC-6.1-d',
    'DROP TABLE texts; CREATE VIRTUAL TABLE texts USING fts5(object_id, pack_id, idx)',
    'virtual table',
  ),
  ('missing-table', 'SYNC-6.1-d', 'DROP TABLE nodes', 'missing table'),
  (
    'real-value',
    'SYNC-6.1-d',
    'UPDATE nodes SET modified_at = 1.5 WHERE rowid = (SELECT min(rowid) FROM nodes)',
    'REAL',
  ),
];

/// Applies [sql] to a copy of the SQLite file [db] and returns the bytes.
Uint8List _mutateDb(Uint8List db, String sql) {
  final dir = Directory.systemTemp.createTempSync('mnemos-snap-');
  try {
    final f = File('${dir.path}/s.db')..writeAsBytesSync(db);
    final d = sqlite3.open(f.path);
    try {
      d.execute(sql);
    } on Object catch (e) {
      d.close();
      throw StateError('mutation failed: $sql: $e');
    }
    try {
      final q = Sql(d);
      final Uint8List h;
      try {
        h = stateHash(q, crypto);
      } finally {
        q.dispose();
      }
      d.execute("UPDATE meta SET value = ? WHERE key = 'state_hash'", [
        cborEncode(h),
      ]);
    } on Object {
      // The tables no longer allow a hash: the case is refused before it.
    }
    d.close();
    return f.readAsBytesSync();
  } finally {
    dir.deleteSync(recursive: true);
  }
}

/// Replays a corpus file on a fresh device and compares every hash.
Future<Map<String, Object?>> _replay(
  Map<String, Object?> c, {
  void Function(SyncEngine)? atEnd,
}) async {
  final net = SimNet();
  final masters = (c['masters']! as Map).cast<String, Object?>();
  final ring = KeyRing(crypto, currentVersion: 1);
  for (final MapEntry(:key, :value) in masters.entries) {
    ring.addMaster(
      int.parse(key),
      crypto.secureCopy(hexDecode(value! as String)),
    );
  }
  ring.switchCurrent(masters.keys.map(int.parse).reduce(max));
  final blocks = {
    for (final MapEntry(:key, :value)
        in (c['blocks']! as Map).cast<String, Object?>().entries)
      key: base64.decode(value! as String),
  };
  final db = sqlite3.openInMemory();
  final engine = SyncEngine(
    db: db,
    crypto: crypto,
    keys: ring,
    storageId: hexDecode(c['storage_id']! as String),
    deviceId: net.id(), // a device that never wrote to this channel
    blockLoader: (ref) async => blocks[hexOf(ref.objectId)]!,
  );
  final hashes = <String, Object?>{};
  String? stoppedAt;
  try {
    // A journal of a new channel (12.6) starts from its snapshot S'.
    if (c['snapshot_gz'] case final String gz) {
      final snap = openSnapshotFile(
        sqlite: sqlite3,
        crypto: crypto,
        gz: base64.decode(gz),
      );
      try {
        engine.loadSnapshot(snap);
      } finally {
        snap.close();
      }
    }
    final start = engine.appliedUpto;
    for (final m in (c['messages']! as List).cast<Map<String, Object?>>()) {
      if (m['id']! as int <= start) continue;
      final msg = ChannelMessage(
        id: m['id']! as int,
        date: m['date']! as int,
        text: m['text'] as String?,
      );
      final r = await engine.ingest(msg);
      if (r is Stopped) {
        stoppedAt = '${msg.id}:${r.reason.name}';
        break;
      }
      if (msg.text != null) hashes['${msg.id}'] = hexOf(engine.stateHash());
    }
    final result = <String, Object?>{
      'hashes': hashes,
      'final_state_hash': hexOf(engine.stateHash()),
      'stopped_at': stoppedAt,
      'key_version': engine.keyVersion,
      'rules_version': engine.rulesVersion,
    };
    atEnd?.call(engine);
    final expected = c['expect'] as Map<String, Object?>?;
    if (expected != null) {
      final want = (expected['hashes']! as Map).cast<String, Object?>();
      for (final MapEntry(:key, :value) in want.entries) {
        expect(hashes[key], value, reason: 'state_hash after message $key');
      }
      expect(hashes.length, want.length);
      for (final k in [
        'final_state_hash',
        'stopped_at',
        'key_version',
        'rules_version',
      ]) {
        expect(result[k], expected[k], reason: k);
      }
    }
    return result;
  } finally {
    engine.dispose();
    db.close();
    ring.dispose();
  }
}

Future<String> _record(SimNet net, String name) async {
  final c = <String, Object?>{
    'format': 'mnemos-journal-corpus',
    'corpus_version': 1,
    'name': name,
    'journal_record_version': journalRecordVersion,
    'rules_version': maxRulesVersion,
    'unicode': unicodeTablesVersionForCorpus,
    'storage_id': hexOf(net.storageId),
    'masters': {
      for (final MapEntry(:key, :value) in net.masters.entries)
        '$key': hexOf(value),
    },
    'messages': [
      for (final m in net.messages)
        {'id': m.id, 'date': m.date, 'text': m.text},
    ],
    'blocks': {
      for (final MapEntry(:key, :value) in net.blocks.entries)
        key: base64.encode(value),
    },
    if (net is _MovedNet) 'snapshot_gz': base64.encode(net.sPrime),
  };
  c['expect'] = await _replay(c);
  return '${const JsonEncoder.withIndent(' ').convert(c)}\n';
}

const unicodeTablesVersionForCorpus = '15.1.0';

/// Every v1 operation type, all conflict modes, «Потерянные», a journal
/// block, a duplicate, a final send failure, a retired device and a key
/// rotation with a record re-sealed after it (SYNC-4.1-e).
Future<SimNet> _allOpsScenario() async {
  final net = SimNet(seed: 2026);
  final a = SimDevice(net, 'ПК');
  final b = SimDevice(net, 'Телефон');
  final c = SimDevice(net, 'Планшет');
  try {
    for (final d in [a, b, c]) {
      await d.run([register(d)]);
    }
    await a.pull();
    await b.pull();
    final root = net.id(), docs = net.id(), photos = net.id();
    final o1 = net.id(), o2 = net.id(), o3 = net.id(), o4 = net.id();
    final f1 = net.id(), f2 = net.id(), sc = net.id();
    final pack = net.id(), tpack = net.id(), pack2 = net.id();
    await a.run([
      folder(root, null, 'Мои файлы'),
      folder(docs, root, 'Документы'),
      folder(photos, root, 'Фото'),
      KnownOp('object.add', {
        ...objectAdd(net, o1, cid: net.bytes(32)).fields,
        'media': {
          'taken_at': 1700000000,
          'width': 4000,
          'height': 3000,
          'lat_e7': 557558000,
          'lon_e7': 376173000,
          'camera': 'Pixel',
        },
      }),
      fileNode(f1, photos, 'IMG_0001.JPG', o1),
      objectAdd(net, o2),
      fileNode(f2, docs, 'Отчёт.pdf', o2),
      KnownOp('node.create', {
        'node_id': sc,
        'parent_id': root,
        'kind': 3,
        'name': 'ярлык',
        'target_id': f2,
        'modified_at': 1,
      }),
      objectAdd(net, pack, type: 3),
      op('thumbs.add', {
        'pack_id': pack,
        'entries': [
          {'object_id': o1, 'size_class': 1, 'idx': 0},
          {'object_id': o1, 'size_class': 2, 'idx': 0},
        ],
      }),
      objectAdd(net, tpack, type: 6),
      op('texts.add', {
        'pack_id': tpack,
        'entries': [
          {'object_id': o2, 'idx': 0},
        ],
      }),
      op('object.set_cid', {'object_id': o2, 'cid': net.bytes(32)}),
      op('media.edit', {'object_id': o1, 'taken_at': 1700000500}),
      op('node.set', {
        'node_id': photos,
        'starred': true,
        'color': 3,
        'description': 'отпуск',
        'hidden': false,
        'archived': false,
      }),
    ]);
    await b.pull();
    await c.pull();
    // Name collisions, rename, move, trash and untrash.
    a.enqueue([folder(net.id(), root, 'фото')]);
    b.enqueue([
      op('node.rename', {'node_id': f2, 'name': 'ОТЧЁТ.pdf'}),
    ]);
    a.push();
    b.push();
    await a.settle();
    await b.settle();
    await c.settle();
    await c.run([
      op('node.move', {'node_id': f2, 'parent_id': photos}),
      op('node.trash', {'node_id': docs}),
      op('node.untrash', {'node_id': docs}),
    ]);
    await a.pull();
    await b.pull();
    // Edit conflicts in all three modes.
    Future<void> race(Uint8List base, Uint8List x, Uint8List y) async {
      a.enqueue([
        objectAdd(net, x),
        op('node.version', {
          'node_id': f2,
          'object_id': x,
          'base_object_id': base,
          'modified_at': 10,
        }),
      ]);
      b.enqueue([
        objectAdd(net, y),
        op('node.version', {
          'node_id': f2,
          'object_id': y,
          'base_object_id': base,
          'modified_at': 11,
        }),
      ]);
      a.push();
      b.push();
      for (final d in [a, b, c]) {
        await d.settle();
      }
    }

    await race(o2, o3, o4);
    final split = net.id();
    await c.run([
      op('conflict.resolve', {
        'node_id': f2,
        'split': [
          {'object_id': o4, 'new_node_id': split},
        ],
      }),
    ]);
    await a.run([
      op('setting.set', {
        'scope': 'profile',
        'key': 'conflicts',
        'value': 'copy',
      }),
    ]);
    await b.pull();
    await race(o3, net.id(), net.id());
    await a.run([
      op('setting.set', {
        'scope': 'profile',
        'key': 'conflicts',
        'value': 'last',
      }),
    ]);
    await b.pull();
    await race(net.id(), net.id(), net.id());
    await a.run([
      op('setting.set', {'scope': 'profile', 'key': 'conflicts'}),
      op('node.revert', {'node_id': f2, 'object_id': o2}),
    ]);
    // Albums.
    final alb = net.id();
    await b.run([
      op('album.create', {'album_id': alb, 'name': 'Лето', 'sort': 1}),
      op('album.add', {
        'album_id': alb,
        'node_ids': [f1, f2],
      }),
      op('album.update', {'album_id': alb, 'name': 'Лето 2026', 'cover': f1}),
      op('album.remove', {
        'album_id': alb,
        'node_ids': [f2],
      }),
    ]);
    final alb2 = net.id();
    await b.run([
      op('album.create', {'album_id': alb2, 'name': 'Удалить'}),
      op('album.delete', {'album_id': alb2}),
    ]);
    // Shares.
    final share = net.id();
    await a.run([
      op('share.create', {
        'share_id': share,
        'kind': 'album',
        'live': true,
        'mfk': net.bytes(32),
        'password': true,
        'link_key': 'p.abc',
        'manifest_object': net.id(),
        'manifest_msg_id': 77,
        'invite_hash': 'hash',
        'share_msg_ids': [70, 71],
        'node_ids': [f1],
        'expires_at': 1800000000,
        'title': 'Лето',
        'note': 'Для вас',
        'owner': 'Аня',
        'allow_save': true,
      }),
      op('share.update', {'share_id': share, 'revision': 1}),
      op('share.set', {
        'share_id': share,
        'revision': 1,
        'manifest_object': net.id(),
        'expires_at': null,
        'title': 'Лето 2026',
        'note': null,
        'allow_save': false,
      }),
      op('share.update', {'share_id': share, 'revision': 2}),
      op('share.publish', {
        'share_id': share,
        'revision': 2,
        'manifest_object': net.id(),
        'share_msg_ids': [70, 71, 72],
      }),
      op('share.update', {'share_id': share, 'revision': 3}),
      op('share.rekey', {
        'share_id': share,
        'revision': 3,
        'mfk': net.bytes(32),
        'password': false,
        'link_key': 'k.abc',
        'invite_hash': 'hash2',
        'manifest_object': net.id(),
        'manifest_msg_id': 78,
        'share_msg_ids': [70, 71, 72, 78],
      }),
      op('share.revoke', {'share_id': share}),
    ]);
    // Transfers and mirrors.
    final send = net.id(), send2 = net.id(), mirror = net.id();
    await a.run([
      op('device.send', {
        'send_id': send,
        'to_device': b.deviceId,
        'kind': 0,
        'object_id': o1,
        'name': 'IMG_0001.JPG',
      }),
      op('device.send', {
        'send_id': send2,
        'to_device': c.deviceId,
        'kind': 1,
        'text': 'https://example.org',
      }),
      op('mirror.set', {
        'mirror_id': mirror,
        'kind': 0,
        'enabled': true,
        'filter': cborEncode({'types': 'photos'}),
        'target': cborEncode('USB-DISK'),
      }),
    ]);
    await b.run([
      op('device.send_done', {'send_id': send}),
      op('mirror.take', {'mirror_id': mirror}),
      op('mirror.seen', {'mirror_id': mirror, 'upto_msg': net.top}),
      op('device.seen', {'upto_msg': net.top}),
    ]);
    // Tombstone edit → «Потерянные»; purge; GC; repack; reencrypt.
    await a.pull();
    await a.run([
      op('node.trash', {'node_id': photos}),
      op('node.purge', {'node_id': photos}),
    ]);
    final late = net.id();
    await c.run([
      objectAdd(net, late),
      op('node.version', {
        'node_id': f1,
        'object_id': late,
        'base_object_id': o1,
        'modified_at': 99,
      }),
    ]);
    await a.pull();
    await a.run([
      op('object.gc', {'object_id': o1}),
      op('packs.repack', {
        'old_pack_ids': [pack],
        'new_pack_id': pack2,
        'entries': [
          {'object_id': late, 'idx': 0, 'size_class': 1},
        ],
      }),
      op('object.reencrypt', {
        'old_object_id': late,
        'new_object_id': net.id(),
        'fk': net.bytes(32),
        'parts': [
          {'msg_id': 5, 'part_hash': net.bytes(32)},
        ],
      }),
      op('keys.update', {'key_version': 1, 'keys_hash': net.bytes(32)}),
      op('keys.reencrypt_progress', {'upto_object': net.id()}),
    ]);
    // A journal block, a duplicate and a final send failure.
    await b.pull();
    await b.run([
      for (var i = 0; i < 250; i++) folder(net.id(), docs, 'папка $i'),
    ]);
    c.enqueue([folder(net.id(), null, 'дубль')]);
    await c.pull();
    c.push(lostAfterPost: true);
    final again = c.engine.nextOutgoing(caughtUp: true, nowMs: 0)!;
    c.engine.onSendSucceeded(again.seq, net.post(again.text));
    await c.settle();
    c.enqueue([folder(net.id(), null, 'с повтором')]);
    c.push(lost: true);
    await c.settle();
    // Containers (INDEX_SYNC_SPEC.md 4.5): a container with two files, one
    // collected, then repacked; the full set is journal-v1-rules1-containers.
    final box = net.id(), box2 = net.id(), k1 = net.id(), k2 = net.id();
    final kn2 = net.id();
    await a.run([
      containerAdd(net, box, size: 504),
      fileIn(net, k1, box, off: 104),
      fileNode(net.id(), docs, 'заметка.txt', k1),
      fileIn(net, k2, box, off: 304),
      fileNode(kn2, docs, 'список.txt', k2),
    ]);
    await b.run([
      op('node.purge', {'node_id': kn2}),
    ]);
    await b.run([
      op('object.gc', {'object_id': k2}),
    ]);
    await a.run([
      containerAdd(net, box2, size: 304),
      containerRepack(box, box2, [(k1, 104, 200)]),
    ]);
    // Rotation with a record landing right after it.
    for (final d in [a, b, c]) {
      await d.pull();
    }
    c.enqueue([folder(net.id(), null, 'одновременно с ротацией')]);
    net.masters[2] = net.bytes(32);
    a.enqueue([
      op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
    ]);
    a.push();
    final raced = c.engine.nextOutgoing(caughtUp: true, nowMs: 0)!;
    c.engine.onSendSucceeded(raced.seq, net.post(raced.text));
    await a.pull();
    a.enterPassword();
    for (final d in [b, c]) {
      await d.pull();
      d.enterPassword();
    }
    await c.settle();
    await a.run([a.engine.makeCheckpoint()]);
    // Retire c; its later records are ignored.
    await b.run([
      op('device.retire', {'device_id': c.deviceId}),
    ]);
    await c.pull();
    final ignored = JournalRecord(
      dev: c.deviceId,
      seq: 99,
      at: 0,
      ops: [folder(net.id(), null, 'после retire')],
    );
    net.post(
      envelopeToText(
        EnvelopeFormat.journalPrefix,
        sealEnvelope(
          crypto: crypto,
          key: c.ring.journalKey(2),
          keyVersion: 2,
          plaintext: padJournalPayload(encodeRecordPayload(ignored)),
          ad: EnvelopeCodec.journalAd(2, net.storageId, 0),
        ),
      ),
    );
    await a.pull();
    await a.run([
      op('history.compact', {
        'snapshot_object': net.id(),
        'upto_msg': a.engine.appliedUpto,
        'state_hash': a.hash,
      }),
      op('channel.switch', {
        'epoch': 1,
        'storage_id': net.storageId,
        'from_upto_msg': a.engine.appliedUpto,
        'snapshot_object': net.id(),
        'state_hash': a.hash,
      }),
      op('checkpoint', {
        'upto_msg': a.engine.appliedUpto,
        'rules_version': 1,
        'state_hash': a.hash,
      }),
    ]);
    final allTypes = <String>{};
    for (final r in a.engine.sql.select(
      'SELECT DISTINCT type FROM action_log',
    )) {
      allTypes.add(r['type']! as String);
    }
    // rules.upgrade has no second version yet; covered by format tests.
    expect(opSchemas.keys.toSet().difference(allTypes), {
      'rules.upgrade',
    }, reason: 'the corpus must use every operation type');
    return net;
  } finally {
    for (final d in [a, b, c]) {
      d.dispose();
    }
  }
}

/// A newer device writes an unknown operation: apply stops there.
Future<SimNet> _unknownOpScenario() async {
  final net = SimNet(seed: 2027);
  final a = SimDevice(net, 'A');
  try {
    await a.run([register(a), folder(net.id(), null, 'до')]);
    final payload = gzipBytes(
      cborEncode({
        'v': 1,
        'dev': net.id(),
        'seq': 1,
        'at': 0,
        'ops': [
          folder(net.id(), null, 'в той же записи').toCbor(),
          {'t': 'album.share_with_friends', 'album_id': net.id()},
        ],
      }),
    );
    net.post(
      envelopeToText(
        EnvelopeFormat.journalPrefix,
        sealEnvelope(
          crypto: crypto,
          key: a.ring.journalKey(1),
          keyVersion: 1,
          plaintext: padJournalPayload(payload),
          ad: EnvelopeCodec.journalAd(1, net.storageId, 0),
        ),
      ),
    );
    await a.pull();
    final b = SimDevice(net, 'B');
    b.enqueue([folder(net.id(), null, 'не применится')]);
    // b never gets to send: posted by hand, it lies after the stop.
    final out = b.engine.nextOutgoing(caughtUp: true, nowMs: 0)!;
    net.post(out.text);
    b.dispose();
    return net;
  } finally {
    a.dispose();
  }
}

/// CRYPTO-6-d, SYNC-12.6-d (question Q19 of the independent reader): a
/// device in epoch 0 reads records sealed with epoch 1. One without
/// `channel.switch` is unauthentic (skipped); the channel switch record as
/// the restoring device writes it after S' (sealed with E + 1) opens, and
/// its `checkpoint` (state of S', epoch 1 in `state_hash`) stops apply with
/// a mismatch: the reader then rebuilds from S' (6.6).
Future<SimNet> _channelSwitchScenario() async {
  final net = SimNet(seed: 2028);
  final a = SimDevice(net, 'A');
  try {
    await a.run([register(a), folder(net.id(), null, 'эпоха 0')]);
    String sealE1(List<KnownOp> ops, int seq, Uint8List dev) => envelopeToText(
      EnvelopeFormat.journalPrefix,
      sealEnvelope(
        crypto: crypto,
        key: a.ring.journalKey(1),
        keyVersion: 1,
        plaintext: padJournalPayload(
          gzipBytes(
            cborEncode({
              'v': 1,
              'dev': dev,
              'seq': seq,
              'at': 0,
              'ops': [for (final o in ops) o.toCbor()],
            }),
          ),
        ),
        ad: EnvelopeCodec.journalAd(1, net.storageId, 1),
      ),
    );
    final restorer = net.id();
    // Epoch 1 without channel.switch: unauthentic for an epoch-0 reader.
    net.post(sealE1([folder(net.id(), null, 'без смены канала')], 1, restorer));
    final upto = net.messages.last.id;
    final snapshot = net.id();
    final hash = net.bytes(32);
    net.post(
      sealE1(
        [
          KnownOp('checkpoint', {
            'upto_msg': upto,
            'rules_version': 1,
            'state_hash': hash,
          }),
          KnownOp('channel.switch', {
            'epoch': 1,
            'storage_id': net.storageId,
            'from_upto_msg': upto,
            'snapshot_object': snapshot,
            'state_hash': hash,
          }),
          KnownOp('history.compact', {
            'snapshot_object': snapshot,
            'upto_msg': upto,
            'state_hash': hash,
          }),
        ],
        2,
        restorer,
      ),
    );
    return net;
  } finally {
    a.dispose();
  }
}

/// SYNC-10-f: files uploaded into a hidden folder, whose writer is gone: a
/// container and a stand-alone file, adopted after the folder was renamed,
/// and again after the folder chosen for them in «Восстановленные скрытые»
/// was purged before the sealing.
Future<SimNet> _hiddenScenario() async {
  final net = SimNet(seed: 2031);
  var clockMs = net.clock * 1000;
  final a = SimDevice(net, 'ПК', nowMs: () => clockMs);
  final b = SimDevice(net, 'Телефон', nowMs: () => clockMs);
  final files = <String, LocalSource>{};
  Future<void> send(List<String> names, Uint8List parent) async {
    final t = FileTransfers(
      engine: a.engine,
      backend: net,
      scheduler: TransferScheduler(
        policy: const TransferPolicy(backupWifiOnly: false),
        nowMs: () => clockMs,
        sleep: (d) async => clockMs += d.inMilliseconds,
      ),
      sources: (k) => files[k],
      sinks: (k, {required resumeAt}) async => MemorySink(),
      nowMs: () => clockMs,
    );
    final batch = t.newBatch();
    for (final n in names) {
      files[n] = MemorySource(patternBytes(300, n.codeUnits.last));
      t.enqueueUpload(assetKey: n, name: n, parentId: parent, batch: batch);
    }
    await t.runAll();
  }

  Future<void> decide() async {
    clockMs += 25 * 3600 * 1000;
    net.clock += 25 * 3600;
    await b.pull();
    await Recovery(
      engine: b.engine,
      channel: net,
    ).adoptOrphans(clockMs ~/ 1000);
  }

  try {
    await a.run([register(a)]);
    await b.run([register(b)]);
    final secret = net.id();
    await b.run([
      folder(secret, null, 'Личное'),
      op('node.set', {'node_id': secret, 'hidden': true}),
    ]);
    await a.pull();
    await send(['письмо 1', 'письмо 2'], secret);
    await send(['письмо 3'], secret);
    await b.run([
      op('node.rename', {'node_id': secret, 'name': 'Другое'}),
    ]);
    await decide();
    await b.settle();
    await send(['письмо 4', 'письмо 5'], secret);
    await decide();
    final root =
        b.engine.sql.select('SELECT node_id FROM nodes WHERE name = ?', [
              'Личное',
            ]).single['node_id']!
            as Uint8List;
    final c = SimDevice(net, 'Ноутбук', nowMs: () => clockMs);
    try {
      await c.run([
        register(c),
        op('node.purge', {'node_id': root}),
      ]);
    } finally {
      c.dispose();
    }
    await b.settle();
    await b.run([b.engine.makeCheckpoint()]);
    return net;
  } finally {
    a.dispose();
    b.dispose();
  }
}

/// What was hidden stays hidden (SYNC-5.2-h): an edit, a revert and a
/// conflict decision on a purged hidden file, a new file and a move into a
/// purged hidden folder, an edit and an untrash in a hidden folder of the
/// bin, operations on «Восстановленные скрытые» itself. A purge by the trash
/// term (SYNC-7.1-p): due, restored, in the bin again, too early, after the
/// term was changed, of a node in the bin only with its folder. The reserved
/// id of that folder before it exists; conflict copies of a hidden file
/// (SYNC-5.4-h); nodes put into a folder of the bin before and after its
/// purge (SYNC-5.3-b); restores and moves after a purge by the term
/// (SYNC-5.3-r);
/// a share revoked by its term (SYNC-5.3-e).
Future<SimNet> _hiddenPurgedScenario() async {
  const day = 24 * 3600;
  final net = SimNet(seed: 2034);
  final a = SimDevice(net, 'ПК');
  try {
    await a.run([register(a)]);
    final secret = net.id(), bin = net.id(), open = net.id();
    final o = [for (var i = 0; i < 8; i++) net.id()];
    final n = [for (var i = 0; i < 8; i++) net.id()];
    KnownOp purge(Uint8List id, {bool? expired}) =>
        op('node.purge', {'node_id': id, 'expired': ?expired});
    KnownOp trash(Uint8List id) => op('node.trash', {'node_id': id});
    KnownOp untrash(Uint8List id) => op('node.untrash', {'node_id': id});
    KnownOp edit(int i, Uint8List object) => op('node.version', {
      'node_id': n[i],
      'object_id': object,
      'base_object_id': o[i],
      'modified_at': 1,
    });
    await a.run([
      folder(secret, null, 'Личное'),
      folder(bin, null, 'Тоже личное'),
      folder(open, null, recoveredHiddenFolderName), // not that folder
      for (final f in [secret, bin])
        op('node.set', {'node_id': f, 'hidden': true}),
      for (var i = 0; i < 8; i++) ...[
        objectAdd(net, o[i]),
        fileNode(
          n[i],
          i < 3
              ? secret
              : i < 5
              ? bin
              : null,
          'Тайна $i.TXT',
          o[i],
        ),
      ],
    ]);
    // Conflict copies of a file hidden by its own flag, in both modes; the
    // reserved id is refused though the folder is not there yet.
    final own = net.id(), split = net.id();
    final v = [for (var i = 0; i < 5; i++) net.id()];
    KnownOp version(int i) => op('node.version', {
      'node_id': own,
      'object_id': v[i],
      'base_object_id': v[0],
      'modified_at': 1,
    });
    KnownOp conflicts(String mode) => op('setting.set', {
      'scope': 'profile',
      'key': 'conflicts',
      'value': mode,
    });
    await a.run([
      for (final x in v) objectAdd(net, x),
      fileNode(hiddenFolderId, null, 'Чужое.TXT', v[0]),
      fileNode(own, null, 'Своё.TXT', v[0]),
      op('node.set', {'node_id': own, 'hidden': true, 'starred': true}),
      version(1),
      version(2),
      version(3),
      op('conflict.resolve', {
        'node_id': own,
        'split': [
          {'object_id': v[2], 'new_node_id': hiddenFolderId},
          {'object_id': v[3], 'new_node_id': split},
        ],
      }),
      conflicts('copy'),
      version(4),
      conflicts('ask'),
    ]);
    expect(nodeRow(a.engine.sql, hiddenFolderId), isNull);
    expect(
      [
        for (final r in a.engine.sql.select(
          'SELECT hidden, starred FROM nodes WHERE conflict_of = ?',
          [own],
        ))
          (r['hidden'], r['starred']),
      ],
      [(1, 0), (1, 0)],
    );

    final late = [for (var i = 0; i < 3; i++) net.id()];
    await a.run([purge(secret), trash(bin)]);
    await a.run([
      for (final l in late) objectAdd(net, l),
      edit(0, late[0]),
      op('node.revert', {'node_id': n[1], 'object_id': o[1]}),
      op('conflict.resolve', {'node_id': n[2], 'keep': o[2]}),
      fileNode(net.id(), secret, 'Новое.TXT', late[1]),
      op('node.move', {'node_id': n[5], 'parent_id': secret}),
      edit(3, late[2]),
      untrash(n[4]),
    ]);
    await a.run([
      purge(hiddenFolderId),
      trash(hiddenFolderId),
      op('node.move', {'node_id': hiddenFolderId, 'parent_id': open}),
      op('node.set', {
        'node_id': hiddenFolderId,
        'hidden': false,
        'starred': true,
      }),
    ]);
    final home = nodeRow(a.engine.sql, hiddenFolderId)!;
    expect(home['hidden'], 1);
    expect(home['starred'], 1);
    expect(home['name'], '$recoveredHiddenFolderName (2)');
    expect(home['parent_id'], isNull);
    expect(home['trashed_at'], isNull);
    expect(
      a.engine.sql.select(
        'SELECT 1 FROM nodes WHERE parent_id = ? AND purged = 0',
        [hiddenFolderId],
      ),
      hasLength(7),
    );
    expect(nodeRow(a.engine.sql, lostFolderId), isNull);

    final t = [for (var i = 0; i < 6; i++) net.id()];
    final inner = net.id();
    await a.run([
      for (final (i, id) in t.indexed) folder(id, null, 'Папка $i'),
      folder(inner, t[4], 'Внутри'),
      for (final id in t) trash(id),
    ]);
    final purged = <int>[];
    Future<void> due(int i) async {
      await a.run([purge(t[i], expired: true)]);
      purged.add(nodeRow(a.engine.sql, t[i])!['purged']! as int);
    }

    await due(0); // too early
    net.clock += 31 * day;
    await due(0);
    await a.run([untrash(t[1])]);
    await due(1); // restored
    await a.run([untrash(t[2]), trash(t[2])]);
    await due(2); // in the bin again
    final settings = SyncedSettings(a.engine);
    await a.run([settings.trashDaysOp(60)]);
    await due(3);
    await a.run([settings.trashDaysOp(trashNeverPurge)]);
    await due(3);
    await a.run([settings.setOp('profile', 'trash_days', 45)]); // reads as 30
    await a.run([purge(inner, expired: true)]); // only its folder is in it
    expect(nodeRow(a.engine.sql, inner)!['purged'], 0);
    await due(4);
    await a.run([purge(t[2], expired: false)]); // the user
    expect(nodeRow(a.engine.sql, t[2])!['purged'], 1);
    expect(nodeRow(a.engine.sql, inner)!['purged'], 2);
    expect(purged, [0, 2, 0, 0, 0, 0, 2]);

    // SYNC-5.3-b: top / {deep, side, full}, all in the bin.
    final top = net.id(), deep = net.id(), side = net.id(), full = net.id();
    final put = [for (var i = 0; i < 4; i++) net.id()];
    final w = [for (var i = 0; i < 3; i++) net.id()];
    final splitLate = net.id(), third = net.id();
    KnownOp into(int i, Uint8List dir) =>
        op('node.move', {'node_id': put[i], 'parent_id': dir});
    int isPurged(Uint8List id) => nodeRow(a.engine.sql, id)!['purged']! as int;
    await a.run([
      folder(top, null, 'Верх'),
      folder(deep, top, 'Глубже'),
      folder(side, top, 'Рядом'),
      folder(full, top, 'С конфликтом'),
      for (final x in w) objectAdd(net, x),
      fileNode(third, full, 'Спор.TXT', w[0]),
      for (final x in [w[1], w[2]])
        op('node.version', {
          'node_id': third,
          'object_id': x,
          'base_object_id': w[0],
          'modified_at': 1,
        }),
      for (final (i, id) in put.indexed)
        if (i.isOdd) folder(id, null, 'Перенос $i'),
      trash(side),
    ]);
    net.clock += 10; // [side] lay in the bin before its folder (SYNC-5.3-r)
    await a.run([
      for (final id in [deep, full, top]) trash(id),
    ]);
    net.clock += 31 * day;
    await a.run([
      folder(put[0], deep, 'Новая'),
      op('conflict.resolve', {
        'node_id': third,
        'split': [
          {'object_id': w[2], 'new_node_id': splitLate},
        ],
      }),
    ]);
    await a.run([
      for (final id in [deep, side, full, top]) purge(id, expired: true),
    ]);
    expect([deep, side, full, top].map(isPurged), [0, 2, 0, 0]);
    net.clock += 29 * day;
    await a.run([into(1, deep)]);
    net.clock += 2 * day;
    await a.run([
      for (final id in [deep, full, top]) purge(id, expired: true),
    ]);
    expect([deep, full, top].map(isPurged), [0, 2, 0]);
    net.clock += 31 * day;
    await a.run([purge(top, expired: true)]);
    await a.run([folder(put[2], deep, 'Поздняя'), into(3, top)]);
    expect([top, deep, ...put].map(isPurged), [2, 2, 2, 2, 0, 0]);
    for (final id in [put[2], put[3]]) {
      expect(nodeRow(a.engine.sql, id)!['parent_id'], lostFolderId);
    }

    // SYNC-5.3-r: a restore after the purge by the term, of a folder with
    // something the user deleted, something erased and something that lay in
    // the bin itself; of a folder the user then deleted for good.
    await a.run([
      purge(put[1]),
      purge(t[0]),
      op('object.gc', {'object_id': w[0]}),
    ]);
    await a.run([untrash(top), untrash(t[0]), untrash(put[1])]);
    expect([top, deep, side, full, third, put[0], put[1], t[0]].map(isPurged), [
      0,
      0,
      0,
      0,
      0,
      0,
      1,
      1,
    ]);
    expect(nodeRow(a.engine.sql, top)!['parent_id'], lostFolderId);
    expect(nodeRow(a.engine.sql, side)!['bin_from'], net.clock);

    // SYNC-5.3-e: a revocation by the term, too early and in time.
    final share = net.id();
    final revoke = op('share.revoke', {'share_id': share, 'expired': true});
    final term = net.clock + day;
    Object? revoked() =>
        a.engine.sql.one('SELECT revoked_at FROM shares')!['revoked_at'];
    await a.run([
      op('share.create', {
        'share_id': share,
        'kind': 'file',
        'live': false,
        'mfk': net.bytes(32),
        'password': false,
        'share_msg_ids': <int>[],
        'node_ids': <Uint8List>[],
        'expires_at': term,
        'title': 'a.txt',
        'allow_save': false,
      }),
      revoke,
    ]);
    expect(revoked(), isNull);
    // The very second of the term, then the next one.
    net.clock = term - 1;
    await a.run([revoke]);
    expect(net.clock, term);
    expect(revoked(), isNull);
    await a.run([revoke]);
    expect(revoked(), term + 1);

    // SYNC-5.3-r: a move after the purge by the term. m: a folder with a
    // file, moved to [open]; a file that lay in the bin itself, to the root;
    // a folder moved into itself; a hidden file, to a deleted hidden folder; a
    // file the user deleted; a file erased from the channel.
    final m = [for (var i = 0; i < 6; i++) net.id()];
    final inM = net.id();
    final mo = [for (var i = 0; i < 6; i++) net.id()];
    KnownOp move(int i, Uint8List? to) =>
        op('node.move', {'node_id': m[i], 'parent_id': to});
    await a.run([
      for (final x in mo) objectAdd(net, x),
      folder(m[0], null, 'Переезд'),
      fileNode(inM, m[0], 'Внутри.TXT', mo[0]),
      fileNode(m[1], m[0], 'Отдельно.TXT', mo[1]),
      folder(m[2], null, 'В себя'),
      for (final i in [3, 4, 5]) fileNode(m[i], null, 'Файл $i.TXT', mo[i]),
      op('node.set', {'node_id': m[3], 'hidden': true}),
      trash(m[1]),
    ]);
    net.clock += 10;
    await a.run([
      for (final i in [0, 2, 3, 4, 5]) trash(m[i]),
    ]);
    net.clock += 31 * day;
    await a.run([
      for (final i in [0, 2, 3, 4, 5]) purge(m[i], expired: true),
    ]);
    expect([inM, ...m].map(isPurged), [2, 2, 2, 2, 2, 2, 2]);
    net.clock += 31 * day;
    await a.run([
      purge(m[4]),
      op('object.gc', {'object_id': mo[5]}),
    ]);
    await a.run([
      move(1, null),
      move(0, open),
      move(2, m[2]),
      move(3, secret),
      move(4, open),
      move(5, open),
    ]);
    expect([inM, ...m].map(isPurged), [0, 0, 0, 0, 0, 1, 2]);
    expect(
      [
        for (final id in [inM, m[0], m[1], m[2], m[3]])
          nodeRow(a.engine.sql, id)!['parent_id'],
      ],
      [m[0], open, null, lostFolderId, hiddenFolderId],
    );
    expect(nodeRow(a.engine.sql, m[1])!['trashed_at'], isNull);
    expect(nodeRow(a.engine.sql, m[3])!['hidden'], 1);
    await a.run([a.engine.makeCheckpoint()]);
    return net;
  } finally {
    a.dispose();
  }
}

/// The place of a tombstone (SYNC-5.3-p): a file and a folder with what lies
/// in it, purged before and after the folders above are renamed and moved, a
/// purge and a rename that race, a purge out of the bin and of a file in
/// «Потерянные», an edit of a tombstone; purges in a hidden folder that is
/// shown later and in a folder of the bin that is restored later.
Future<SimNet> _purgedPlaceScenario() async {
  final net = SimNet(seed: 2033);
  final a = SimDevice(net, 'ПК');
  final b = SimDevice(net, 'Телефон');
  try {
    await a.run([register(a)]);
    await b.run([register(b)]);
    final top = net.id(), dir = net.id(), sub = net.id(), other = net.id();
    final o = [for (var i = 0; i < 6; i++) net.id()];
    final n = [for (var i = 0; i < 6; i++) net.id()];
    await a.pull();
    await a.run([
      folder(top, null, 'Архив'),
      folder(dir, top, 'Письма'),
      folder(sub, dir, 'Straße'),
      folder(other, null, 'Другое'),
      for (var i = 0; i < 6; i++) ...[
        objectAdd(net, o[i]),
        fileNode(n[i], i < 3 ? sub : dir, 'Файл $i.TXT', o[i]),
      ],
    ]);
    KnownOp purge(Uint8List id) => op('node.purge', {'node_id': id});
    await a.run([purge(n[0])]);
    await b.pull();
    a.enqueue([purge(n[1])]);
    b.enqueue([
      op('node.rename', {'node_id': top, 'name': 'Старое'}),
    ]);
    a.push();
    b.push();
    await a.settle();
    await b.settle();
    await a.run([
      op('node.move', {'node_id': dir, 'parent_id': other}),
      op('node.trash', {'node_id': sub}),
      op('node.untrash', {'node_id': n[2]}),
      purge(n[2]),
    ]);
    await b.pull();
    await b.run([
      op('node.trash', {'node_id': n[3]}),
      purge(n[3]),
      purge(dir),
      op('node.rename', {'node_id': other, 'name': 'Потом'}),
      purge(n[4]),
    ]);
    final late = net.id();
    await b.run([
      objectAdd(net, late),
      op('node.version', {
        'node_id': n[5],
        'object_id': late,
        'base_object_id': o[5],
        'modified_at': 1,
      }),
    ]);
    final secret = net.id(), inner = net.id(), bin = net.id();
    final hid = net.id(), binned = net.id();
    await b.run([
      folder(secret, null, 'Скрытое'),
      folder(inner, secret, 'Внутри'),
      folder(bin, null, 'Корзина'),
      op('node.set', {'node_id': secret, 'hidden': true}),
      fileNode(hid, inner, 'Файл 6.TXT', late),
      fileNode(binned, bin, 'Файл 7.TXT', late),
      op('node.trash', {'node_id': bin}),
    ]);
    final binnedAt = nodeRow(b.engine.sql, bin)!['trashed_at'];
    expect(binnedAt, isNotNull);
    net.clock += 100;
    await b.run([
      purge(inner),
      purge(binned),
      op('node.set', {'node_id': secret, 'hidden': false}),
      op('node.untrash', {'node_id': bin}),
    ]);
    // SYNC-7.1-r: a file whose object was collected already is deleted for
    // good: `state = 3` stays, `unref_since_msg` is the later deletion.
    final gone = net.id();
    await b.run([
      op('object.gc', {'object_id': o[0]}),
      fileNode(gone, null, 'Поздний.txt', o[0]),
    ]);
    int? unref() =>
        b.engine.sql.one(
              'SELECT unref_since_msg AS u FROM objects WHERE object_id = ? '
              'AND state = 3',
              [o[0]],
            )!['u']
            as int?;
    final collected = unref()!;
    await b.run([purge(gone)]);
    expect(unref(), greaterThan(collected));
    // Not a file whose own node was purged earlier: the purge of its folder
    // removes no reference.
    final last = net.id(), early = net.id(), twin = net.id();
    final ox = net.id(), oy = net.id();
    await b.run([
      folder(last, null, 'Ещё'),
      objectAdd(net, ox),
      objectAdd(net, oy),
      fileNode(early, last, 'Файл 8.TXT', ox),
      fileNode(twin, last, 'Файл 9.TXT', oy),
    ]);
    await b.run([purge(early)]);
    await b.run([purge(twin)]);
    await b.run([
      op('object.gc', {'object_id': ox}),
    ]);
    List<Object?> dates() => [
      for (final id in [ox, oy])
        b.engine.sql.one(
          'SELECT unref_since_msg AS u FROM objects WHERE object_id = ?',
          [id],
        )!['u'],
    ];
    final before = dates();
    await b.run([purge(last)]);
    expect(dates(), before);
    await b.run([b.engine.makeCheckpoint()]);
    await a.pull();
    expect(a.hash, b.hash);
    for (final (id, hidden, date) in [
      (hid, 1, null),
      (inner, 1, null),
      (binned, 0, binnedAt),
    ]) {
      final r = nodeRow(a.engine.sql, id)!;
      expect((r['hidden'], r['trashed_at']), (hidden, date));
    }
    Uint8List place(List<String> path) =>
        path.map(nameKey).fold(rootPlace, (p, k) => placeIn(crypto, p, k));
    final want = {
      n[0]: ['Архив', 'Письма', 'Straße', 'Файл 0.TXT'],
      n[1]: ['Архив', 'Письма', 'Straße', 'Файл 1.TXT'],
      n[2]: [lostFolderName, 'Файл 2.TXT'],
      n[3]: ['Другое', 'Письма', 'Файл 3.TXT'],
      sub: ['Другое', 'Письма', 'Straße'],
      n[5]: ['Другое', 'Письма', 'Файл 5.TXT'],
    };
    for (final MapEntry(key: id, value: path) in want.entries) {
      expect(nodeRow(a.engine.sql, id)!['purged_place'], place(path));
    }
    return net;
  } finally {
    a.dispose();
    b.dispose();
  }
}

/// Containers of small files (INDEX_SYNC_SPEC.md 4.5, 5.8; SYNC-5.8-c):
/// registration in two records, the same container registered again (its
/// node operations empty, SYNC-4.5-b), `object.gc` of a nested file, two
/// concurrent repacks (the second empty), a repack listing an already
/// collected file (empty), GC of dead containers, a repack during a key
/// rotation, `object.reencrypt` with `in` in two records (the old container
/// dies with its last file at the latest `unref_since_msg` of its files,
/// SYNC-7.1-r, SYNC-7.2-d), a file registered into a collected container.
/// SYNC-7.3-d (25.12.2026): repacks into a container registered by an
/// earlier record and into one taken in the same record (both empty, `new`
/// is marked), and
/// a late file that makes a marked old container live, repacked again.
Future<SimNet> _containersScenario() async {
  final net = SimNet(seed: 2029);
  final a = SimDevice(net, 'ПК');
  final b = SimDevice(net, 'Телефон');
  try {
    await a.run([register(a)]);
    await b.run([register(b)]);
    await a.pull();
    final dir = net.id();
    await a.run([folder(dir, null, 'Заметки')]);
    // Six 200-byte files after a 100-byte directory.
    int off(int i) => 104 + 200 * i;
    final f = [for (var i = 0; i < 6; i++) net.id()];
    final n = [for (var i = 0; i < 6; i++) net.id()];
    KnownOp node(int i) => fileNode(n[i], dir, 'заметка $i.txt', f[i]);
    final x = net.id();
    // SYNC-4.5-b, SYNC-4.5-h: one container, registered in two records.
    await a.run([
      containerAdd(net, x, size: off(4)),
      for (final i in [0, 1]) ...[fileIn(net, f[i], x, off: off(i)), node(i)],
    ]);
    await a.run([
      for (final i in [2, 3]) ...[fileIn(net, f[i], x, off: off(i)), node(i)],
    ]);
    await b.pull();
    // SYNC-4.5-b: the same container registered again (an integrity check
    // adopting it while the writer's record was on its way): the repeated
    // object.add of a file empties its node operations in that record.
    await b.run([
      containerAdd(net, x, size: off(4)),
      fileIn(net, f[2], x, off: off(2)),
      fileNode(net.id(), null, 'заметка 2.txt', f[2]),
      fileIn(net, f[3], x, off: off(3)),
      op('node.version', {
        'node_id': n[3],
        'object_id': f[3],
        'base_object_id': f[3],
        'modified_at': 0,
      }),
    ]);
    await a.pull();
    // SYNC-7.2-d: GC of a nested file deletes nothing.
    await b.run([
      op('node.purge', {'node_id': n[1]}),
    ]);
    await b.run([
      op('object.gc', {'object_id': f[1]}),
    ]);
    await a.pull();
    // SYNC-7.3-d: two devices repack at once; the second is empty.
    final y = net.id(), z = net.id();
    List<(Uint8List, int, int)> place(List<int> files) => [
      for (var j = 0; j < files.length; j++) (f[files[j]], off(j), 200),
    ];
    a.enqueue([
      containerAdd(net, y, size: off(3)),
      containerRepack(x, y, place([0, 2, 3])),
    ]);
    b.enqueue([
      containerAdd(net, z, size: off(3)),
      containerRepack(x, z, place([0, 2, 3])),
    ]);
    a.push();
    b.push();
    await a.settle();
    await b.settle();
    // A repack listing a file collected earlier in channel order: empty.
    await a.run([
      op('node.purge', {'node_id': n[2]}),
    ]);
    await a.run([
      op('object.gc', {'object_id': f[2]}),
    ]);
    final w = net.id(), v = net.id();
    await b.pull();
    await b.run([
      containerAdd(net, w, size: off(3)),
      containerRepack(y, w, place([0, 2, 3])),
    ]);
    await b.run([
      containerAdd(net, v, size: off(2)),
      containerRepack(y, v, place([0, 3])),
    ]);
    // Dead containers go to GC: the old one, the empty repacks.
    await a.pull();
    await a.run([
      for (final o in [x, z, w]) op('object.gc', {'object_id': o}),
    ]);
    // A late file into a collected container is registered collected.
    await a.run([fileIn(net, f[4], x, off: off(1)), node(4)]);
    // Key rotation; a repack during it keeps the files and their FK.
    for (final d in [a, b]) {
      await d.pull();
    }
    net.masters[2] = net.bytes(32);
    await a.run([
      op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
    ]);
    a.enterPassword();
    await b.pull();
    b.enterPassword();
    await b.settle();
    final u = net.id();
    await b.run([
      containerAdd(net, u, size: off(2)),
      containerRepack(v, u, place([0, 3])),
      op('object.gc', {'object_id': y}),
    ]);
    // CRYPTO-4.5-g, SYNC-4.5-c: files move to a new container, in two
    // records; the old one is held by them in state 2.
    await a.pull();
    final r = net.id(), g0 = net.id(), g3 = net.id();
    KnownOp reenc(Uint8List from, Uint8List to, int i) =>
        op('object.reencrypt', {
          'old_object_id': from,
          'new_object_id': to,
          'fk': net.bytes(32),
          'parts': <Object?>[],
          'in': {'o': r, 'off': off(i), 'len': 200},
        });
    await a.run([containerAdd(net, r, size: off(2)), reenc(f[0], g0, 0)]);
    await a.run([reenc(f[3], g3, 1)]);
    await b.pull();
    // The old container dies with its last file: unreferenced since the
    // later re-encryption, not since the gc (SYNC-7.1-r).
    await b.run([
      op('object.gc', {'object_id': f[0]}),
    ]);
    await b.run([
      op('object.gc', {'object_id': f[3]}),
      op('object.gc', {'object_id': v}),
    ]);
    await b.run([
      op('object.gc', {'object_id': u}),
    ]);
    await a.pull();
    // SYNC-7.3-d: a sealed repack (b) reaches the channel after another
    // device (a) registered its new container: empty.
    final p = net.id(), q = net.id(), s = net.id(), t = net.id();
    final h = [for (var i = 0; i < 4; i++) net.id()];
    KnownOp file(int i, Uint8List box, int at) =>
        fileIn(net, h[i], box, off: off(at));
    KnownOp late(int i) => fileNode(net.id(), dir, 'поздняя $i.txt', h[i]);
    await a.run([
      containerAdd(net, p, size: off(3)),
      for (final i in [0, 1]) ...[file(i, p, i), late(i)],
    ]);
    await b.pull();
    final moves = [(h[0], off(0), 200), (h[1], off(1), 200)];
    final addQ = containerAdd(net, q, size: off(2));
    b.enqueue([addQ, containerRepack(p, q, moves)]);
    b.push(lost: true);
    await a.run([addQ]);
    await b.settle();
    // `new` taken in the same record by a file: empty.
    await b.run([
      containerAdd(net, s, size: off(3)),
      file(3, s, 2),
      late(3),
      containerRepack(p, s, moves),
    ]);
    // Applied: p is marked. A late file makes it live; repacked again.
    await b.run([
      containerAdd(net, t, size: off(2)),
      containerRepack(p, t, moves),
    ]);
    await a.pull();
    await a.run([file(2, p, 2), late(2)]);
    expect(objectState(a.engine.sql, p), 0);
    final t2 = net.id();
    await a.run([
      containerAdd(net, t2, size: off(1)),
      containerRepack(p, t2, [(h[2], off(0), 200)]),
    ]);
    // And a marked container that stays live.
    final t3 = net.id();
    await a.run([
      containerAdd(net, t3, size: off(2)),
      containerRepack(t, t3, moves),
    ]);
    await a.run([fileIn(net, f[5], t, off: off(1)), node(5)]);
    await a.run([a.engine.makeCheckpoint()]);
    await b.pull();
    expect(a.hash, b.hash);
    expect(
      [
        for (final o in [p, q, s, t, t2, t3])
          (
            objectState(a.engine.sql, o),
            objectRow(a.engine.sql, o)['repacked'],
          ),
      ],
      // q and s are the `new` of empty repacks: marked, s is live.
      [(2, 1), (2, 1), (0, 1), (0, 1), (0, 0), (0, 0)],
    );
    final st = {
      for (final row in a.engine.sql.select(
        'SELECT object_id, state FROM objects',
      ))
        hexOf(row['object_id']! as Uint8List): row['state'],
    };
    expect(
      [
        for (final o in [x, y, z, w, v, u]) st[hexOf(o)],
      ],
      [3, 3, 3, 3, 3, 3],
    );
    expect(st[hexOf(r)], 0);
    expect(st[hexOf(f[4])], 3);
    return net;
  } finally {
    a.dispose();
    b.dispose();
  }
}

/// The new channel of a moved storage and the plaintext file of its S'.
final class _MovedNet extends SimNet {
  _MovedNet(SimNet from) : super(seed: 2037, movedFrom: from);
  late final Uint8List sPrime;
}

/// SYNC-12.6-b, SYNC-12.1-d, SYNC-7.1-r: the storage moves to a new channel
/// from a mirror whose filter left a container out. The journal starts from
/// S' of the real [ChannelSwitch], where that container and its files are in
/// `state = 4`; then every operation that meets such a container or file.
Future<SimNet> _containersMovedScenario() async {
  const day = 24 * 3600;
  final old = SimNet(seed: 2036);
  final a = SimDevice(old, 'ПК');
  final devices = [a];
  final restoreDb = sqlite3.openInMemory();
  final restoreRing = old.ringFor(1);
  try {
    await a.run([register(a)]);
    int off(int i) => 104 + 200 * i;
    final kept = old.id(), out = old.id();
    await a.run([folder(kept, null, 'В зеркале'), folder(out, null, 'Вне')]);
    // Real documents: the mirror knows parts by their name and caption.
    Future<(Uint8List, KnownOp)> box(SimNet net, SimDevice d, int files) async {
      final up = await uploadObject(
        crypto: crypto,
        keys: d.ring,
        channel: net,
        type: ObjectType.container,
        data: net.bytes(off(files)),
        mime: ContainerFormat.captionMime,
        mtimeMs: 0,
        padded: true,
      );
      return (up.objectId, up.addOp());
    }

    final f = [for (var i = 0; i < 9; i++) old.id()];
    final n = [for (var i = 0; i < 9; i++) old.id()];
    final m = [for (var i = 0; i < 3; i++) old.id()];
    final mn = [for (var i = 0; i < 3; i++) old.id()];
    final (x, addX) = await box(old, a, 9);
    final (y, addY) = await box(old, a, 3);
    await a.run([
      addX,
      for (var i = 0; i < 8; i++) ...[
        fileIn(old, f[i], x, off: off(i)),
        fileNode(n[i], out, 'вне $i.txt', f[i]),
      ],
      addY,
      for (var i = 0; i < 3; i++) ...[
        fileIn(old, m[i], y, off: off(i)),
        fileNode(mn[i], kept, 'есть $i.txt', m[i]),
      ],
    ]);
    // Before the move: f6 is collected (stays 3), f7 waits for its GC (→ 4).
    await a.run([
      for (final i in [6, 7]) op('node.purge', {'node_id': n[i]}),
      op('object.gc', {'object_id': f[6]}),
    ]);
    final mirror = old.id();
    await a.run([
      MirrorCopier.setOp(
        mirrorId: mirror,
        kind: MirrorKinds.disk,
        enabled: true,
        // Room for y only (SYNC-12.1-e: x is not complete, f8 is missing).
        filter: MirrorFilter(limit: off(3)),
      ),
    ]);
    final fs = MemoryMirrorFileSystem();
    final copied = await MirrorCopier(
      engine: a.engine,
      source: old,
      store: DiskMirrorStore(fs, source: old),
      mirrorId: mirror,
    ).run();
    expect((copied.caughtUp, copied.filtered), (true, 1));

    // ---- the move ----
    final store = DiskMirrorStore(fs);
    final view = MirrorView(
      store,
      await readMirror(crypto: crypto, keys: restoreRing, store: store),
    );
    final restorer = old.id();
    final engine = SyncEngine(
      db: restoreDb,
      crypto: crypto,
      keys: restoreRing,
      storageId: old.storageId,
      deviceId: restorer,
      blockLoader: mirrorBlockLoader(crypto, view),
    );
    final net = _MovedNet(old);
    try {
      await restoreFromMirror(engine: engine, view: view, sqlite: sqlite3);
      expect(engine.stateHash(), a.hash);
      final moved = await ChannelSwitch(
        engine: engine,
        view: view,
        sqlite: sqlite3,
        newChannel: net,
        newChannelRef: 2,
        keysBin: old.bytes(64),
        fromMirrorChannel: false,
      ).run();
      expect(moved.epoch, 1);
      expect(moved.uploadedParts, 1);
      expect(moved.outsideMirror, 8, reason: 'x, f0…f5 and f7');
    } finally {
      engine.dispose();
    }
    final r = SimDevice(net, 'Новый ПК', id: restorer, database: restoreDb)
      ..lastId = net.messages.last.id;
    final b = SimDevice(net, 'Телефон');
    devices.addAll([r, b]);
    final sPrime = (await b.join())!;
    final fk = unwrapObjectKey(
      crypto: crypto,
      keys: b.ring,
      type: ObjectType.indexSnapshot,
      objectId: sPrime.objectId,
      fkWrapped: sPrime.fkWrapped,
      minKeyVersion: 1,
    );
    net.sPrime = await downloadObject(
      crypto: crypto,
      channel: net,
      fk: fk,
      objectId: sPrime.objectId,
      type: ObjectType.indexSnapshot,
      size: sPrime.size,
      msgIds: sPrime.msgIds,
      partHashes: sPrime.partHashes,
    );
    fk.dispose();
    expect(b.hash, r.hash);
    int state(Uint8List id) => objectState(r.engine.sql, id);
    expect(
      [
        for (final o in [x, y, ...f.take(8)]) state(o),
      ],
      [
        4, 0, 4, 4, 4, 4, 4, 4, 3, 4, //
      ],
    );

    // ---- the new epoch ----
    await r.run([register(r)]);
    await b.run([register(b)]);
    await r.pull();
    // SYNC-4.5-b: a file registered late in a container outside the mirror.
    await r.run([
      fileIn(net, f[8], x, off: off(8)),
      fileNode(n[8], out, 'поздний.txt', f[8]),
    ]);
    expect(state(f[8]), 4);
    // References do not change state 4: a second node, a purge, a gc.
    await r.run([fileNode(net.id(), kept, 'ссылка.txt', f[0])]);
    await r.run([
      op('node.purge', {'node_id': n[1]}),
      for (final o in [f[1], x]) op('object.gc', {'object_id': o}),
    ]);
    expect(
      [
        for (final o in [f[0], f[1], x]) state(o),
      ],
      [4, 4, 4],
    );
    expect(objectRow(r.engine.sql, f[1])['unref_since_msg'], isNotNull);
    // SYNC-7.3-d: a container outside the mirror is not repacked.
    final (z, addZ) = await box(net, r, 8);
    await r.run([
      addZ,
      containerRepack(x, z, [
        for (final (j, i) in [0, 1, 2, 3, 4, 5, 7, 8].indexed)
          (f[i], off(j), 200),
      ]),
    ]);
    expect((state(x), state(z)), (4, 2));
    expect(objectRow(r.engine.sql, z)['repacked'], 1);
    // The device still had the file: uploaded again, a new version.
    final (w, addW) = await box(net, r, 3);
    final again = net.id();
    await r.run([
      addW,
      fileIn(net, again, w, off: off(0)),
      op('node.version', {
        'node_id': n[2],
        'object_id': again,
        'base_object_id': f[2],
        'modified_at': 1,
      }),
    ]);
    expect((state(again), state(f[2])), (0, 4));
    // SYNC-4.5-c: the new object has the state of the place in `in`; a file
    // that is there does not move outside the mirror, and moves later.
    final g3 = net.id(), g4 = net.id(), gm = net.id();
    final gone = net.id();
    KnownOp reenc(Uint8List from, Uint8List to, Uint8List box, int at) =>
        op('object.reencrypt', {
          'old_object_id': from,
          'new_object_id': to,
          'fk': net.bytes(32),
          'parts': <Object?>[],
          'in': {'o': box, 'off': off(at), 'len': 200},
        });
    await r.run([
      reenc(f[3], g3, w, 1),
      reenc(f[4], g4, x, 4),
      reenc(m[2], gone, x, 5),
    ]);
    bool known(Uint8List id) =>
        r.engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [id]);
    expect(known(gone), isFalse);
    expect(
      [
        for (final o in [g3, g4, f[3], f[4], m[2]]) state(o),
      ],
      [
        0, 4, 4, 4, 0, //
      ],
    );
    await r.run([reenc(m[2], gm, w, 2)]);
    expect((state(gm), state(m[2])), (0, 2));
    // Nor does a file in state 2, which could still come back.
    await r.run([reenc(m[2], gone, x, 5)]);
    expect((state(m[2]), known(gone)), (2, false));
    // SYNC-5.3-r: restored after a purge by the term: the file of the mirror
    // comes back, the one outside it stays deleted.
    await r.run([
      for (final i in [mn[0], n[5]]) op('node.trash', {'node_id': i}),
    ]);
    net.clock += 31 * day;
    await b.pull();
    await b.run([
      for (final i in [mn[0], n[5]])
        op('node.purge', {'node_id': i, 'expired': true}),
    ]);
    await r.run([
      for (final i in [mn[0], n[5]]) op('node.untrash', {'node_id': i}),
    ]);
    expect(
      [
        for (final i in [mn[0], n[5]]) nodeRow(r.engine.sql, i)!['purged'],
      ],
      [0, 2],
    );
    // The mirrored container works as before: repacked, collected.
    final (q, addQ) = await box(net, r, 2);
    await b.run([
      op('object.gc', {'object_id': m[2]}),
    ]);
    await r.pull();
    await r.run([
      addQ,
      containerRepack(y, q, [(m[0], off(0), 200), (m[1], off(1), 200)]),
      op('object.gc', {'object_id': y}),
    ]);
    // Nor into a collected container.
    await r.run([reenc(m[0], gone, y, 0)]);
    expect((state(y), state(m[0]), known(gone)), (3, 0, false));
    // Nothing of x is referenced any more: it still stays outside.
    await r.run([
      op('node.purge', {'node_id': out}),
      op('object.gc', {'object_id': x}),
    ]);
    expect(
      [
        for (final o in [x, y, q]) state(o),
      ],
      [4, 3, 0],
    );
    await r.run([r.engine.makeCheckpoint()]);
    await b.pull();
    expect(b.stopped, isNull);
    expect(b.hash, r.hash);
    expect(r.engine.channelEpoch, 1);
    return net;
  } finally {
    for (final d in devices) {
      d.dispose();
    }
    restoreRing.dispose();
  }
}
