// SYNC-12.2-b, SYNC-12.2-d: random histories, a mirror whose map is lost.
// With the dates the restored state is the one of the channel, to the hash:
// there is no list of accepted differences. Without them the same model must
// meet the known harm, or it would prove nothing. More histories:
// FROM=1 RUNS=1000 dart test test/mirror/lost_map_model_test.dart
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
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

void main() {
  setUpAll(initCrypto);
  final from = int.parse(Platform.environment['FROM'] ?? '251');
  final runs = int.parse(Platform.environment['RUNS'] ?? '60');

  test('the state restored without the map is the one of the channel '
      '(SYNC-12.2-b, SYNC-12.2-d)', () async {
    final met = <String, int>{};
    final wrong = <String>[];
    for (var seed = from; seed < from + runs; seed++) {
      final r = Random(seed * 7919 + 13);
      final net = SimNet(seed: seed);
      final devices = [for (final n in 'ABC'.split('')) SimDevice(net, n)];
      final a = devices.first;
      final mirror = SimMirror(net, a, account: seed.isOdd);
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
        final (e, exact) = await mirror.restore();
        final there = rowsOf(a.engine.sql);
        final found = harm(there, rowsOf(e.engine.sql));
        if (hexOf(e.hash) != hexOf(a.hash) ||
            exact.approximate ||
            exact.mayBeOlder ||
            found.isNotEmpty) {
          wrong.add(
            '$seed: $found approximate=${exact.approximate} '
            'missing=${exact.recordsMissing}',
          );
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
    // Known of the default range only: a short other one may meet less.
    if (from == 251 && runs >= 60) {
      expect(met.keys, containsAll(['deleted', 'shown', 'binned']));
    }
  }, timeout: Timeout.none);
}
