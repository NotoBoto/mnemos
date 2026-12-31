// SYNC-12.2-b, SYNC-12.2-d: the map of the mirror is lost, the dates are not:
// the restored state is the one of the channel. The cases are the findings
// of PR #158 (part 2к of stage 2); each lost a live file or showed a hidden
// one while a purge by the trash term was skipped for want of its date.
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/lost_map.dart';
import '../support/sync_sim.dart';

const day = 24 * 3600;

typedef Steps = List<(int day, List<KnownOp> ops)>;

/// Where the channel has a node: `view`, `hidden`, `bin` or `dead`.
typedef Places = Map<Uint8List, String>;

String place(SimDevice x, Uint8List node) {
  final n = nodeRow(x.engine.sql, node);
  if (n == null || n['purged'] != 0) return 'dead';
  var bin = false, hidden = false;
  for (
    Map<String, Object?>? r = n;
    r != null;
    r = r['parent_id'] == null
        ? null
        : nodeRow(x.engine.sql, r['parent_id']! as Uint8List)
  ) {
    bin |= r['trashed_at'] != null;
    hidden |= r['hidden'] == 1;
  }
  return bin
      ? 'bin'
      : hidden
      ? 'hidden'
      : 'view';
}

Future<void> main() async {
  await initCrypto(); // the cases below name derived ids

  final net = SimNet(seed: 5);
  Uint8List i() => net.id();
  KnownOp on(
    String type,
    Uint8List node, [
    Map<String, Object?> f = const {},
  ]) => op('node.$type', {'node_id': node, ...f});
  KnownOp trash(Uint8List n) => on('trash', n);
  KnownOp untrash(Uint8List n) => on('untrash', n);
  KnownOp purge(Uint8List n) => on('purge', n);
  KnownOp term(Uint8List n) => on('purge', n, {'expired': true});
  KnownOp hide(Uint8List n) => on('set', n, {'hidden': true});
  KnownOp move(Uint8List n, Uint8List? to) => on('move', n, {'parent_id': to});
  KnownOp gc(Uint8List o) => op('object.gc', {'object_id': o});
  List<KnownOp> file(
    Uint8List n,
    Uint8List? parent,
    String name,
    Uint8List o,
  ) => [objectAdd(net, o), fileNode(n, parent, name, o)];
  List<KnownOp> edit(Uint8List n, Uint8List o, Uint8List base) => [
    objectAdd(net, o),
    on('version', n, {
      'object_id': o,
      'base_object_id': base,
      'modified_at': 1,
    }),
  ];
  Uint8List copyOf(Uint8List n, Uint8List o) =>
      derivedNodeId(crypto, 'lost', n, o);

  final d = i(), g = i(), h = i(), p = i(), x = i(), b = i();
  final f = i(), xf = i(), n = i(), s = i();
  final o1 = i(), o2 = i(), o3 = i(), o4 = i();

  final (int, List<KnownOp>) tree = (
    0,
    [
      for (final (id, parent, name) in [
        (g, null, 'G'),
        (h, null, 'H'),
        (p, g, 'P'),
        (x, p, 'X'),
        (b, null, 'B'),
      ])
        folder(id, parent, name),
      ...file(f, p, 'f.txt', o1),
      ...file(xf, x, 'xf.txt', o2),
      trash(p),
    ],
  );
  final Steps moved = [
    tree,
    (0, [term(p)]),
    (0, [move(p, h), untrash(x)]),
  ];
  final Steps older = [
    (0, [folder(d, null, 'D'), ...file(f, d, 'f.txt', o1)]),
    (0, edit(f, o2, o1)),
  ];

  /// [erased]: the bytes of the first file were not in an earlier mirror
  /// (`state` 4), only possible in a snapshot of a later epoch.
  final cases = <(String, Steps, Places, {bool erased})>[
    (
      '1: a folder moved into itself here, the old one deleted for good',
      [
        ...moved,
        (0, [untrash(p), move(p, x)]),
        (0, [purge(h)]),
      ],
      {p: 'view', x: 'view', f: 'view', xf: 'view'},
      erased: false,
    ),
    (
      '2: the same, the new folder hidden',
      [
        ...moved,
        (0, [untrash(p), move(p, x)]),
        (0, [hide(x)]),
      ],
      {p: 'hidden', x: 'hidden', f: 'hidden', xf: 'hidden'},
      erased: false,
    ),
    (
      '3: a move empty in the channel, its target deleted for good',
      [
        (0, [folder(g, null, 'G'), folder(p, g, 'P')]),
        (0, [...file(f, g, 'g.txt', o1), trash(p)]),
        (1, [term(p)]),
        (0, [untrash(p)]),
        (0, [move(g, p)]),
        (0, [purge(p)]),
      ],
      {g: 'view', f: 'view', p: 'dead'},
      erased: false,
    ),
    (
      '4: the same after two real purges by the term',
      [
        (0, [folder(d, null, 'D'), folder(p, d, 'P')]),
        (0, file(f, d, 'f', o1)),
        (1, [trash(p)]),
        (39, [term(p)]),
        (1, [trash(d)]),
        (39, [term(d)]),
        (1, [move(d, null)]),
        (1, [untrash(p)]),
        (1, [move(d, p)]),
        (1, [purge(p)]),
      ],
      {d: 'view', f: 'view', p: 'dead'},
      erased: false,
    ),
    (
      '5: a move into a folder in the bin',
      [
        ...moved,
        (0, [trash(b)]),
        (0, [move(p, b)]),
      ],
      {p: 'bin', x: 'view', f: 'bin', xf: 'view'},
      erased: false,
    ),
    (
      '5: the same, nothing moved out of the bin before',
      [
        (0, [folder(d, null, 'D'), folder(p, d, 'P')]),
        (0, [...file(f, p, 'f', o1), trash(d)]),
        (1, [term(d)]),
        (1, [move(p, d)]),
        (1, [untrash(f)]),
        (1, [untrash(d)]),
        (1, [trash(d)]),
        (1, [move(p, d)]),
      ],
      {d: 'bin', p: 'bin', f: 'view'},
      erased: false,
    ),
    (
      '6: a copy that is only in the channel is hidden',
      [
        (0, [...older.first.$2, trash(d)]),
        (31, [term(d)]),
        (31, [gc(o1)]),
        (1, [untrash(f)]),
        (0, edit(f, o2, o1)),
        (1, [hide(copyOf(f, o2))]),
      ],
      {f: 'dead', copyOf(f, o2): 'hidden'},
      erased: false,
    ),
    (
      '6: a file of conflict.resolve is hidden',
      [
        ...older,
        (0, [trash(d)]),
        (1, [term(d)]),
        (1, edit(f, o3, o1)),
        (
          1,
          [
            op('conflict.resolve', {
              'node_id': f,
              'split': [
                {'object_id': o3, 'new_node_id': s},
              ],
            }),
          ],
        ),
        (1, [hide(s)]),
      ],
      {s: 'hidden', f: 'view'},
      erased: false,
    ),
    for (final deleted in [true, false])
      (
        '7: a file without bytes restored, edited, then '
            '${deleted ? 'deleted for good' : 'the copy hidden'}',
        [
          (0, [...file(f, null, 'f.txt', o1), trash(f)]),
          (40, [term(f)]),
          (1, [untrash(f)]),
          (1, edit(f, o2, o1)),
          (1, [deleted ? purge(f) : hide(copyOf(f, o2))]),
        ],
        {f: 'dead', copyOf(f, o2): deleted ? 'view' : 'hidden'},
        erased: true,
      ),
    for (final deleted in [true, false])
      (
        '8: a file collected in the channel restored, edited, then '
            '${deleted ? 'deleted for good' : 'the copy hidden'}',
        [
          (0, [...file(f, null, 'f.txt', o1), trash(f)]),
          (31, [term(f)]),
          (31, [gc(o1)]),
          (0, [untrash(f)]),
          (0, edit(f, o2, o1)),
          (0, [deleted ? purge(f) : hide(copyOf(f, o2))]),
        ],
        {f: 'dead', copyOf(f, o2): deleted ? 'view' : 'hidden'},
        erased: false,
      ),
    for (final (what, last) in [
      ('an edit of an older version', edit(f, o3, o1)),
      (
        'a node.revert',
        [
          on('revert', f, {'object_id': o1}),
        ],
      ),
      (
        'a conflict.resolve',
        [
          op('conflict.resolve', {'node_id': f, 'keep': o4}),
        ],
      ),
    ])
      (
        '9: $what of a file purged too early',
        [
          ...older,
          if (what == 'a conflict.resolve') (0, edit(f, o4, o1)),
          (0, [trash(d)]),
          (5, [term(d)]),
          (0, last),
        ],
        {f: what == 'a conflict.resolve' ? 'bin' : 'view'},
        erased: false,
      ),
    (
      '10: «Потерянные» hidden, not made here yet',
      [
        (0, [folder(h, null, 'H'), ...file(f, null, 'f.txt', o1)]),
        (0, [trash(f)]),
        (31, [term(f)]),
        (31, [gc(o1)]),
        (0, [move(f, h)]),
        (0, edit(f, o2, o1)),
        (0, [hide(lostFolderId)]),
        (0, file(n, lostFolderId, 'n.txt', o3)),
      ],
      {n: 'hidden', copyOf(f, o2): 'hidden', f: 'dead'},
      erased: false,
    ),
    (
      '11: a new file in a folder the channel deleted with another',
      [
        (0, [folder(p, null, 'P')]),
        (0, [trash(p)]),
        (0, [term(p)]),
        (0, [folder(d, p, 'D')]),
        (0, [folder(x, d, 'X')]),
        (31, [purge(p)]),
        (0, [untrash(x)]),
        (0, [trash(x)]),
        (62, file(n, x, 'n.txt', o1)),
      ],
      {n: 'view', x: 'dead'},
      erased: false,
    ),
    (
      '12: a new file in a deleted folder whose old folder was hidden later',
      [
        (0, [folder(d, null, 'D'), folder(p, d, 'P')]),
        (0, [trash(p)]),
        (1, [term(p)]),
        (1, [untrash(p)]),
        (1, [purge(p)]),
        (1, [hide(d)]),
        (1, file(n, p, 'n.txt', o1)),
      ],
      {n: 'hidden', p: 'dead'},
      erased: false,
    ),
  ];

  for (final (name, steps, places, :erased) in cases) {
    // Case 7 lives in a snapshot only: nothing in the journal gives
    // `state` 4.
    for (final snapshot in [if (!erased) false, true]) {
      for (final account in [false, true]) {
        test('$name (${snapshot ? 'over a snapshot, ' : ''}'
            '${account ? 'second account' : 'disk'}; SYNC-12.2-b, '
            'SYNC-12.2-d)', () async {
          final net = SimNet(seed: 7);
          final a = SimDevice(net, 'A');
          addTearDown(a.dispose);
          await a.run([register(a)]);
          for (final (index, (days, ops)) in steps.indexed) {
            net.clock += days * day;
            await a.run(ops);
            if (index > 0 || !snapshot) continue;
            if (erased) a.engine.sql.exec('UPDATE objects SET state = 4');
            await a.snapshots.publish();
            await a.settle();
          }
          expect(
            {for (final id in places.keys) hexOf(id): place(a, id)},
            {
              for (final MapEntry(:key, :value) in places.entries)
                hexOf(key): value,
            },
            reason: 'the channel itself',
          );

          final mirror = SimMirror(net, a, account: account);
          await mirror.copy();
          await mirror.loseMap();
          final (e, r) = await mirror.restore();
          addTearDown(e.dispose);
          expect(
            {for (final id in places.keys) hexOf(id): place(e, id)},
            {
              for (final MapEntry(:key, :value) in places.entries)
                hexOf(key): value,
            },
          );
          expect(e.hash, a.hash);
          expect(r.emergency, isTrue);
          expect(r.approximate, isFalse);
          expect(r.mayBeOlder, isFalse);
          expect(r.snapshot != null, snapshot);
          if (account) return;

          // The next purge by the term deletes nothing that is on view.
          e.lastId = e.engine.appliedUpto;
          net.clock += 31 * day;
          await e.run([register(e)]);
          await e.run([
            for (final q in e.engine.sql.select(
              'SELECT node_id FROM nodes WHERE bin_from IS NOT NULL',
            ))
              term(q['node_id']! as Uint8List),
          ]);
          for (final MapEntry(:key, :value) in places.entries) {
            expect(place(e, key), value == 'bin' ? 'dead' : value);
          }
        });
      }
    }
  }
}
