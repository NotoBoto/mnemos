// Convergence with containers (plan/STAGE_02.md, containers branch): 2–4
// devices upload containers (registration in one or two records), delete
// and bring back files, collect files and containers, repack containers
// (often at the same time on two devices, or racing an `object.gc`),
// re-encrypt files into new containers (CRYPTO-4.5-g, SYNC-4.5-c; also a
// whole container as the rotator queues it: groups of one or two records),
// with a key rotation in some runs and random offline periods. After
// everyone syncs:
//   - all state_hash are equal, nobody is read-only (SYNC-6.6-a);
//   - a container with a file in state 0 or 2 is live (state 0), and no
//     collected container (state 3) holds one (SYNC-7.1-r, SYNC-7.2-d,
//     INVARIANTS.md rules 16 and 20);
//   - a container without such files is not live (SYNC-7.1-r);
//   - every place of a file fits its container (SYNC-4.5-b, SYNC-7.3-d).
//
// MNEMOS_CONTAINERS_RUNS sets the number of seeds (default 200; the stage
// criterion is 1000), MNEMOS_CONTAINERS_FROM the first seed,
// MNEMOS_CONTAINERS_SEED runs one seed.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

int _repacks = 0, _emptyRepacks = 0, _containerGcs = 0, _markedNew = 0;
int _rotations = 0, _splitRotations = 0;
int _takenNew = 0, _marked = 0, _revived = 0;

void main() {
  setUpAll(initCrypto);

  final env = Platform.environment;
  final one = int.tryParse(env['MNEMOS_CONTAINERS_SEED'] ?? '');
  final runs = int.tryParse(env['MNEMOS_CONTAINERS_RUNS'] ?? '') ?? 200;
  final from = int.tryParse(env['MNEMOS_CONTAINERS_FROM'] ?? '') ?? 1;
  final seeds = one != null
      ? [one]
      : [for (var s = from; s < from + runs; s++) s];

  test(
    'random histories with containers converge (${seeds.length} seeds)',
    () async {
      for (final seed in seeds) {
        try {
          await _run(seed);
        } catch (e) {
          // ignore: avoid_print
          print(
            'containers convergence failed for seed $seed '
            '(rerun: MNEMOS_CONTAINERS_SEED=$seed)',
          );
          rethrow;
        }
      }
      if (seeds.length >= 50) {
        expect(_repacks, greaterThan(0));
        expect(_emptyRepacks, greaterThan(0), reason: 'races were reached');
        expect(_containerGcs, greaterThan(0));
        expect(_rotations, greaterThan(0));
        expect(_splitRotations, greaterThan(0));
        expect(_takenNew, greaterThan(0));
        expect(_markedNew, greaterThan(0));
        expect(_marked, greaterThan(0));
        expect(_revived, greaterThan(0));
      }
    },
    timeout: Timeout(Duration(seconds: max(300, seeds.length * 3))),
  );
}

int _off(int i) => 104 + 200 * i;

