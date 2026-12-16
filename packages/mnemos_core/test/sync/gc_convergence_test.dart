// Convergence with the stage-2c maintenance (INDEX_SYNC_SPEC.md 7, 10):
// random uploads, trash, purge, references from offline devices, clock
// jumps beyond the GC term, GC with part deletion, integrity checks on
// single devices, snapshots and joins. After everything is synchronised:
// equal state_hash everywhere, and no part of a referenced object is
// missing from the channel (INVARIANTS rule 16). The failing seed is
// printed. Covers SYNC-7.2-a, SYNC-7.2-c and SYNC-10-a together.
//
// MNEMOS_GC_RUNS sets the number of seeds (default 40), MNEMOS_GC_FROM the
// first seed (default 1; used by .github/workflows/convergence.yml to split
// long runs between jobs), MNEMOS_GC_SEED runs one seed.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

const day = 24 * 3600;

Future<int> runSeed(int seed) async {
  final net = SimNet(seed: seed);
  final rnd = Random(seed);
  final devs = [for (var i = 0; i < 3; i++) SimDevice(net, 'D$i')];
  try {
    for (final d in devs) {
      await d.run([register(d)]);
    }
    final offline = <SimDevice>{};
    final files = <Uint8List>[];
    Maintenance m(SimDevice d) => Maintenance(engine: d.engine, channel: net);
    for (var step = 0; step < 40; step++) {
      final d = devs[rnd.nextInt(devs.length)];
      if (rnd.nextInt(6) == 0) {
        offline.contains(d) ? offline.remove(d) : offline.add(d);
      }
      final online = !offline.contains(d);
      if (online) await d.pull();
      final live = [
        for (final r in d.engine.sql.select(
          'SELECT node_id, object_id FROM nodes WHERE kind = 2 AND purged = 0',
        ))
          r,
      ];
      switch (rnd.nextInt(8)) {
        case 0 || 1:
          final (n, _) = await d.uploadFile(
            'f$step',
            patternBytes(200 + rnd.nextInt(3000), step),
          );
          files.add(n);
        case 2 when live.isNotEmpty:
          d.enqueue([
            op('node.purge', {
              'node_id': live[rnd.nextInt(live.length)]['node_id'],
            }),
          ]);
        case 3 when live.isNotEmpty:
          // A copy referencing an existing object (possibly made offline).
          final r = live[rnd.nextInt(live.length)];
          d.enqueue([
            fileNode(net.id(), null, 'copy$step', r['object_id']! as Uint8List),
          ]);
        case 4:
          net.clock += rnd.nextInt(20) * day;
        case 5 when online:
          m(d).noteFreshMessage(date: net.clock, nowSeconds: net.clock);
          await m(d).run(net.clock, forceSeen: true);
        case 6 when online:
          await IntegrityChecker(
            engine: d.engine,
            channel: net,
          ).checkParts(nowSeconds: net.clock);
        case 7 when online && d.engine.snapshotAllowed:
          await d.snapshots.publish();
        default:
          break;
      }
      if (online) {
        await d.settle();
        await m(d).runDeletions();
      }
    }
    // GC phase while the offline devices are still away (it must wait for
    // them), then with everyone back.
    Future<void> gcPhase(Iterable<SimDevice> ds) async {
      net.clock += 31 * day;
      for (var round = 0; round < 3; round++) {
        for (final d in ds) {
          await d.settle();
          m(d).noteFreshMessage(date: net.clock, nowSeconds: net.clock);
          await m(d).run(net.clock, forceSeen: true);
          await d.settle();
          await m(d).runDeletions();
        }
      }
    }

    await gcPhase(devs.where((d) => !offline.contains(d)));
    await gcPhase(devs);
    // Everyone synchronises.
    for (var round = 0; round < 3; round++) {
      for (final d in devs) {
        await d.settle();
        await m(d).runDeletions();
      }
    }
    final h = hexOf(devs.first.hash);
    for (final d in devs) {
      expect(hexOf(d.hash), h, reason: 'seed $seed: ${d.name} differs');
      expect(d.engine.readOnly, isFalse, reason: 'seed $seed');
    }
    // INVARIANTS rule 16: referenced objects keep all their parts.
    final sql = devs.first.engine.sql;
    for (final r in sql.select(
      'SELECT o.object_id, o.state, o.part_msg_ids FROM objects o '
      'WHERE o.type = 1 AND o.state IN (0, 2)',
    )) {
      for (final id in cborDecode(r['part_msg_ids']! as Uint8List)! as List) {
        expect(net.byId(id as int), isNotNull, reason: 'seed $seed: part lost');
      }
    }
    final collected =
        sql.one('SELECT count(*) AS n FROM objects WHERE state = 3')!['n']!
            as int;
    // A device joining now agrees too.
    final j = SimDevice(net, 'J');
    try {
      await j.join();
      expect(hexOf(j.hash), h, reason: 'seed $seed: join differs');
    } finally {
      j.dispose();
    }
    return collected;
  } finally {
    for (final d in devs) {
      d.dispose();
    }
  }
}

void main() {
  setUpAll(initCrypto);

  final one = int.tryParse(Platform.environment['MNEMOS_GC_SEED'] ?? '');
  final runs = int.tryParse(Platform.environment['MNEMOS_GC_RUNS'] ?? '') ?? 40;
  final from = int.tryParse(Platform.environment['MNEMOS_GC_FROM'] ?? '') ?? 1;
  final seeds = one != null
      ? [one]
      : [for (var s = from; s < from + runs; s++) s];

  test('GC, integrity marks and snapshots converge (${seeds.length} seeds'
      '${seeds.isEmpty ? '' : ', ${seeds.first}..${seeds.last}'})', () async {
    var collected = 0;
    for (final seed in seeds) {
      collected += await runSeed(seed);
    }
    // The runs do reach the GC (otherwise they prove little). A single
    // seed or a short range may legitimately collect nothing.
    if (seeds.length >= 40) expect(collected, greaterThan(5));
  }, timeout: Timeout(Duration(seconds: max(300, seeds.length * 8))));
}
