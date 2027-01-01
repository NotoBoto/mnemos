// SYNC-12.2-b, SYNC-12.2-d: random histories, a mirror whose map is lost:
// with key changes, records repeated by somebody without keys, and a third
// of them moved to a new channel, which is then mirrored and lost again.
// With the dates the restored state is the one of the channel, to the hash:
// there is no list of accepted differences. Without them the same model must
// meet the known harm, or it would prove nothing. More histories:
// FROM=1 RUNS=1000 dart test test/mirror/lost_map_model_test.dart
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/lost_map.dart';
import '../support/sync_sim.dart';

const day = 86400;

typedef Rows = Map<String, Map<String, Object?>>;

Rows rowsOf(Sql q) => {
  for (final r in q.select('SELECT * FROM nodes'))
    hexOf(r['node_id']! as Uint8List): Map.of(r),
};

bool above(Rows t, String id, bool Function(Map<String, Object?>) f) {
  for (String? at = id; at != null;) {
    final r = t[at]!;
    if (f(r)) return true;
    final p = r['parent_id'] as Uint8List?;
    at = p == null ? null : hexOf(p);
  }
  return false;
}

bool hidden(Rows t, String id) => above(t, id, (r) => r['hidden'] == 1);
bool inBin(Rows t, String id) => above(t, id, (r) => r['trashed_at'] != null);

/// What the user would lose or see on [e], against the channel [a].
Set<String> harm(Rows a, Rows e) => {
  for (final MapEntry(key: id, value: r) in a.entries)
    if (r['purged'] == 0)
      if (e[id] case final x?) ...[
        if (x['purged'] != 0) 'deleted',
        if (hidden(a, id) && !hidden(e, id)) 'shown',
        if (!inBin(a, id) && inBin(e, id)) 'binned',
      ],
};