Future<void> _run(int seed) async {
  final net = SimNet(seed: seed);
  final rnd = Random(seed);
  final devices = [
    for (var i = 0; i < 2 + rnd.nextInt(3); i++) SimDevice(net, 'D$i'),
  ];
  final online = {for (final d in devices) d: true};
  final lateIds = <String>{}; // files registered late
  final contested = <Uint8List, SimDevice>{}; // `new` and its repacker
  try {
    for (final d in devices) {
      await d.run([register(d)]);
    }
    for (final d in devices) {
      await d.pull();
    }
    final rotateAt = rnd.nextBool() ? 10 + rnd.nextInt(30) : -1;
    final steps = 40 + rnd.nextInt(40);
    for (var step = 0; step < steps; step++) {
      final d = devices[rnd.nextInt(devices.length)];
      final sql = d.engine.sql;
      if (step == rotateAt) {
        for (final x in devices) {
          await x.settle();
        }
        net.masters[2] = net.bytes(32);
        await d.run([
          op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
        ]);
        for (final x in devices) {
          await x.pull();
          x.enterPassword();
        }
        continue;
      }
      List<Map<String, Object?>> rows(String where, [List<Object?>? a]) => [
        for (final r in sql.select(
          'SELECT * FROM objects WHERE $where',
          a ?? [],
        ))
          Map.of(r),
      ];
      switch (rnd.nextInt(12)) {
        case 0 || 1:
          // Upload: a container and its files, in one or two records.
          final n = 2 + rnd.nextInt(3);
          final box = net.id();
          final files = [for (var i = 0; i < n; i++) net.id()];
          final ops = [
            for (var i = 0; i < n; i++) ...[
              fileIn(net, files[i], box, off: _off(i)),
              fileNode(net.id(), null, 'f${hexOf(files[i])}', files[i]),
            ],
          ];
          final split = rnd.nextBool()
              ? 2 * (1 + rnd.nextInt(n - 1))
              : ops.length;
          d.enqueue([
            containerAdd(net, box, size: _off(n)),
            ...ops.sublist(0, split),
          ]);
          if (split < ops.length) d.enqueue(ops.sublist(split));
        case 2:
          // Delete a file for good (or put it in the trash).
          final nodes = sql.select(
            'SELECT n.node_id FROM nodes n JOIN objects o ON o.object_id = '
            'n.object_id WHERE n.purged = 0 AND o.container IS NOT NULL',
          );
          if (nodes.isEmpty) break;
          final node = nodes[rnd.nextInt(nodes.length)]['node_id'];
          d.enqueue([
            op(rnd.nextInt(4) == 0 ? 'node.trash' : 'node.purge', {
              'node_id': node,
            }),
          ]);
        case 3 || 4:
          // Collect an unreferenced file or container (the sender's 30 days
          // and device.seen are not apply's business).
          final dead = rows('state = 2 AND type IN (1, 7)');
          if (dead.isEmpty) break;
          d.enqueue([
            op('object.gc', {
              'object_id': dead[rnd.nextInt(dead.length)]['object_id'],
            }),
          ]);
        case 5 || 6:
          // Repack a live container from this device's (maybe stale) view.
          final live = rows('state = 0 AND type = 7');
          if (live.isEmpty) break;
          final old = live[rnd.nextInt(live.length)]['object_id']! as Uint8List;
          final keep = rows('container = ? AND state IN (0, 2)', [old]);
          if (keep.isEmpty) break;
          if (rnd.nextInt(5) == 0 && keep.length > 1) keep.removeLast();
          final to = net.id();
          final add = containerAdd(net, to, size: _off(keep.length));
          if (rnd.nextInt(4) == 0) {
            // Another device registers `new` too (SYNC-6.5-b): when it is
            // first in the channel, the repack is empty (SYNC-7.3-d).
            final other = devices[(devices.indexOf(d) + 1) % devices.length];
            other.enqueue([add]);
            contested[to] = d;
          }
          d.enqueue([
            add,
            containerRepack(old, to, [
              for (var i = 0; i < keep.length; i++)
                (keep[i]['object_id']! as Uint8List, _off(i), 200),
            ]),
          ]);
          _repacks++;
        case 7:
          // Re-encrypt files of a container into a new one (CRYPTO-4.5-g).
          final files = rows('state = 0 AND container IS NOT NULL');
          if (files.isEmpty) break;
          if (rnd.nextBool()) {
            // As the rotator does it: every live file of one container
            // (from this device's maybe stale view), queued as groups that
            // are sealed alone, one or two records (SYNC-4.5-c, SYNC-4.5-h).
            final old = files[rnd.nextInt(files.length)]['container'];
            final unit = rows('state = 0 AND container = ?', [old]);
            final to = net.id();
            final moves = [
              for (var i = 0; i < unit.length; i++)
                op('object.reencrypt', {
                  'old_object_id': unit[i]['object_id'],
                  'new_object_id': net.id(),
                  'fk': net.bytes(32),
                  'parts': <Object?>[],
                  'in': {'o': to, 'off': _off(i), 'len': 200},
                }),
            ];
            final cut = unit.length > 1 && rnd.nextBool()
                ? 1 + rnd.nextInt(unit.length - 1)
                : unit.length;
            d.engine.enqueueRegistration(
              containerId: to,
              msgDate: 0,
              records: [
                [
                  containerAdd(net, to, size: _off(unit.length)),
                  ...moves.sublist(0, cut),
                ],
                if (cut < moves.length) moves.sublist(cut),
              ],
              nowMs: 0,
              sentLocal: 0,
            );
            _rotations++;
            if (cut < moves.length) _splitRotations++;
            break;
          }
          final pick = files
              .take(1 + rnd.nextInt(min(3, files.length)))
              .toList();
          final to = net.id();
          d.enqueue([
            containerAdd(net, to, size: _off(pick.length)),
            for (var i = 0; i < pick.length; i++)
              op('object.reencrypt', {
                'old_object_id': pick[i]['object_id'],
                'new_object_id': net.id(),
                'fk': net.bytes(32),
                'parts': <Object?>[],
                'in': {'o': to, 'off': _off(i), 'len': 200},
              }),
          ]);
        case 8:
          // A new reference to a file waiting for GC brings it back.
          final waiting = rows('state = 2 AND type = 1');
          if (waiting.isEmpty) break;
          final f =
              waiting[rnd.nextInt(waiting.length)]['object_id']! as Uint8List;
          d.enqueue([fileNode(net.id(), null, 'back ${hexOf(f)}', f)]);
        case 9 || 10:
          // A late file in a container whose files a repack may have moved.
          final boxes = rows('type = 7 AND (state = 0 OR repacked = 1)');
          if (boxes.isEmpty) break;
          final moved = [
            for (final r in boxes)
              if (r['repacked'] == 1) r,
          ];
          final from = moved.isEmpty ? boxes : moved;
          final box = from[rnd.nextInt(from.length)]['object_id']! as Uint8List;
          final late = net.id();
          lateIds.add(hexOf(late));
          d.enqueue([
            fileIn(net, late, box, off: _off(0)),
            fileNode(net.id(), null, 'late ${hexOf(late)}', late),
          ]);
        default:
          online[d] = !online[d]!;
      }
      for (final x in devices) {
        if (!online[x]!) continue;
        if (rnd.nextInt(3) == 0) {
          await x.settle();
        } else {
          await x.pull();
          x.push();
        }
      }
    }
    for (var round = 0; round < 3; round++) {
      for (final d in devices) {
        await d.settle();
      }
    }
    final h = hexOf(devices.first.hash);
    for (final d in devices) {
      expect(d.engine.readOnly, isFalse, reason: 'seed $seed: ${d.name}');
      expect(hexOf(d.hash), h, reason: 'seed $seed: ${d.name} differs');
    }
    final sql = devices.first.engine.sql;
    for (final box in sql.select('SELECT * FROM objects WHERE type = 7')) {
      final id = box['object_id']! as Uint8List;
      final held = sql.exists(
        'SELECT 1 FROM objects WHERE container = ? AND state IN (0, 2)',
        [id],
      );
      final state = box['state']! as int;
      expect(state == 0, held, reason: 'seed $seed: container ${hexOf(id)}');
      if (state == 3) _containerGcs++;
      if (box['repacked'] == 1) {
        _marked++;
        if (state == 0) _revived++;
      }
      for (final f in sql.select(
        'SELECT container_off, container_len FROM objects WHERE container = ?',
        [id],
      )) {
        expect(
          (f['container_off']! as int) + (f['container_len']! as int),
          lessThanOrEqualTo(box['size']! as int),
        );
      }
    }
    // SYNC-7.3-d: a repack into a container that another device registered
    // first moved nothing.
    for (final MapEntry(key: to, value: d) in contested.entries) {
      final row = objectRow(sql, to);
      if (hexOf(row['created_by']! as Uint8List) == hexOf(d.deviceId)) continue;
      _takenNew++;
      // Only late files; the repack moved none.
      if (row['repacked'] == 1) _markedNew++;
      expect(
        sql
            .select('SELECT object_id FROM objects WHERE container = ?', [to])
            .every(
              (f) => lateIds.contains(hexOf(f['object_id']! as Uint8List)),
            ),
        isTrue,
        reason: 'seed $seed: files moved into a container registered earlier',
      );
    }
    expect(
      sql.exists('SELECT 1 FROM objects WHERE repacked = 1 AND type != 7'),
      isFalse,
    );
    // A container no file ever lay in: an empty repack (or re-encryption).
    _emptyRepacks += sql
        .select(
          'SELECT 1 FROM objects b WHERE b.type = 7 AND NOT EXISTS '
          '(SELECT 1 FROM objects f WHERE f.container = b.object_id)',
        )
        .length;
  } finally {
    for (final d in devices) {
      d.dispose();
    }
  }
}
