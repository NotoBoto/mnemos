part of 'file_transfers.dart';

// SYNC-4.3-g: a file or a container that went up under the old key past a
// `keys.rotate` this device had not read is not registered but uploaded
// again under new keys. The old copy is kept until the new one is queued;
// without the source it is registered as before.

/// Local list of the objects waiting for their replacement.
const String _lateKey = 'late_uploads';

/// [v] (CBOR value) with every occurrence of the id [from] replaced.
Object? _replaceId(Object? v, Uint8List from, Uint8List to) => switch (v) {
  Uint8List() => bytesEqual(v, from) ? to : v,
  List() => [for (final e in v) _replaceId(e, from, to)],
  Map() => <Object, Object?>{
    for (final e in v.entries) e.key as Object: _replaceId(e.value, from, to),
  },
  _ => v,
};

/// Whether the CBOR value [v] holds one of [ids] (hex).
bool _mentions(Object? v, Set<String> ids) => switch (v) {
  Uint8List() => ids.contains(hexOf(v)),
  List() => v.any((e) => _mentions(e, ids)),
  Map() => v.values.any((e) => _mentions(e, ids)),
  _ => false,
};

/// One queued operation: local id, group, operation.
typedef _Queued = (int, int?, KnownOp);

/// A file to upload again: its `object.add` and node operation, the source.
typedef _LateFile = ({_Queued add, _Queued node, String asset});

extension _LateUploads on FileTransfers {
  void _replaceLateUploads() {
    if (engine.sql.local(_lateKey) != null) {
      engine.transaction(_settleLate);
    }
    if (!engine.mayHaveLateUploads) return;
    final late = [
      for (final o in engine.unsealedOps())
        if (engine.isLateAdd(o.$3)) o,
    ];
    for (final add in late) {
      engine.transaction(() => _replaceLate(add));
    }
  }

  List<Map<Object?, Object?>> _lateList() =>
      ((engine.sql.local(_lateKey) as List?) ?? const [])
          .cast<Map<Object?, Object?>>();

  void _saveLate(List<Map<Object?, Object?>> list) =>
      engine.sql.setLocal(_lateKey, list.isEmpty ? null : list);

  /// Items 2 and 3: queues the file, or every file of the container, of
  /// [add] again; does nothing when one of them cannot be.
  void _replaceLate(_Queued add) {
    final (_, grp, op) = add;
    final oid = op.id('object_id');
    final ops = engine.unsealedOps();
    final container = op.fields['type'] == ObjectType.container.code;
    final own = <_Queued>[]; // leave the queue
    final files = <_LateFile>[];
    Map<String, Object?>? group;
    if (container) {
      // Part of its records already has a seq or is applied: registered.
      if (grp == null ||
          engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [
            oid,
          ])) {
        return;
      }
      final groups = {
        for (final g in engine.sql.select(
          'SELECT grp, msg_date, sent_local FROM pending_groups '
          'WHERE container = ?',
          [oid],
        ))
          g['grp']! as int: g,
      };
      group = groups[grp];
      own.addAll(ops.where((o) => groups.containsKey(o.$2)));
    } else {
      if (op.fields['type'] != ObjectType.file.code || grp != null) return;
      final at = ops.indexWhere((o) => o.$1 == add.$1);
      if (at < 0 || at + 1 >= ops.length) return;
      own.addAll([ops[at], ops[at + 1]]);
    }
    for (var i = container ? 1 : 0; i < own.length; i += 2) {
      final f = i + 1 < own.length ? _lateFile(own[i], own[i + 1]) : null;
      if (f == null) return;
      files.add(f);
    }
    if (files.isEmpty) return;

