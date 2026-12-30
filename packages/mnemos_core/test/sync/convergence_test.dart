// Convergence (plan/STAGE_02.md, session 2b): 2–10 simulated devices do
// random operations (mirror ones included, 12.1) with random offline periods (also longer than the GC
// delay), failed sends and duplicates, a key rotation while some are offline
// (SYNC-4.1-e, CRYPTO-4.5-f) and, in some runs, a record from a newer
// version (SYNC-4.2-u). After everyone syncs:
//   - all state_hash are equal (SYNC-6.6-a);
//   - no cycles, no node outside the tree, names unique (5.2, 5.3, 5.6);
//   - no referenced file is deleted (state 3) (SYNC-7.2-a);
//   - every queued own operation was applied (nothing lost).
//
// MNEMOS_CONVERGENCE_RUNS sets the number of seeds (default 150; the stage
// criterion is 1000: `MNEMOS_CONVERGENCE_RUNS=1000 dart test …`).
// MNEMOS_CONVERGENCE_FROM sets the first seed (default 1), so that the
// 1000 seeds can be split between parallel jobs (.github/workflows/
// convergence.yml). MNEMOS_CONVERGENCE_SEED runs one seed. A failing seed is
// printed.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

const day = 86400;

void main() {
  setUpAll(initCrypto);

  final one = int.tryParse(
    Platform.environment['MNEMOS_CONVERGENCE_SEED'] ?? '',
  );
  final runs =
      int.tryParse(Platform.environment['MNEMOS_CONVERGENCE_RUNS'] ?? '') ??
      150;
  final from =
      int.tryParse(Platform.environment['MNEMOS_CONVERGENCE_FROM'] ?? '') ?? 1;
  final seeds = one != null
      ? [one]
      : [for (var s = from; s < from + runs; s++) s];

  test('random multi-device histories converge (${seeds.length} seeds'
      '${seeds.isEmpty ? '' : ', ${seeds.first}..${seeds.last}'})', () async {
    for (final seed in seeds) {
      try {
        await _run(seed);
      } catch (e) {
        // ignore: avoid_print
        print(
          'convergence failed for seed $seed '
          '(rerun: MNEMOS_CONVERGENCE_SEED=$seed)',
        );
        rethrow;
      }
    }
    if (seeds.length >= 20) {
      expect(_sharesPublished, greaterThan(0), reason: 'SYNC-5.3-s reached');
    }
  }, timeout: const Timeout(Duration(minutes: 60)));
}

/// Shares whose manifest change applied under a claimed revision, over all
/// seeds: the generator must reach SYNC-5.3-s, not only its empty cases.
var _sharesPublished = 0;

final class _Sim {
  _Sim(this.seed) : net = SimNet(seed: seed), r = Random(seed * 7919);

  final int seed;
  final SimNet net;
  final Random r;
  final List<SimDevice> devices = [];
  final Set<int> offline = {};

  /// Node ids whose creation was queued, per device (for its next ops).
  final Map<int, List<Uint8List>> made = {};

  /// Every node.create / object.add queued (to check nothing was lost).
  final List<Uint8List> createdNodes = [];
  bool newerVersionPosted = false;
  int racedRecords = 0;

  T pick<T>(List<T> xs) => xs[r.nextInt(xs.length)];
  bool chance(double p) => r.nextDouble() < p;
}

Future<void> _run(int seed) async {
  final s = _Sim(seed);
  final n = 2 + s.r.nextInt(9);
  for (var i = 0; i < n; i++) {
    final d = SimDevice(s.net, 'D$i');
    s.devices.add(d);
    s.made[i] = [];
    d.enqueue([register(d)]);
  }
  try {
    for (final d in s.devices) {
      await d.settle();
    }
    final steps = 150 + s.r.nextInt(250);
    final rotateAt = s.chance(0.35) ? s.r.nextInt(steps) : -1;
    final newerAt = s.chance(0.08) ? steps - 1 - s.r.nextInt(10) : -1;
    for (var step = 0; step < steps; step++) {
      if (step == rotateAt) await _rotate(s);
      if (step == newerAt) _postNewerVersion(s);
      await _step(s);
    }
    await _finish(s);
    _check(s);
  } finally {
    for (final d in s.devices) {
      d.dispose();
    }
  }
}