/// One random operation, as a user who sees [q] could make it: also moves
/// into the bin or into the folder itself, edits of old versions, and a
/// hidden «Потерянные».
List<KnownOp> step(Random r, SimNet net, Sql q, List<Uint8List> made) {
  T? any<T>(List<T> l) => l.isEmpty ? null : l[r.nextInt(l.length)];
  List<Uint8List> ids(String sql, [List<Object?> args = const []]) => [
    for (final x in q.select(sql, args)) x['id']! as Uint8List,
  ];
  Uint8List fresh() {
    final id = net.id();
    made.add(id);
    return id;
  }

  String name() => 'n${r.nextInt(3)}';
  // Mostly the same few folders, nested at first: their moves meet.
  Uint8List? dir() => r.nextInt(3) > 0
      ? any(made.sublist(0, 3))
      : any<Uint8List?>([
          null,
          ...ids(
            'SELECT node_id AS id FROM nodes WHERE kind = 1 ORDER BY node_id',
          ),
        ]);
  final n = r.nextInt(3) > 0
      ? any(made.sublist(0, 6))!
      : any(ids('SELECT node_id AS id FROM nodes ORDER BY node_id'))!;
  KnownOp on(String type, [Map<String, Object?> f = const {}]) =>
      op('node.$type', {'node_id': n, ...f});
  final roll = r.nextInt(120);
  if (roll < 7) return [folder(fresh(), dir(), name())];
  final current = nodeRow(q, n)?['object_id'] as Uint8List?;
  final versions = ids(
    'SELECT object_id AS id FROM versions WHERE node_id = ? ORDER BY object_id',
    [n],
  );
  if (roll < 16) {
    final box = net.id();
    return [
      containerAdd(net, box),
      for (var i = 0; i < 2; i++)
        ...() {
          final o = net.id();
          return [
            fileIn(net, o, box, off: i * 200),
            fileNode(fresh(), dir(), name(), o),
          ];
        }(),
    ];
  }
  if (roll < 32) return [on('trash')];
  if (roll < 46) return [on('untrash')];
  if (roll < 62) {
    final binned = ids(
      'SELECT node_id AS id FROM nodes WHERE purged = 0 AND trashed_at IS NOT '
      'NULL ORDER BY node_id',
    );
    final over = ids(
      'SELECT node_id AS id FROM nodes WHERE bin_from IS NOT NULL AND '
      '? - bin_from > ? ORDER BY node_id',
      [net.clock, 30 * day],
    );
    return [
      op('node.purge', {
        // Often too early: empty in the channel.
        'node_id': any([...binned, ?any(over)]) ?? n,
        'expired': true,
      }),
    ];
  }
  if (roll < 67) return [on('purge')];
  if (roll < 75) {
    return [
      on('set', {'hidden': r.nextInt(3) > 0}),
    ];
  }
  if (roll < 76) {
    return [
      op('node.set', {'node_id': lostFolderId, 'hidden': true}),
    ];
  }
  if (roll < 93) {
    return [
      on('move', {'parent_id': dir()}),
    ];
  }
  if (roll < 94) {
    return [
      on('rename', {'name': name()}),
    ];
  }
  if (roll < 98 && current != null) {
    final o = net.id();
    return [
      objectAdd(net, o),
      on('version', {
        'object_id': o,
        'base_object_id': any([current, current, ...versions]),
        'modified_at': 1,
      }),
    ];
  }
  if (roll < 101 && versions.isNotEmpty) {
    return [
      on('revert', {'object_id': any(versions)}),
    ];
  }
  if (roll < 106) {
    final c = any(
      q.select(
        'SELECT node_id, object_id FROM conflicts ORDER BY node_id, object_id',
      ),
    );
    if (c == null) return [];
    return [
      op('conflict.resolve', {
        'node_id': c['node_id'],
        if (r.nextBool())
          'keep': c['object_id']
        else
          'split': [
            {'object_id': c['object_id'], 'new_node_id': fresh()},
          ],
      }),
    ];
  }
  if (roll < 107) {
    return [
      op('setting.set', {
        'scope': 'profile',
        'key': 'conflicts',
        'value': any(['ask', 'copy', 'last']),
      }),
    ];
  }
  if (roll < 114) {
    final o = any(
      ids(
        'SELECT object_id AS id FROM objects WHERE type = 1 AND state = 2 '
        'ORDER BY object_id',
      ),
    );
    return [
      if (o != null) op('object.gc', {'object_id': o}),
    ];
  }
  final from = any(
    ids(
      'SELECT object_id AS id FROM objects WHERE type = 7 AND state = 0 AND '
      'repacked = 0 ORDER BY object_id',
    ),
  );
  if (from == null) return [];
  final kept = q.select(
    'SELECT object_id, container_len FROM objects WHERE container = ? AND '
    'state IN (0, 2) ORDER BY object_id',
    [from],
  );
  if (kept.isEmpty) return [];
  final to = net.id();
  return [
    containerAdd(net, to),
    containerRepack(from, to, [
      for (final (i, f) in kept.indexed)
        (f['object_id']! as Uint8List, i * 200, f['container_len']! as int),
    ]),
  ];
}

final keysBin = Uint8List(50);

/// A change of the main key, of which every device learns at once.
Future<void> rotate(SimNet net, SimDevice by, List<SimDevice> all) async {
  final version = net.masters.length + 1;
  net.masters[version] = net.bytes(32);
  await by.run([
    op('keys.rotate', {
      'new_version': version,
      'keys_hash': keysFileHash(crypto, keysBin),
    }),
  ]);
  for (final d in all) {
    d.enterPassword();
    await d.pull();
  }
}

/// One of the records is posted again by somebody without keys.
void repeat(Random r, SimNet net) {
  final records = [
    for (final m in net.messages)
      if (m.text?.startsWith('μj1:') ?? false) m.text,
  ];
  net.post(records[r.nextInt(records.length)]);
}

