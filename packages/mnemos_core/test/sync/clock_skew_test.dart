// Device clocks never decide what is newer (SYNC-1, SYNC-5.7-a, 5.3;
// Tele2Drive check of 20.12.2026, item 2.1). In the other SimNet tests every
// clock is 0, so a rule that started comparing the record's `at` or the
// user's `modified_at` would go unnoticed. Here the same history runs with
// honest clocks and with clocks years off (past and future), and with
// `modified_at` against the channel order: the outcome must be the same.
import 'dart:typed_data';

import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

const _year = 365 * 86400 * 1000;

void main() {
  setUpAll(initCrypto);

  for (final mode in ['last', 'ask', 'copy']) {
    test('SYNC-5.7-a, SYNC-5.7-d: clocks years off and modified_at against the '
        'channel order change nothing (conflicts: $mode)', () async {
      final honest = await _history(mode, skew: const [0, 0, 0]);
      final skewed = await _history(
        mode,
        skew: const [5 * _year, -7 * _year, 3 * _year],
      );
      expect(skewed.hash, honest.hash);
      expect(skewed.rows, honest.rows);
      // The later edit in the channel is B's, with the older clock and the
      // smaller modified_at.
      if (mode == 'last') {
        expect(skewed.current, skewed.oB);
        expect(skewed.name, 'b.txt');
      }
      if (mode == 'ask') expect(skewed.conflicts, 1);
      if (mode == 'copy') expect(skewed.copies, 1);
    });
  }
}

final class _Outcome {
  _Outcome(
    this.hash,
    this.rows,
    this.oB,
    this.current,
    this.name,
    this.conflicts,
    this.copies,
  );
  final Uint8List hash;
  final List<Map<String, Object?>> rows;
  final Uint8List oB;
  final Uint8List? current;
  final String name;
  final int conflicts;
  final int copies;
}

/// A, B and C share a file; A and B edit and rename it at the same time
/// (same base). A's clock and modified_at are far in the future, B's far
/// in the past; B's record lands later in the channel. C only reads.
Future<_Outcome> _history(String mode, {required List<int> skew}) async {
  final net = SimNet(seed: 11);
  // The "true" time follows the channel; each device adds its skew.
  int clock(int i) => net.clock * 1000 + skew[i];
  final a = SimDevice(net, 'A', nowMs: () => clock(0));
  final b = SimDevice(net, 'B', nowMs: () => clock(1));
  final c = SimDevice(net, 'C', nowMs: () => clock(2));
  try {
    for (final d in [a, b, c]) {
      d.enqueue([register(d)]);
      await d.settle();
    }
    final f = net.id(), o1 = net.id(), oA = net.id(), oB = net.id();
    await a.run([
      op('setting.set', {
        'scope': 'profile',
        'key': 'conflicts',
        'value': mode,
      }),
      objectAdd(net, o1),
      fileNode(f, null, 'doc.txt', o1),
    ]);
    await b.pull();
    net.clock += 60;
    // Both edit from the same base before seeing each other.
    b.enqueue([
      objectAdd(net, oB),
      op('node.version', {
        'node_id': f,
        'object_id': oB,
        'base_object_id': o1,
        'modified_at': 1, // the oldest possible mtime
      }),
      op('node.rename', {'node_id': f, 'name': 'b.txt'}),
    ]);
    await a.run([
      objectAdd(net, oA),
      op('node.version', {
        'node_id': f,
        'object_id': oA,
        'base_object_id': o1,
        'modified_at': 4102444800000, // 2100
      }),
      op('node.rename', {'node_id': f, 'name': 'a.txt'}),
    ]);
    net.clock += 60;
    await b.settle();
    for (final d in [a, b, c]) {
      await d.settle();
    }
    expect(b.hash, a.hash);
    expect(c.hash, a.hash);
    final sql = c.engine.sql;
    final rows = [
      for (final r in sql.select(
        'SELECT node_id, name, object_id, modified_at, conflict_of '
        'FROM nodes ORDER BY node_id',
      ))
        {for (final k in r.keys) k: r[k]},
      for (final r in sql.select(
        'SELECT node_id, object_id, detected_at FROM conflicts ORDER BY 1, 2',
      ))
        {for (final k in r.keys) k: r[k]},
    ];
    final node = sql.one(
      'SELECT name, object_id FROM nodes WHERE node_id = ?',
      [f],
    )!;
    return _Outcome(
      c.hash,
      rows,
      oB,
      node['object_id'] as Uint8List?,
      node['name']! as String,
      sql.select('SELECT 1 FROM conflicts').length,
      sql.select('SELECT 1 FROM nodes WHERE conflict_of = ?', [f]).length,
    );
  } finally {
    for (final d in [a, b, c]) {
      d.dispose();
    }
  }
}