Future<void> _step(_Sim s) async {
  final i = s.r.nextInt(s.devices.length);
  final d = s.devices[i];
  // Time passes: seconds usually, sometimes days (GC delays, SYNC-7.2-a).
  s.net.clock += s.chance(0.08) ? s.r.nextInt(15) * day : s.r.nextInt(30);

  if (s.offline.contains(i)) {
    if (s.chance(0.15)) s.offline.remove(i);
    // Offline devices still queue own operations.
    if (s.chance(0.5)) _queueRandomOps(s, i);
    return;
  }
  final roll = s.r.nextDouble();
  if (roll < 0.04) {
    s.offline.add(i);
  } else if (roll < 0.45) {
    _queueRandomOps(s, i);
    if (s.chance(0.5)) await _pullPush(s, d);
  } else {
    await _pullPush(s, d);
  }
}

Future<void> _pullPush(_Sim s, SimDevice d) async {
  await d.pull();
  if (d.engine.needsPassword && s.chance(0.7)) {
    d.enterPassword();
    await d.pull();
  }
  final mode = s.r.nextDouble();
  if (mode < 0.05) {
    d.push(lost: true);
  } else if (mode < 0.09) {
    d.push(lostAfterPost: true);
  } else {
    d.push();
  }
  if (s.chance(0.6)) await d.pull();
  if (s.chance(0.4)) _maybeGc(s, d);
  if (s.chance(0.3) && d.caughtUp) {
    d.enqueue([
      op('device.seen', {'upto_msg': d.engine.appliedUpto}),
    ]);
  }
}

/// SYNC-7.2-a as a sender: only objects in state 2 for 30 days whose
/// unref message every active device has read past.
void _maybeGc(_Sim s, SimDevice d) {
  final sql = d.engine.sql;
  for (final o in sql.select(
    'SELECT object_id, unref_since_msg FROM objects WHERE state = 2',
  )) {
    final unref = o['unref_since_msg']! as int;
    final at = s.net.messages.where((m) => m.id == unref).firstOrNull?.date;
    if (at == null || at + 30 * day > s.net.clock) continue;
    final waiting = sql.exists(
      'SELECT 1 FROM devices WHERE retired = 0 AND (last_seen_msg IS NULL OR '
      'last_seen_msg <= ?)',
      [unref],
    );
    if (waiting) continue;
    d.enqueue([
      op('object.gc', {'object_id': o['object_id']}),
    ]);
  }
}