void main() {
  setUpAll(initCrypto);

  // SYNC-12.2-c: the live is as the purges by the term left it, whatever
  // record is missing; what they deleted is in the bin, and nowhere else.
  test('a record is missing: what the trash term deleted is in the bin again, '
      'the rest is as without that (SYNC-12.2-c)', () async {
    final first = int.parse(Platform.environment['FROM'] ?? '1');
    final runs = int.parse(Platform.environment['RUNS'] ?? '60');
    var back = 0, erased = 0, old = 0;
    for (var seed = first; seed < first + runs; seed++) {
      final r = Random(seed * 7919 + 13);
      final net = SimNet(seed: seed);
      final devices = [for (final n in 'ABCKP'.split('')) SimDevice(net, n)];
      final [a, b, c, kept, plain] = devices;
      final made = <Uint8List>[];
      for (final d in [a, b, c]) {
        await d.run([register(d)]);
      }
      for (var i = 0; i < 6; i++) {
        made.add(net.id());
        final o = net.id();
        await a.run(
          i < 3
              ? [folder(made[i], i == 0 ? null : made[i - 1], 'd$i')]
              : [objectAdd(net, o), fileNode(made[i], made[i - 3], 'f', o)],
        );
      }
      final start = net.messages.length;
      for (var i = 0; i < 50; i++) {
        net.clock += r.nextInt(10) == 0 ? 31 * day : r.nextInt(100);
        await a.pull();
        final ops = step(r, net, a.engine.sql, made);
        if (ops.isNotEmpty) await [a, b, c][r.nextInt(3)].run(ops);
      }
      final lost = start + r.nextInt(net.messages.length - start);
      // The snapshot; what was purged by then and has not come back since.
      final from = r.nextInt(lost + 1);
      var before = <String>{};
      Set<String> tombstones() => {
        for (final MapEntry(:key, :value) in rowsOf(plain.engine.sql).entries)
          if (value['purged'] == 2) key,
      };
      for (final (i, m) in net.messages.toList().indexed) {
        if (i == from) {
          kept.engine.watchForGap(compare: false);
          before = tombstones();
        }
        if (i == lost) continue;
        expect(await kept.engine.ingest(m), isNot(isA<Stopped>()));
        expect(await plain.engine.ingest(m), isNot(isA<Stopped>()));
        before = before.intersection(tombstones());
      }
      kept.engine.keepInBin();
      final k = rowsOf(kept.engine.sql), p = rowsOf(plain.engine.sql);
      expect(k.keys, p.keys);
      int? state(SimDevice d, Map<String, Object?> row) =>
          d.engine.sql.one('SELECT state FROM objects WHERE object_id = ?', [
                row['object_id'],
              ])?['state']
              as int?;
      for (final MapEntry(key: id, value: row) in p.entries) {
        final now = k[id]!;
        if (row['purged'] != 2 || before.contains(id)) {
          if (row['purged'] == 2) old++;
          expect(now, row, reason: '$seed $id');
        } else {
          back++;
          expect(now['purged'], 0, reason: '$seed $id');
          expect(inBin(k, id), isTrue, reason: '$seed $id');
          expect(hidden(k, id) || row['hidden'] == 0, isTrue);
          expect(state(kept, now), isNot(anyOf(2, 3)), reason: '$seed $id');
          if (state(plain, row) == 3) erased++;
        }
      }
      for (final d in devices) {
        d.dispose();
      }
    }
    expect(back, greaterThan(runs < 60 ? -1 : 0));
    expect(erased, greaterThan(runs < 60 ? -1 : 0));
    expect(old, greaterThan(runs < 60 ? -1 : 0));
  }, timeout: Timeout.none);

  final from = int.parse(Platform.environment['FROM'] ?? '121');
  final runs = int.parse(Platform.environment['RUNS'] ?? '60');

  test('the state restored without the map is the one of the channel '
      '(SYNC-12.2-b, SYNC-12.2-d)', () async {
    final met = <String, int>{};
    final wrong = <String>[];
    var moves = 0;
    for (var seed = from; seed < from + runs; seed++) {
      final r = Random(seed * 7919 + 13);
      final net = SimNet(seed: seed);
      final devices = [for (final n in 'ABC'.split('')) SimDevice(net, n)];
      final a = devices.first;
      final moved = SimNet(seed: seed + 1, movedFrom: net);
      final mirror = SimMirror(net, a, account: seed.isOdd, copies: moved);
      final snapshotAt = r.nextBool() ? r.nextInt(50) : -1;
      final made = <Uint8List>[];
      // Reads along as from an emergency map without dates.
      final guess = SimDevice(net, 'G')..engine.rewindForEmergency();
      final guessed = <String>{};
      try {
        for (final d in devices) {
          await d.run([register(d)]);
        }
        for (var i = 0; i < 3; i++) {
          made.add(net.id());
          await a.run([folder(made[i], i == 0 ? null : made[i - 1], 'd$i')]);
        }
        for (var i = 0; i < 3; i++) {
          made.add(net.id());
          final o = net.id();
          await a.run([
            objectAdd(net, o),
            fileNode(made.last, made[i], 'f', o),
          ]);
        }
        for (var i = 0; i < 50; i++) {
          net.clock += r.nextInt(10) == 0 ? 31 * day : r.nextInt(100);
          await a.pull();
          if (i == snapshotAt) await a.snapshots.publish();
          if (r.nextInt(12) == 0) await mirror.copy();
          if (r.nextInt(25) == 0) {
            await rotate(net, a, [...devices, guess]);
          }
          if (r.nextInt(12) == 0) repeat(r, net);
          final ops = [
            for (var k = r.nextInt(5) == 0 ? 3 : 1; k > 0; k--)
              ...step(r, net, a.engine.sql, made),
          ];
          if (ops.isEmpty) continue;
          await devices[r.nextInt(3)].run(ops);
          await a.pull();
          await guess.pull();
          guessed.addAll(harm(rowsOf(a.engine.sql), rowsOf(guess.engine.sql)));
        }
        await mirror.copy();
        await mirror.loseMap();
        final (e, exact, view) = await mirror.restoreView();
        void compare(String what, SimDevice a, SimDevice e, RestoredState r) {
          final found = harm(rowsOf(a.engine.sql), rowsOf(e.engine.sql));
          if (hexOf(e.hash) != hexOf(a.hash) ||
              r.approximate ||
              r.mayBeOlder ||
              found.isNotEmpty) {
            wrong.add(
              '$seed $what: $found approximate=${r.approximate} '
              'missing=${r.recordsMissing}',
            );
          }
        }

        compare('first', a, e, exact);
        if (seed % 3 == 0) {
          moved.masters.addAll(net.masters);
          moved.clock = net.clock;
          await ChannelSwitch(
            engine: e.engine,
            view: view,
            sqlite: sqlite3,
            newChannel: moved,
            newChannelRef: moved.chatId,
            keysBin: keysBin,
            fromMirrorChannel: mirror.account,
            oldAdminRemoved: true,
          ).run();
          final there = SimDevice(moved, 'E', id: e.deviceId, database: e.db)
            ..enterPassword();
          there.lastId = there.engine.appliedUpto;
          final again = SimMirror(moved, there, account: r.nextBool());
          try {
            await there.run([register(there)]);
            for (var i = 0; i < 15; i++) {
              moved.clock += r.nextInt(5) == 0 ? 31 * day : r.nextInt(100);
              if (r.nextInt(5) == 0) await again.copy();
              if (r.nextInt(12) == 0) await rotate(moved, there, [there]);
              if (r.nextInt(5) == 0) repeat(r, moved);
              final ops = step(r, moved, there.engine.sql, made);
              if (ops.isNotEmpty) await there.run(ops);
            }
            await again.copy();
            await again.loseMap();
            final (g, second) = await again.restore();
            compare('moved', there, g, second);
            expect(g.engine.channelEpoch, 1);
            g.dispose();
            moves++;
          } finally {
            there.engine.dispose();
            there.ring.dispose();
          }
        }
        e.dispose();
        for (final h in guessed) {
          met[h] = (met[h] ?? 0) + 1;
        }
      } finally {
        for (final d in [...devices, guess]) {
          d.dispose();
        }
      }
    }
    printOnFailure('without the dates: $met');
    // ignore: avoid_print
    if (runs > 60) print('$from+$runs, without the dates: $met');
    expect(wrong, isEmpty);
    expect(moves, runs < 3 ? anything : greaterThan(0));
    // Known of the default range only: a short other one may meet less.
    if (from == 121 && runs >= 60) {
      expect(met.keys, containsAll(['deleted', 'shown', 'binned']));
    }
  }, timeout: Timeout.none);
}