    // Later operations that name the file or the object go with the task.
    final taken = {for (final o in own) o.$1};
    final rest = [
      for (final o in ops)
        if (!taken.contains(o.$1) && o.$1 > own.first.$1) o,
    ];
    final then = [for (final _ in files) <KnownOp>[]];
    final moved = <int>{};
    final edited = <int, KnownOp>{};
    for (var i = 0; i < files.length; i++) {
      final ids = {
        hexOf(files[i].node.$3.id('node_id')),
        hexOf(files[i].add.$3.id('object_id')),
      };
      for (final (local, g, queued) in rest) {
        if (moved.contains(local)) continue;
        final o = edited[local] ?? queued;
        if (!_mentions(o.toCbor(), ids)) continue;
        if (o.type == 'album.add' || o.type == 'album.remove') {
          final nodes = (o.fields['node_ids']! as List).cast<Uint8List>();
          final left = [
            for (final n in nodes)
              if (!ids.contains(hexOf(n))) n,
          ];
          then[i].add(
            KnownOp(o.type, {
              ...o.fields,
              'node_ids': [
                for (final n in nodes)
                  if (ids.contains(hexOf(n))) n,
              ],
            }),
          );
          if (left.isEmpty) {
            moved.add(local);
          } else {
            edited[local] = KnownOp(o.type, {...o.fields, 'node_ids': left});
          }
          continue;
        }
        if (g != null ||
            const {
              'node.version',
              'node.revert',
              'conflict.resolve',
            }.contains(o.type) ||
            o.fields.containsKey('node_ids') ||
            o.fields.containsKey('entries')) {
          return; // the next version, or names other files too: as before
        }
        then[i].add(o);
        moved.add(local);
        // A shortcut to the file: what follows about it goes along.
        if (o.type == 'node.create') ids.add(hexOf(o.id('node_id')));
      }
    }