void _queueRandomOps(_Sim s, int i) {
  final d = s.devices[i];
  final sql = d.engine.sql;
  final nodes = [
    for (final r in sql.select(
      'SELECT node_id, kind, object_id, purged FROM nodes ORDER BY node_id',
    ))
      r,
  ];
  final folders = [
    for (final r in nodes)
      if (r['kind'] == 1) r['node_id']! as Uint8List,
    ...s.made[i]!,
  ];
  final files = [
    for (final r in nodes)
      if (r['kind'] == 2) r,
  ];
  Uint8List? anyFolder() =>
      folders.isEmpty || s.chance(0.3) ? null : s.pick(folders);
  final ops = <KnownOp>[];
  final count = 1 + s.r.nextInt(3);
  for (var k = 0; k < count; k++) {
    final choice = s.r.nextInt(100);
    if (choice < 18 || nodes.isEmpty) {
      final id = s.net.id();
      ops.add(folder(id, anyFolder(), _name(s)));
      s.made[i]!.add(id);
      s.createdNodes.add(id);
    } else if (choice < 36) {
      final id = s.net.id();
      final live = sql.select(
        'SELECT object_id FROM objects WHERE type = 1 AND state = 0',
      );
      if (live.isNotEmpty && s.chance(0.3)) {
        // Dedup: reference a live object (SYNC-4.3-b).
        ops.add(
          fileNode(
            id,
            anyFolder(),
            _name(s, file: true),
            s.pick(live.toList())['object_id']! as Uint8List,
          ),
        );
      } else {
        final obj = s.net.id();
        ops
          ..add(objectAdd(s.net, obj))
          ..add(fileNode(id, anyFolder(), _name(s, file: true), obj));
      }
      s.createdNodes.add(id);
    } else {
      final target = s.pick(nodes);
      final id = target['node_id']! as Uint8List;
      switch (s.r.nextInt(13)) {
        case 0 || 1:
          ops.add(op('node.rename', {'node_id': id, 'name': _name(s)}));
        case 2 || 3:
          ops.add(op('node.move', {'node_id': id, 'parent_id': anyFolder()}));
        case 4:
          ops.add(op('node.trash', {'node_id': id}));
        case 5:
          ops.add(op('node.untrash', {'node_id': id}));
        case 6:
          if (s.chance(0.5)) ops.add(op('node.purge', {'node_id': id}));
        case 7 || 8:
          if (files.isEmpty) break;
          final f = s.pick(files);
          final obj = s.net.id();
          final cur = f['object_id'] as Uint8List?;
          ops
            ..add(objectAdd(s.net, obj))
            ..add(
              op('node.version', {
                'node_id': f['node_id'],
                'object_id': obj,
                'base_object_id': cur ?? obj,
                'modified_at': s.r.nextInt(1000),
              }),
            );
        case 9:
          final c = sql.select('SELECT node_id, object_id FROM conflicts');
          if (c.isEmpty) break;
          final row = s.pick(c.toList());
          ops.add(
            s.chance(0.5)
                ? op('conflict.resolve', {
                    'node_id': row['node_id'],
                    'keep': row['object_id'],
                  })
                : op('conflict.resolve', {
                    'node_id': row['node_id'],
                    'split': [
                      {
                        'object_id': row['object_id'],
                        'new_node_id': s.net.id(),
                      },
                    ],
                  }),
          );
        case 10:
          ops.add(
            op('node.set', {
              'node_id': id,
              'starred': s.chance(0.5),
              if (s.chance(0.3)) 'color': s.chance(0.5) ? null : s.r.nextInt(8),
            }),
          );
        case 11 when s.chance(0.3):
          // Mirrors (12.1): any device may change, take over or report one.
          final mid = Uint8List(16)..[0] = 1 + s.r.nextInt(2);
          ops.add(switch (s.r.nextInt(3)) {
            0 => op('mirror.set', {
              'mirror_id': mid,
              'kind': s.r.nextInt(2),
              'enabled': s.chance(0.7),
            }),
            1 => op('mirror.take', {'mirror_id': mid}),
            _ => op('mirror.seen', {
              'mirror_id': mid,
              'upto_msg': sql.metaInt('applied_upto_msg', 0),
            }),
          });
        case 12 when s.chance(0.5):
          ops.addAll(_shareOps(s, sql, id, d.deviceId));
        default:
          final album = s.net.id();
          ops
            ..add(op('album.create', {'album_id': album, 'name': _name(s)}))
            ..add(
              op('album.add', {
                'album_id': album,
                'node_ids': [id],
              }),
            );
          if (s.chance(0.3)) {
            ops.add(
              op('setting.set', {
                'scope': 'profile',
                'key': 'conflicts',
                'value': s.pick(['ask', 'copy', 'last']),
              }),
            );
          }
      }
    }
  }
  if (ops.isNotEmpty) d.enqueue(ops);
}

