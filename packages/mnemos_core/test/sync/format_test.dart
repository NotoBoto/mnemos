// Journal record and operation encoding (SYNC-4.4-a, SYNC-4.2-u),
// seen_ops (SYNC-5.5-s), state_hash (SYNC-6.6-a).
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart' show GZipEncoder;
import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

Uint8List id([int fill = 1]) => Uint8List(16)..fillRange(0, 16, fill);
Uint8List key([int fill = 2]) => Uint8List(32)..fillRange(0, 32, fill);

void main() {
  setUpAll(initCrypto);

  test('SYNC-5.8-a an existing database without meta.rules_version gets it on '
      'open and the same state_hash as a new one (database from before '
      '15.12.2026, or restored from an old copy)', () {
    final fresh = sqlite3.openInMemory();
    final old = sqlite3.openInMemory();
    addTearDown(fresh.close);
    addTearDown(old.close);
    createSchema(fresh);
    createSchema(old);
    old.execute("DELETE FROM meta WHERE key = 'rules_version'");
    expect(stateHash(Sql(old), crypto), isNot(stateHash(Sql(fresh), crypto)));
    createSchema(old); // the next open of the same file
    expect(stateHash(Sql(old), crypto), stateHash(Sql(fresh), crypto));
    // INSERT OR IGNORE: a version raised by rules.upgrade is kept.
    old.execute("UPDATE meta SET value = ? WHERE key = 'rules_version'", [
      cborEncode(2),
    ]);
    createSchema(old);
    expect(
      cborDecode(
        old
                .select("SELECT value FROM meta WHERE key = 'rules_version'")
                .single['value']
            as Uint8List,
      ),
      2,
    );
  });

  test('a profile made before containers gets container_off/len on open; '
      'its state hash and snapshot match a fresh profile', () {
    final fresh = sqlite3.openInMemory();
    final old = sqlite3.openInMemory();
    addTearDown(fresh.close);
    addTearDown(old.close);
    createSchema(fresh);
    createSchema(old);
    old.execute('DROP INDEX objects_container');
    old.execute('DROP INDEX objects_size');
    old.execute('ALTER TABLE objects DROP COLUMN container_off');
    old.execute('ALTER TABLE objects DROP COLUMN container_len');
    old.execute('ALTER TABLE objects DROP COLUMN repacked');
    createSchema(old); // the next open of the same file
    createSchema(old); // idempotent
    final row = [
      id(1), 7, Uint8List(32), 300, null, 'application/octet-stream', 1, //
      cborEncode([1]), cborEncode([Uint8List(32)]), null, null, null, 1, //
      Uint8List(16), 0,
    ];
    for (final db in [fresh, old]) {
      db.execute(
        'INSERT INTO objects(object_id, type, fk, size, cid, mime, padded, '
        'part_msg_ids, part_hashes, container, container_off, container_len, '
        'created_at, created_by, state) VALUES '
        '(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        row,
      );
    }
    expect(stateHash(Sql(old), crypto), stateHash(Sql(fresh), crypto));
    expect(
      old.select(
        'SELECT 1 FROM sqlite_master WHERE name IN '
        "('objects_container', 'objects_size')",
      ),
      hasLength(2),
    );
  });

  test('a profile made before the place of tombstones gets it on open, its '
      'tombstones without one (SYNC-5.3-p)', () {
    final old = sqlite3.openInMemory();
    addTearDown(old.close);
    createSchema(old);
    old.execute('ALTER TABLE nodes DROP COLUMN purged_place');
    old.execute(
      'INSERT INTO nodes(node_id, kind, name, name_key, created_at, '
      "modified_at, purged) VALUES (x'01', 2, 'a', 'a', 1, 1, 1)",
    );
    createSchema(old);
    createSchema(old); // idempotent
    expect(old.select('SELECT purged_place FROM nodes').single, {
      'purged_place': null,
    });
  });

  test('a profile made before the start of the trash term counts it from the '
      'date of the trash (SYNC-5.3-b)', () {
    final old = sqlite3.openInMemory();
    addTearDown(old.close);
    createSchema(old);
    old.execute('ALTER TABLE nodes DROP COLUMN bin_from');
    for (final (i, (trashed, purged)) in [(7, 0), (null, 0), (7, 1)].indexed) {
      old.execute(
        'INSERT INTO nodes(node_id, kind, name, name_key, created_at, '
        "modified_at, trashed_at, purged) VALUES (?, 2, 'a', 'a', 1, 1, ?, ?)",
        [
          Uint8List.fromList([i]),
          trashed,
          purged,
        ],
      );
    }
    createSchema(old);
    old.execute('UPDATE nodes SET bin_from = 9 WHERE bin_from = 7');
    createSchema(old); // idempotent
    expect(
      [
        for (final r in old.select(
          'SELECT bin_from FROM nodes ORDER BY node_id',
        ))
          r['bin_from'],
      ],
      [9, null, null],
    );
  });

  group('operations (SYNC-4.4-a)', () {
    test('every v1 type has a schema and round-trips through CBOR', () {
      expect(opSchemas.keys, hasLength(46)); // + container.repack (4.5)
      final samples = <KnownOp>[
        KnownOp('node.create', {
          'node_id': id(),
          'parent_id': null,
          'kind': 1,
          'name': 'x',
          'modified_at': 0,
        }),
        KnownOp('object.add', {
          'object_id': id(),
          'type': 1,
          'fk': key(),
          'size': 5,
          'mime': 'image/jpeg',
          'padded': true,
          'parts': [
            {'msg_id': 7, 'part_hash': key(3)},
          ],
          'media': {'taken_at': 1, 'lat_e7': -339000000, 'lon_e7': 1512000000},
        }),
        KnownOp('container.repack', {
          'old_object_id': id(),
          'new_object_id': key().sublist(0, 16)..[0] ^= 0xff,
          'entries': [
            {'object_id': id(), 'off': 104, 'len': 112},
          ],
        }),
        KnownOp('setting.set', {
          'scope': 'profile',
          'key': 'trash_days',
          'value': {'n': 30},
        }),
        KnownOp('conflict.resolve', {
          'node_id': id(),
          'split': [
            {'object_id': id(3), 'new_node_id': id(4)},
          ],
        }),
        // SYNC-5.3-s: share changes; expiry in signed seconds, null clears.
        KnownOp('share.set', {
          'share_id': id(),
          'revision': 1,
          'manifest_object': id(2),
          'expires_at': null,
          'note': null,
          'owner': 'Аня',
          'allow_save': true,
        }),
        KnownOp('share.set', {
          'share_id': id(),
          'revision': 2,
          'manifest_object': id(2),
          'expires_at': -86400,
          'title': 'Отпуск', // renaming (SHARE-6-b)
        }),
        KnownOp('share.rekey', {
          'share_id': id(),
          'revision': 3,
          'mfk': key(),
          'password': true,
          'link_key': 'p.x',
          'manifest_object': id(2),
          'manifest_msg_id': 9,
          'share_msg_ids': [3, 9],
        }),
        KnownOp('share.publish', {
          'share_id': id(),
          'revision': 1,
          'manifest_object': id(2),
          'share_msg_ids': <int>[],
        }),
      ];
      for (final o in samples) {
        final back = Op.fromCbor(cborDecode(cborEncode(o.toCbor())));
        expect(back, isA<KnownOp>());
        expect(cborEncode(back.toCbor()), cborEncode(o.toCbor()));
      }
    });

    test('anything off-schema is an UnknownOp (SYNC-4.2-u)', () {
      Map<String, Object?> trash() => {'t': 'node.trash', 'node_id': id()};
      final bad = <Object?>[
        'not a map',
        {'node_id': id()}, // no type
        {'t': 'node.fly', 'node_id': id()},
        {...trash(), 'extra': 1},
        {'t': 'node.trash'},
        {'t': 'node.trash', 'node_id': Uint8List(15)},
        {'t': 'node.trash', 'node_id': null}, // not nullable
        {
          't': 'node.create',
          'node_id': id(),
          'parent_id': null,
          'kind': 2,
          'name': 'f',
          'modified_at': 0,
        }, // file without object_id
        {
          't': 'node.create',
          'node_id': id(),
          'parent_id': null,
          'kind': 4,
          'name': 'f',
          'modified_at': 0,
        },
        {
          't': 'device.register',
          'device_id': id(),
          'name': 'a',
          'platform': 'p',
          'rules_max': 0,
        },
        {'t': 'media.edit', 'object_id': id(), 'lat_e7': 900000001},
        {
          't': 'share.create',
          'share_id': id(),
          'kind': 'everything',
          'live': false,
          'mfk': key(),
          'password': false,
          'share_msg_ids': <Object?>[],
          'node_ids': <Object?>[],
        },
        {
          't': 'share.create',
          'share_id': id(),
          'kind': 'file',
          'live': false,
          'mfk': key(),
          'password': false,
          'share_msg_ids': <Object?>[],
          'node_ids': <Object?>[],
          'allow_save': false,
        }, // no title (SYNC-5.3-s)
        // Expiry beyond ±8 640 000 000 000 s (SYNC-5.3-s).
        {
          't': 'share.set',
          'share_id': id(),
          'revision': 1,
          'manifest_object': id(),
          'expires_at': 8640000000001,
        },
        {
          't': 'share.set',
          'share_id': id(),
          'revision': 1,
          'manifest_object': id(),
          'title': null,
        }, // title is not nullable (SHARE-6-b)
        {
          't': 'share.set',
          'share_id': id(),
          'manifest_object': id(),
          'note': 'x',
        }, // no revision (SYNC-5.3-s)
        {
          't': 'share.set',
          'share_id': id(),
          'revision': 1,
          'manifest_object': id(),
          'allow_save': null,
        }, // not nullable
        {
          't': 'share.rekey',
          'share_id': id(),
          'revision': 1,
          'mfk': key(),
          'password': false,
          'manifest_object': id(),
          'manifest_msg_id': 1,
          'share_msg_ids': <Object?>[],
          'revision_owner': id(),
        }, // unknown field
        {
          't': 'share.rekey',
          'share_id': id(),
          'revision': 1,
          'mfk': key(),
          'password': false,
          'manifest_object': id(),
          'manifest_msg_id': 0,
          'share_msg_ids': <Object?>[],
        }, // the manifest message is ≥ 1
        {'t': 'share.publish', 'share_id': id(), 'revision': 1}, // no result
        {'t': 'conflict.resolve', 'node_id': id()}, // neither keep nor split
        {
          't': 'object.add',
          'object_id': id(),
          'type': 7,
          'fk': key(),
          'size': 1,
          'mime': 'x',
          'padded': false,
          'parts': [
            {'msg_id': 1, 'part_hash': key()},
          ],
        }, // a container is padded (CRYPTO-5.7-b, INDEX_SYNC_SPEC.md 4.4)
      ];
      for (final b in bad) {
        expect(Op.fromCbor(b), isA<UnknownOp>(), reason: '$b');
      }
      expect(() => KnownOp('node.trash', {}), throwsArgumentError);
    });
  });

  group('records (4.1, 4.4)', () {
    JournalRecord rec() => JournalRecord(
      dev: id(9),
      seq: 3,
      at: 1700000000000,
      ops: [
        KnownOp('node.trash', {'node_id': id()}),
      ],
    );

    test('payload round-trip; fits a text message', () {
      final r = decodeRecordPayload(encodeRecordPayload(rec()));
      expect(r.seq, 3);
      expect(r.ops!.single.type, 'node.trash');
      expect(recordFitsText(rec()), isTrue);
    });

    test('block reference instead of ops', () {
      final ref = JournalBlockRef(
        objectId: id(5),
        fk: key(6),
        partMsgIds: [10, 11],
        partHashes: [key(7), key(8)],
        size: 99999,
      );
      final r = decodeRecordPayload(
        encodeRecordPayload(
          JournalRecord(dev: id(9), seq: 4, at: 0, block: ref),
        ),
      );
      expect(r.block!.partMsgIds, [10, 11]);
      final ops = [
        for (var i = 0; i < 50; i++) KnownOp('node.trash', {'node_id': id(i)}),
      ];
      expect(decodeBlockPlaintext(encodeBlockPlaintext(ops)), hasLength(50));
    });

    test('malformed records are rejected (stop, SYNC-4.2-u)', () {
      Uint8List p(Object? v) => gzipBytes(cborEncode(v));
      final good = rec().toCbor();
      for (final bad in <Object?>[
        [1, 2],
        {...good, 'v': 2},
        {...good, 'seq': 0},
        {...good, 'dev': Uint8List(3)},
        {...good, 'extra': true},
        {...good, 'ops': <Object?>[]},
        {
          ...good,
          'blk': {'o': id()},
        },
      ]) {
        expect(
          () => decodeRecordPayload(p(bad)),
          throwsA(isA<RecordFormatException>()),
          reason: '$bad',
        );
      }
      expect(
        () => decodeRecordPayload(Uint8List.fromList([1, 2, 3])),
        throwsA(isA<RecordFormatException>()),
      );
    });

    test('any compressor output decodes the same (SYNC-4.4-z)', () {
      final r = rec();
      final cbor = cborEncode(r.toCbor());
      final variants = [
        for (final level in [0, 1, 6, 9])
          GZipEncoder().encodeBytes(cbor, level: level),
      ];
      expect(variants.map((v) => v.length).toSet().length, greaterThan(1));
      for (final v in variants) {
        final d = decodeRecordPayload(v);
        expect(cborEncode(d.toCbor()), cbor);
      }
    });

    test('gzip bomb is bounded', () {
      final bomb = gzipBytes(Uint8List(maxRecordPlainBytes + 1));
      expect(bomb.length, lessThan(EnvelopeFormat.journalMaxPayload * 4));
      expect(
        () => gunzipBounded(bomb, maxRecordPlainBytes),
        throwsA(isA<RecordFormatException>()),
      );
    });

    test('fuzz: random and mutated payloads never crash', () {
      final r = Random(5);
      final base = encodeRecordPayload(rec());
      for (var i = 0; i < 3000; i++) {
        final Uint8List input;
        if (i.isEven) {
          input = Uint8List.fromList(
            List<int>.generate(r.nextInt(64), (_) => r.nextInt(256)),
          );
        } else {
          input = Uint8List.fromList(base);
          input[r.nextInt(input.length)] ^= 1 << r.nextInt(8);
        }
        try {
          decodeRecordPayload(input);
        } on RecordFormatException {
          // expected
        }
      }
    });
  });

  group('seen_ops (SYNC-5.5-s)', () {
    test('compressed form: up-to-N plus extras, sorted by device', () {
      final s = SeenOps();
      expect(s.add(id(2), 1), isTrue);
      expect(s.add(id(2), 2), isTrue);
      expect(s.add(id(2), 5), isTrue);
      expect(s.add(id(1), 3), isTrue);
      expect(s.add(id(2), 2), isFalse);
      expect(s.contains(id(2), 2), isTrue);
      expect(s.contains(id(2), 3), isFalse);
      expect(s.gaps(), {
        hexOf(id(2)): [3, 4],
        hexOf(id(1)): [1, 2],
      });
      expect(cborDecode(s.encode()), [
        [
          id(1),
          0,
          [3],
        ],
        [
          id(2),
          2,
          [5],
        ],
      ]);
      s
        ..add(id(2), 3)
        ..add(id(2), 4);
      expect(cborDecode(s.encode()), [
        [
          id(1),
          0,
          [3],
        ],
        [id(2), 5, <int>[]],
      ]);
      expect(SeenOps.decode(s.encode()).encode(), s.encode());
    });
  });

  group('state_hash (SYNC-6.6-a)', () {
    test('independent of insertion order; positional meta not hashed', () {
      Sql make(List<int> order) {
        final db = sqlite3.openInMemory();
        createSchema(db);
        final sql = Sql(db);
        for (final i in order) {
          sql.exec(
            'INSERT INTO albums(album_id, name, created_at) VALUES (?, ?, 1)',
            [id(i), 'a$i'],
          );
        }
        return sql;
      }

      final x = make([1, 2, 3]), y = make([3, 1, 2]);
      expect(stateHash(x, crypto), stateHash(y, crypto));
      x.setMeta('applied_upto_msg', 5);
      expect(stateHash(x, crypto), stateHash(y, crypto));
      // rules_version is always in the state (SYNC-5.8-a) and hashed.
      expect(x.meta('rules_version'), 1);
      x.setMeta('rules_version', 2);
      expect(stateHash(x, crypto), isNot(stateHash(y, crypto)));
      x.db.close();
      y.db.close();
    });

    test('the table order and label are fixed', () {
      expect(syncedTables.map((t) => t.name), [
        'objects', 'nodes', 'versions', 'conflicts', 'media', 'thumbs', //
        'texts', 'albums', 'album_items', 'shares', 'received_shares',
        'devices', 'transfers', 'mirrors', 'synced_settings', 'meta',
      ]);
      expect(stateHashLabel, 'mnemos-state-v1');
    });
  });
}