    final batch = container ? newBatch() : null;
    final tasks = <List<Object?>>[];
    for (var i = 0; i < files.length; i++) {
      final f = files[i];
      final n = f.node.$3.fields;
      final replace = f.node.$3.type == 'node.version';
      final node = n['node_id']! as Uint8List;
      final base = n['base_object_id'] as Uint8List?;
      final id = enqueueUpload(
        assetKey: f.asset,
        name: replace ? _nodeName(node) : n['name']! as String,
        parentId: n['parent_id'] as Uint8List?,
        nodeId: node,
        replaceNodeId: replace ? node : null,
        // A version without a base names its own object.
        baseObjectId: base == null || bytesEqual(base, f.add.$3.id('object_id'))
            ? null
            : base,
        mtimeMs: n['modified_at']! as int,
        mime: f.add.$3.fields['mime']! as String,
        path: _fullPath({
          'replace': replace,
          'node': node,
          'name': n['name'],
          'parent': n['parent_id'],
        }),
        priority: TransferPriority.backup, // waits for Wi-Fi like a backup
        then: then[i],
        batch: batch,
      );
      _save('upload_queue', id, {
        ..._item('upload_queue', id)!,
        'late': f.add.$3.id('object_id'),
        'lcid': f.add.$3.fields['cid'],
      });
      tasks.add([
        id,
        node,
        [f.add.$3.toCbor(), f.node.$3.toCbor()],
      ]);
    }
    engine.dropUnsealed([...taken, ...moved]);
    for (final e in edited.entries) {
      if (moved.contains(e.key)) continue;
      engine.sql.exec('UPDATE pending_ops SET op = ? WHERE local_id = ?', [
        cborEncode(e.value.toCbor()),
        e.key,
      ]);
    }
    engine.markOwnUploadReplaced(oid, waiting: true);
    _saveLate([
      ..._lateList(),
      {
        'o': oid,
        't': tasks,
        'w': nowMs() ~/ 1000,
        if (container) ...{
          'c': op.toCbor(),
          'd': group!['msg_date'],
          'sl': group['sent_local'],
        },
      },
    ]);
  }

  String _nodeName(Uint8List node) => engine.optimistic(
    (sql) =>
        (sql.one('SELECT name FROM nodes WHERE node_id = ?', [node])?['name']
            as String?) ??
        '',
    nowSeconds: nowMs() ~/ 1000,
  );

  /// The file of [add] and [node] with its source unchanged in size, or null.
  _LateFile? _lateFile(_Queued add, _Queued node) {
    final a = add.$3, n = node.$3;
    if (a.type != 'object.add' ||
        a.fields['type'] != ObjectType.file.code ||
        (n.type != 'node.create' && n.type != 'node.version') ||
        n.fields['object_id'] is! Uint8List ||
        !bytesEqual(n.id('object_id'), a.id('object_id'))) {
      return null;
    }
    final asset =
        engine.sql.one(
              'SELECT asset_key FROM local_assets WHERE node_id = ? AND '
              'cid = ? ORDER BY asset_key LIMIT 1',
              [n.id('node_id'), a.fields['cid']],
            )?['asset_key']
            as String?;
    if (asset == null || sources(asset)?.length != a.fields['size']) {
      return null;
    }
    return (add: add, node: node, asset: asset);
  }

  /// Item 4: an object all of whose files went up again is abandoned; the
  /// files whose source is gone are registered with the old object.
  void _settleLate() {
    final keep = <Map<Object?, Object?>>[];
    final now = nowMs() ~/ 1000;
    final pending = [for (final o in engine.pendingOps()) o.toCbor()];
    for (final e in _lateList()) {
      final oid = e['o']! as Uint8List;
      // A document other devices can read may be adopted after 24 hours
      // (SYNC-10-b): such an object does not wait past the 12-hour limit.
      final waited = now - (e['w']! as int);
      final readable = engine.ownUploadReadable(oid);
      final expired =
          readable &&
          (waited < 0 || waited >= containerRegistrationLimitSeconds);
      final waiting = <List<Object?>>[];
      final pairs = <List<KnownOp>>[];
      final then = <KnownOp>[];
      for (final t in (e['t']! as List).cast<List<Object?>>()) {
        final id = t[0]! as int;
        final item = _item('upload_queue', id);
        if (item == null || item['late'] == null) {
          // Done once its registration is applied (INVARIANTS.md rule 17).
          final node = {hexOf(t[1]! as Uint8List)};
          if (pending.any((o) => _mentions(o, node))) waiting.add(t);
          continue;
        }
        if (item['c'] != null ||
            (!expired &&
                item['lost'] != true &&
                sources(item['asset']! as String) != null)) {
          waiting.add(t);
          continue;
        }
        _restart(item); // what it sent under the new keys is deleted
        engine.sql.exec('DELETE FROM upload_queue WHERE id = ?', [id]);
        pairs.add([for (final o in t[2]! as List) Op.fromCbor(o) as KnownOp]);
        then.addAll([
          for (final o in (item['then'] as List?) ?? const [])
            Op.fromCbor(o) as KnownOp,
        ]);
      }
      if (pairs.isNotEmpty) {
        final c = e['c'];
        if (c == null) {
          engine.enqueue([...pairs.single, ...then], nowMs: nowMs());
        } else {
          engine.enqueueRegistration(
            containerId: oid,
            // Nobody could adopt it meanwhile: the 12 hours start now.
            msgDate: readable ? e['d']! as int : now,
            records: _registrationRecords(Op.fromCbor(c) as KnownOp, pairs),
            nowMs: nowMs(),
            sentLocal: readable ? e['sl'] as int? : now,
          );
          if (then.isNotEmpty) engine.enqueue(then, nowMs: nowMs());
        }
        engine.markOwnUploadReplaced(oid, waiting: false);
        e['r'] = true; // registered: never deleted from here
      }
      if (waiting.isNotEmpty) {
        keep.add({...e, 't': waiting});
      } else if (e['r'] != true) {
        engine.abandonOwnUpload(oid);
      }
    }
    _saveLate(keep);
  }
}