/// Share operations (SYNC-5.3-s) on a few fixed shares, so devices race on
/// the same one: create, revision claims, manifest changes under the claimed
/// revision (and sometimes under a stale or foreign one, which are empty),
/// revoke.
List<KnownOp> _shareOps(_Sim s, Sql sql, Uint8List node, Uint8List me) {
  final sid = Uint8List(16)
    ..[0] = 0x5a
    ..[1] = s.r.nextInt(3);
  final row = sql.one(
    'SELECT revision, revision_owner FROM shares WHERE share_id = ?',
    [sid],
  );
  List<int> msgs() => List.generate(s.r.nextInt(4), (k) => 1 + k);
  if (row == null || s.chance(0.1)) {
    return [
      op('share.create', {
        'share_id': sid,
        'kind': 'folder',
        'live': s.chance(0.7),
        'mfk': s.net.bytes(32),
        'password': s.chance(0.3),
        'share_msg_ids': msgs(),
        'node_ids': [node],
        if (s.chance(0.5)) 'expires_at': s.net.clock + s.r.nextInt(100000),
        'title': _name(s),
        'allow_save': s.chance(0.5),
      }),
    ];
  }
  final current = row['revision']! as int;
  final owner = row['revision_owner'] as Uint8List?;
  final mine = current > 0 && owner != null && _bytesEq(owner, me);
  if (s.chance(0.1)) {
    return [
      op('share.revoke', {
        'share_id': sid,
        if (s.chance(0.5)) 'expired': true, // SYNC-5.3-e
      }),
    ];
  }
  final claim = !mine && s.chance(0.7);
  // A writer claims the next revision and changes the manifest under it in
  // one batch (it may lose the race); otherwise the own current revision,
  // or a stale or foreign one.
  final revision = claim
      ? current + 1
      : mine || s.chance(0.5)
      ? (current > 0 ? current : 1)
      : 1 + s.r.nextInt(current + 1);
  final change = switch (s.r.nextInt(3)) {
    0 => op('share.set', {
      'share_id': sid,
      'revision': revision,
      'manifest_object': s.net.id(),
      if (s.chance(0.5)) 'note': s.chance(0.3) ? null : _name(s),
      if (s.chance(0.5))
        'expires_at': s.chance(0.3)
            ? null
            : s.net.clock - 50000 + s.r.nextInt(100000),
      if (s.chance(0.3)) 'allow_save': s.chance(0.5),
      if (s.chance(0.3)) 'title': _name(s),
      if (s.chance(0.2)) 'owner': s.chance(0.3) ? null : _name(s),
    }),
    1 => op('share.rekey', {
      'share_id': sid,
      'revision': revision,
      'mfk': s.net.bytes(32),
      'password': s.chance(0.5),
      if (s.chance(0.5)) 'link_key': 'k.${s.r.nextInt(99)}',
      'manifest_object': s.net.id(),
      'manifest_msg_id': 1 + s.r.nextInt(500),
      'share_msg_ids': msgs(),
    }),
    _ => op('share.publish', {
      'share_id': sid,
      'revision': revision,
      'manifest_object': s.net.id(),
      'share_msg_ids': msgs(),
    }),
  };
  return [
    if (claim) op('share.update', {'share_id': sid, 'revision': revision}),
    if (!claim || s.chance(0.8)) change,
  ];
}

/// Names that collide on purpose (case, Unicode forms, suffixes).
String _name(_Sim s, {bool file = false}) {
  const stems = [
    'Фото',
    'фото',
    'ФОТО',
    'Отчёт',
    'Отчёт',
    'a',
    'A',
    'Док (2)',
    'x',
  ];
  final stem = s.pick(stems);
  return file ? '$stem.${s.pick(['jpg', 'JPG', 'pdf'])}' : stem;
}

/// One device rotates the master key while others may be offline.
Future<void> _rotate(_Sim s) async {
  final online = [
    for (var i = 0; i < s.devices.length; i++)
      if (!s.offline.contains(i)) i,
  ];
  if (online.isEmpty) return;
  final d = s.devices[s.pick(online)];
  await d.pull();
  if (d.stopped != null || d.engine.needsPassword) return;
  final v = d.engine.keyVersion + 1;
  if (s.net.masters.containsKey(v)) return;
  // Others that are caught up decide to send now: their records are sealed
  // with the old version and land right after keys.rotate (SYNC-4.1-e).
  final racers = <SimDevice>[];
  for (final i in online) {
    final o = s.devices[i];
    if (identical(o, d)) continue;
    await o.pull();
    if (o.caughtUp && o.stopped == null && s.chance(0.6)) {
      o.enqueue([folder(s.net.id(), null, 'гонка')]);
      racers.add(o);
    }
  }
  s.net.masters[v] = s.net.bytes(32);
  d.enqueue([
    op('keys.rotate', {'new_version': v, 'keys_hash': s.net.bytes(32)}),
  ]);
  if (!d.push()) return;
  for (final o in racers) {
    final out = o.engine.nextOutgoing(caughtUp: true, nowMs: 0);
    if (out?.text != null) {
      o.engine.onSendSucceeded(out!.seq, s.net.post(out.text));
      s.racedRecords++;
    }
  }
  await d.pull();
  if (d.engine.needsPassword) d.enterPassword();
}

/// A device of a newer Mnemos writes an operation this version lacks.
void _postNewerVersion(_Sim s) {
  final ring = s.net.ringFor(s.net.masters.keys.reduce(max));
  final payload = gzipBytes(
    cborEncode({
      'v': 1,
      'dev': s.net.id(),
      'seq': 1,
      'at': 0,
      'ops': [
        {'t': 'node.teleport', 'node_id': s.net.id()},
      ],
    }),
  );
  final kv = ring.currentVersion;
  s.net.post(
    envelopeToText(
      EnvelopeFormat.journalPrefix,
      sealEnvelope(
        crypto: crypto,
        key: ring.journalKey(kv),
        keyVersion: kv,
        plaintext: padJournalPayload(payload),
        ad: EnvelopeCodec.journalAd(kv, s.net.storageId, 0),
      ),
    ),
  );
  ring.dispose();
  s.newerVersionPosted = true;
}

Future<void> _finish(_Sim s) async {
  s.offline.clear();
  for (var round = 0; round < 200; round++) {
    var busy = false;
    for (final d in s.devices) {
      await d.pull();
      if (d.engine.needsPassword) {
        d.enterPassword();
        await d.pull();
      }
      if (d.stopped != null) continue;
      if (d.push()) busy = true;
      await d.pull();
    }
    if (!busy) {
      final allDone = s.devices.every((d) => d.caughtUp || d.stopped != null);
      if (allDone) return;
    }
  }
  throw StateError('devices did not settle');
}

void _check(_Sim s) {
  final ref = s.devices.first;
  for (final d in s.devices.skip(1)) {
    if (!_bytesEq(d.hash, ref.hash)) {
      throw TestFailure(
        'seed ${s.seed}: ${d.name} differs from ${ref.name}\n'
        '${_diff(ref.engine.sql, d.engine.sql)}',
      );
    }
  }
  final sql = ref.engine.sql;
  _sharesPublished +=
      sql
              .select(
                'SELECT count(*) AS n FROM shares WHERE published_revision > 0',
              )
              .first['n']!
          as int;
  if (Platform.environment['MNEMOS_CONVERGENCE_STATS'] != null) {
    int q(String x) => sql.select(x).first.values.first! as int;
    // ignore: avoid_print
    print(
      'seed ${s.seed} dev=${s.devices.length} msgs=${s.net.messages.length} '
      'gc=${q('SELECT count(*) FROM objects WHERE state = 3')} '
      'unref=${q('SELECT count(*) FROM objects WHERE state = 2')} '
      'conflicts=${q('SELECT count(*) FROM versions')} '
      'tomb=${q('SELECT count(*) FROM nodes WHERE purged != 0')} '
      'mirrors=${q('SELECT count(*) FROM mirrors')} '
      'lost=${q('SELECT count(*) FROM nodes WHERE parent_id = x\'4c4f5354000000000000000000000000\'')} '
      'shares=$_sharesPublished kv=${ref.engine.keyVersion} ro=${ref.engine.readOnly} raced=${s.racedRecords} '
      'warn=${s.devices.map((d) => d.engine.integrityWarnings).reduce((a, b) => a + b)}',
    );
  }
  if (s.newerVersionPosted) {
    for (final d in s.devices) {
      expect(d.engine.readOnly, isTrue, reason: 'seed ${s.seed} ${d.name}');
    }
  } else {
    for (final d in s.devices) {
      expect(d.engine.readOnly, isFalse, reason: 'seed ${s.seed} ${d.name}');
      expect(
        d.engine.pendingOps(),
        isEmpty,
        reason:
            'seed ${s.seed}: ${d.name} lost own operations '
            '${d.engine.pendingOps().map((o) => o.type).toList()} '
            '${d.engine.sql.select('SELECT * FROM pending_records')} '
            'caughtUp=${d.caughtUp} stopped=${d.stopped?.reason} '
            'needsPw=${d.engine.needsPassword}',
      );
    }
    for (final id in s.createdNodes) {
      expect(
        sql.exists('SELECT 1 FROM nodes WHERE node_id = ?', [id]),
        isTrue,
        reason: 'seed ${s.seed}: created node missing',
      );
    }
  }
  // No cycles; every live node hangs on a live folder (or the root).
  for (final r in sql.select('SELECT node_id FROM nodes WHERE purged = 0')) {
    var cur = r['node_id']! as Uint8List;
    final seen = <String>{};
    while (true) {
      expect(seen.add(hexOf(cur)), isTrue, reason: 'seed ${s.seed}: cycle');
      final row = sql.one('SELECT parent_id FROM nodes WHERE node_id = ?', [
        cur,
      ])!;
      final p = row['parent_id'] as Uint8List?;
      if (p == null) break;
      final parent = sql.one(
        'SELECT kind, purged FROM nodes WHERE node_id = ?',
        [p],
      );
      expect(parent, isNotNull, reason: 'seed ${s.seed}: dangling parent');
      expect(parent!['kind'], 1, reason: 'seed ${s.seed}: parent not a folder');
      expect(
        parent['purged'],
        0,
        reason: 'seed ${s.seed}: live node in a tombstone',
      );
      cur = p;
    }
  }
  // Names unique among nodes that are not themselves in the trash (5.3).
  final dups = sql.select(
    'SELECT parent_id, name_key, count(*) n FROM nodes WHERE purged = 0 AND '
    'trashed_at IS NULL GROUP BY parent_id, name_key HAVING n > 1',
  );
  expect(dups, isEmpty, reason: 'seed ${s.seed}: duplicate names');
  // No live reference to a GC-ed file (SYNC-7.2-a).
  final lost = sql.select(
    'SELECT o.object_id FROM objects o WHERE o.state = 3 AND (EXISTS (SELECT 1 '
    'FROM nodes n WHERE n.object_id = o.object_id AND n.purged = 0) OR EXISTS '
    '(SELECT 1 FROM versions v JOIN nodes n ON n.node_id = v.node_id WHERE '
    'v.object_id = o.object_id AND n.purged = 0))',
  );
  expect(lost, isEmpty, reason: 'seed ${s.seed}: referenced file deleted');
}

bool _bytesEq(Uint8List a, Uint8List b) =>
    a.length == b.length &&
    Iterable<int>.generate(a.length).every((i) => a[i] == b[i]);

String _diff(Sql x, Sql y) {
  final out = StringBuffer();
  for (final t in syncedTables) {
    final q = 'SELECT * FROM ${t.name} ORDER BY ${t.primaryKey.join(', ')}';
    final a = x.select(q).map((r) => r.toString()).toList();
    final b = y.select(q).map((r) => r.toString()).toList();
    if (a.join('\n') != b.join('\n')) {
      out.writeln('table ${t.name}:');
      for (final row in a.where((e) => !b.contains(e)).take(5)) {
        out.writeln('  - $row');
      }
      for (final row in b.where((e) => !a.contains(e)).take(5)) {
        out.writeln('  + $row');
      }
    }
  }
  return out.toString();
}
