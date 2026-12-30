part of 'file_transfers.dart';

// The writer of small-file containers (INDEX_SYNC_SPEC.md 4.5,
// CRYPTO_SPEC.md 5.7): packing the small files of a queue batch
// (SYNC-4.5-a, SYNC-4.5-f, SYNC-4.5-g), uploading the container with
// resumption (SYNC-4.5-e) and queueing its registration records
// (SYNC-4.5-b, SYNC-4.5-h).

/// SYNC-4.5-a: files smaller than this go into containers.
const int packThreshold = 1024 * 1024;

/// SYNC-4.5-f: a container closes at this much plaintext (without padding).
const int containerTargetSize = 32 * 1024 * 1024;

/// SYNC-4.5-f: a directory that would grow past this with the next file
/// closes the container. A safe bound of the real CBOR length
/// ([_entryBound]), so the writer never builds a directory over 16 MiB.
const int _dirBudget = ContainerFormat.maxDirLength;

/// SYNC-4.5-g: the synchronised setting that turns packing off.
const String packSmallSetting = 'pack_small';

/// An upper bound of the CBOR length of a directory entry (CRYPTO-5.7-c):
/// keys, `o` (16), `k` (32), `c` (32), five integers of at most 9 bytes,
/// the MIME and the path with their headers.
int _entryBound(int mimeBytes, int pathBytes) =>
    64 + 16 + 32 + 32 + 5 * 9 + (mimeBytes + 9) + (pathBytes + 9);

/// Length of the nested object of a file of [size] bytes: one part of type
/// 1 without padding (CRYPTO-5.7-d).
int _nestedLength(int size) => ObjectLayout(size).partLength(0);

extension _ContainerWriter on FileTransfers {
  /// SYNC-4.5-g: packing is on unless the profile setting is `false`
  /// (no value or not a `bool` — `true`, as SYNC-8-b).
  bool get _packSmall {
    final v = SyncedSettings(engine).get('profile', packSmallSetting);
    return v is bool ? v : true;
  }

  /// SYNC-4.5-a, SYNC-4.5-f: forms containers of the small files of each
  /// queue batch that are ready now (not started, allowed by the network,
  /// source present). Files of a hidden folder and the rest never share a
  /// container. A file whose `cid` names a live object is finished by
  /// deduplication first (SYNC-4.3-b). A file whose path is over 4096 bytes
  /// stays a stand-alone object (CRYPTO_SPEC.md 5.7). A container gets at
  /// least two files; a single file is uploaded on its own.
  Future<int> _packSmallFiles() async {
    if (!_packSmall) return 0;
    var dedup = 0;
    final groups = <String, List<(int, Map<String, Object?>, int)>>{};
    final hiddenOf = <String, bool>{}; // by destination folder or node
    for (final id in pendingUploads()) {
      final item = _item('upload_queue', id);
      if (item == null || !_packable(item)) continue;
      if (item['xp'] != true) {
        // The directory keeps the full path (CRYPTO_SPEC.md 5.7).
        final full = _fullPath(item);
        if (full == null) continue;
        item
          ..['path'] = full
          ..['xp'] = true;
        _save('upload_queue', id, item);
      }
      if (utf8.encode(item['path']! as String).length >
          ContainerFormat.maxPathBytes) {
        continue;
      }
      final prio = TransferPriority.values[item['prio']! as int];
      if (!scheduler.allowed(prio)) continue;
      final src = sources(item['asset']! as String);
      if (src == null || src.length >= packThreshold) continue;
      final size = src.length;
      // SYNC-4.3-b: deduplication before packing; the content id is kept
      // as a hint, so a file left out of a container is not read for it on
      // every pass.
      final hinted = item['pcid'];
      final (live, cid) = await _dedupTarget(item, src, size);
      if (live != null) {
        item['cid'] = cid;
        _finishDedup(id, item, live);
        dedup++;
        continue;
      }
      if (!identical(hinted, item['pcid'])) _save('upload_queue', id, item);
      final dest = hexOf(
        ((item['replace'] == true ? item['node'] : item['parent'])
                as Uint8List?) ??
            Uint8List(0),
      );
      final hidden = hiddenOf[dest] ??= _destHidden([item]).single;
      final key = '${item['batch']}/${item['prio']}/$hidden';
      (groups[key] ??= []).add((id, item, size));
    }
    for (final files in groups.values) {
      var current = <(int, Map<String, Object?>, int)>[];
      var plain = ContainerFormat.dirLenSize + 16;
      var dir = 16;
      void close() {
        if (current.length >= 2) _newContainerTask(current);
        current = [];
        plain = ContainerFormat.dirLenSize + 16;
        dir = 16;
      }

      for (final f in files) {
        final (_, item, size) = f;
        final entry = _entryBound(
          utf8.encode(item['mime']! as String).length,
          utf8.encode(item['path']! as String).length,
        );
        final len = _nestedLength(size);
        if (current.isNotEmpty &&
            (current.length >= ContainerFormat.maxEntries ||
                plain + entry + len > containerTargetSize ||
                dir + entry > _dirBudget)) {
          close();
        }
        current.add(f);
        plain += entry + len;
        dir += entry;
      }
      close();
    }
    return dedup;
  }

  /// A queued file that may go into a container: from a batch, not started,
  /// not in a container yet, without operations to send after it (a channel
  /// switch re-upload, SYNC-12.6-g). Its full path must fit a directory
  /// whole (at most 4096 bytes, CRYPTO_SPEC.md 5.7): checked by the caller.
  bool _packable(Map<String, Object?> item) =>
      item['kind'] == null &&
      item['batch'] != null &&
      item['c'] == null &&
      item['oid'] == null &&
      item['inflight'] == null &&
      (item['parts']! as List).isEmpty &&
      item['then'] == null &&
      item['nopack'] != true;

  /// The full path of the file's destination in the optimistic state (its
  /// folders may still be queued), or null when a folder is not known.
  String? _fullPath(Map<String, Object?> item) => engine.optimistic((sql) {
    final names = <String>[];
    Uint8List? id;
    if (item['replace'] == true) {
      final n = sql.one('SELECT name, parent_id FROM nodes WHERE node_id = ?', [
        engine.currentNode(item['node']! as Uint8List), // SYNC-4.5-i
      ]);
      if (n == null) return null;
      names.add(n['name']! as String);
      id = n['parent_id'] as Uint8List?;
    } else {
      names.add(item['name']! as String);
      id = item['parent'] as Uint8List?;
    }
    for (var depth = 0; id != null; depth++) {
      if (depth >= 10000) return null;
      final n = sql.one('SELECT name, parent_id FROM nodes WHERE node_id = ?', [
        id,
      ]);
      if (n == null) return null;
      names.add(n['name']! as String);
      id = n['parent_id'] as Uint8List?;
    }
    return names.reversed.join('/');
  }, nowSeconds: nowMs() ~/ 1000);

  /// SYNC-10-f: whether each file goes into a hidden folder (or replaces a
  /// hidden file, or is hidden by what follows it, SYNC-12.6-g), in the
  /// optimistic state: its folders may still be queued.
  List<bool> _destHidden(List<Map<String, Object?>> items) =>
      engine.optimisticNodes(
        (sql) {
          bool under(Uint8List? id) {
            for (var depth = 0; id != null && depth < 10000; depth++) {
              final n = sql.one(
                'SELECT parent_id, hidden FROM nodes WHERE node_id = ?',
                [id],
              );
              // Not made yet (SYNC-5.2-h).
              if (n == null) return bytesEqual(id, hiddenFolderId);
              if (n['hidden'] == 1) return true;
              id = n['parent_id'] as Uint8List?;
            }
            return false;
          }

          return [
            for (final i in items)
              under(
                    i['replace'] == true
                        ? engine.currentNode(i['node']! as Uint8List)
                        : i['parent'] as Uint8List?,
                  ) ||
                  ((i['then'] as List?) ?? const []).any(
                    (o) => (Op.fromCbor(o) as KnownOp).fields['hidden'] == true,
                  ),
          ];
        },
        nowSeconds: nowMs() ~/ 1000,
        folders: items.every((i) => i['replace'] != true),
      );

  void _newContainerTask(List<(int, Map<String, Object?>, int)> files) {
    engine.transaction(() {
      engine.sql.exec('INSERT INTO upload_queue(item) VALUES (?)', [
        cborEncode({
          'kind': 'container',
          'prio': files.first.$2['prio'],
          'members': [for (final f in files) f.$1],
        }),
      ]);
      final cid = engine.db.lastInsertRowId;
      for (final (id, item, _) in files) {
        item['c'] = cid;
        _save('upload_queue', id, item);
      }
    });
  }

  /// Members of container task [item] still queued in it.
  List<(int, Map<String, Object?>)> _members(
    int id,
    Map<String, Object?> item,
  ) => [
    for (final m in (item['members']! as List).cast<int>())
      if (_item('upload_queue', m) case final mi? when mi['c'] == id) (m, mi),
  ];

  /// Removes container task [id]; its members go back to stand-alone
  /// uploads ([unlink]; with [repack] to the packing) or are removed with it
  /// (their registration is queued, SYNC-4.5-h).
  void _dropContainerTask(
    int id,
    Map<String, Object?> item, {
    required bool unlink,
    bool repack = false,
  }) {
    engine.transaction(() {
      final coid = item['coid'] as Uint8List?;
      if (unlink && coid != null) engine.abandonOwnUpload(coid);
      for (final (m, mi) in _members(id, item)) {
        if (unlink) {
          mi.remove('c');
          if (!repack) mi['nopack'] = true;
          _save('upload_queue', m, mi);
        } else {
          engine.sql.exec('DELETE FROM upload_queue WHERE id = ?', [m]);
        }
      }
      engine.sql.exec('DELETE FROM upload_queue WHERE id = ?', [id]);
    });
  }

  /// Uploads container task [id] and queues its registration. Returns how
  /// many files were queued for registration (0 when nothing was).
  Future<int> _uploadContainer(int id) async {
    // One pass at a time per task: two passes over a changed source would
    // send two containers under different keys.
    if (!_busyContainers.add(id)) return 0;
    try {
      return await _uploadContainerOnce(id);
    } finally {
      _busyContainers.remove(id);
    }
  }

  Future<int> _uploadContainerOnce(int id) async {
    final before = _item('upload_queue', id);
    if (before != null && before['inflight'] != null && before['msg'] == null) {
      // SYNC-4.5-i, item 4: the send may have arrived, and another device
      // may have registered the container since.
      if (!(await readChannel?.call() ?? true)) return 0;
    }
    final item = _item('upload_queue', id);
    if (item == null) return 0;
    final coid = item['coid'] as Uint8List?;
    if (coid != null &&
        engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [
          coid,
        ])) {
      // Already known (adopted by an integrity check, or registered from
      // a record of an earlier run): nothing is uploaded again, and nothing
      // registered is deleted (SYNC-4.5-h). The registration still goes
      // through the queue: it settles the nodes (SYNC-4.5-i).
      if (item['msg'] == null && item['files'] == null) {
        _dropContainerTask(id, item, unlink: false);
        return 0;
      }
      if (item['msg'] == null) _adoptedContainer(id, item, coid);
    }
    if (item['msg'] != null) return _register(id, item);
    if (item['kv'] != engine.keys.currentVersion) {
      // SYNC-4.3-g, item 3: an attempt whose answer was lost may have shown
      // these keys to the old main key; under a new caption nobody could tell.
      item
        ..remove('files')
        ..remove('inflight');
    }

    // SYNC-4.5-e: the container is built again from the sources, with the
    // same keys if nothing changed, otherwise with new ones.
    final members = _members(id, item);
    final datas = <Uint8List>[];
    var changed = members.length != (item['members']! as List).length;
    final keep = <(int, Map<String, Object?>)>[];
    for (final (m, mi) in members) {
      final src = sources(mi['asset']! as String);
      if (src == null || src.length >= packThreshold) {
        changed = true;
        mi
          ..remove('c')
          ..['nopack'] = true;
        _save('upload_queue', m, mi);
        continue;
      }
      final b = BytesBuilder(copy: false);
      await for (final c in src.open()) {
        b.add(c);
      }
      // A source edited while read shows up as another cid below.
      final data = b.takeBytes();
      if (data.length >= packThreshold) {
        changed = true;
        mi
          ..remove('c')
          ..['nopack'] = true;
        _save('upload_queue', m, mi);
        continue;
      }
      datas.add(data);
      keep.add((m, mi));
    }
    if (keep.length < 2) {
      _dropContainerTask(id, item, unlink: true);
      return 0;
    }
    final cids = [for (final d in datas) await contentId(Stream.value(d))];
    // SYNC-10-f: a folder hidden or shown since: the files are split again
    // (SYNC-4.5-a), or go under new keys when all of them changed.
    final hidden = _destHidden([for (final (_, mi) in keep) mi]);
    if (hidden.toSet().length > 1) {
      _dropContainerTask(id, item, unlink: true, repack: true);
      _splitAgain = true;
      return 0;
    }
    final files = (item['files'] as List?)?.cast<Map<Object?, Object?>>();
    if (files != null) {
      if (files.length != keep.length) changed = true;
      for (var i = 0; !changed && i < keep.length; i++) {
        if (files[i]['t'] != keep[i].$1 ||
            (files[i]['hd'] == true) != hidden[i] ||
            !bytesEqual(files[i]['cid']! as Uint8List, cids[i])) {
          changed = true;
        }
      }
    }
    if (files == null || changed) {
      _newContainerKeys(item, keep, datas, cids, hidden.first);
    }
    item['members'] = [for (final (m, _) in keep) m];
    _save('upload_queue', id, item);

    final built = await _buildContainer(item, keep, datas);
    final hash = partHash(engine.crypto, built.part);
    final inflight = item['inflight'] as Uint8List?;
    if (inflight != null && !bytesEqual(inflight, hash)) {
      // SYNC-4.5-e: another plaintext under the same keys must never be
      // sent (INVARIANTS.md rule 5): new keys for everything, from the
      // sources read again.
      item
        ..remove('files')
        ..remove('inflight');
      _save('upload_queue', id, item);
      return _uploadContainerOnce(id);
    }
    engine.noteOwnUpload(item['coid']! as Uint8List, item['cfk']! as Uint8List);
    item['inflight'] = hash;
    _save('upload_queue', id, item);
    // Killed here, or after the send arrived and before its message id is
    // kept: the same bytes go again (SYNC-4.3-e), and a second document is
    // deleted once the container is registered (SYNC-4.3-f).
    crashPoint('container.sending');

    final header = ObjectHeader.decode(item['chdr']! as Uint8List);
    final kv = item['kv']! as int;
    final SentMessage sent;
    try {
      sent = await scheduler.request(
        () => backend.sendPart(
          partFileName(header.objectId, 0),
          built.part.length,
          Stream.value(built.part),
          caption: () async {
            // The send may be a repeated one (SYNC-4.3-g, item 3).
            if (engine.keys.currentVersion != kv ||
                _destHidden([for (final (_, mi) in keep) mi])
                    .any((h) => h != hidden.first)) {
              throw const _KeyChanged();
            }
            return EnvelopeCodec(engine.crypto, engine.keys).sealCaption(
              objectId: header.objectId,
              partIndex: 0,
              plaintext: Caption(
                objectId: header.objectId,
                type: ObjectType.container,
                partIndex: 0,
                partCount: 1,
                size: built.size,
                mtime: clampUserDateMs(nowMs()),
                mime: ContainerFormat.captionMime,
                partHash: hash,
                fk: item['cfk']! as Uint8List,
              ).encode(),
            );
          },
        ),
      );
    } on _KeyChanged {
      return _uploadContainerOnce(id); // with new keys
    }
    engine.transaction(() {
      engine.recordOwnPart(header.objectId, 0, sent.id, kv);
      item
        ..['msg'] = sent.id
        ..['date'] = sent.date
        ..['sl'] = nowMs() ~/ 1000
        ..['h'] = hash
        ..['k'] = kv
        ..['size'] = built.size
        ..['places'] = [
          for (final e in built.entries) [e.off, e.len],
        ];
      _save('upload_queue', id, item);
    });
    crashPoint('container.sent');
    // SYNC-5.7-c: the server date of our own fresh message.
    engine.noteFreshMessage(date: sent.date, nowSeconds: nowMs() ~/ 1000);
    _traffic(upload: true, bytes: built.part.length);
    return _register(id, item);
  }

  /// SYNC-4.5-i: container [coid] of the task was registered by another
  /// device while the answer to its send was lost: the task gets what the
  /// answer would have given from `objects`. A file not registered from it
  /// (SYNC-10-e, items 2 and 3) goes up on its own.
  void _adoptedContainer(int id, Map<String, Object?> item, Uint8List coid) {
    final files = (item['files']! as List).cast<Map<Object?, Object?>>();
    Map<String, Object?>? row(Object? object) =>
        engine.sql.one('SELECT * FROM objects WHERE object_id = ?', [object]);
    final box = row(coid)!;
    engine.transaction(() {
      final known = <Map<Object?, Object?>>[];
      final places = <Object?>[];
      for (final f in files) {
        final r = row(f['oid']);
        if (r != null && r['container'] != null) {
          known.add(f);
          places.add([r['container_off'], r['container_len']]);
        } else if (_item('upload_queue', f['t']! as int) case final mi?) {
          mi
            ..remove('c')
            ..['nopack'] = true;
          _save('upload_queue', f['t']! as int, mi);
        }
      }
      item
        ..['files'] = known
        ..['places'] = places
        ..['msg'] = (cborDecode(box['part_msg_ids']! as Uint8List)! as List)[0]
        ..['h'] = (cborDecode(box['part_hashes']! as Uint8List)! as List)[0]
        ..['size'] = box['size']
        ..['date'] = box['created_at'];
      _save('upload_queue', id, item);
    });
  }

  /// New random keys for the container and every nested object
  /// (INVARIANTS.md rule 5). Nothing of an abandoned attempt is known to be
  /// in the channel (its message id came back only with a send that
  /// succeeded, after which the keys never change).
  void _newContainerKeys(
    Map<String, Object?> item,
    List<(int, Map<String, Object?>)> keep,
    List<Uint8List> datas,
    List<Uint8List> cids,
    bool hidden,
  ) {
    // The container of the earlier keys may have reached the channel: its
    // document is deleted when read (SYNC-4.3-e, SYNC-4.5-e).
    final old = item['coid'] as Uint8List?;
    if (old != null) engine.abandonOwnUpload(old);
    item['kv'] = engine.keys.currentVersion;
    final enc = ObjectEncryptor(engine.crypto);
    final files = <Map<String, Object?>>[];
    for (var i = 0; i < keep.length; i++) {
      final fk = engine.crypto.randomKey();
      try {
        final h = enc.newHeader(fk: fk, type: ObjectType.file, padded: false);
        files.add({
          't': keep[i].$1,
          // The member as queued: registered from this copy (SYNC-4.5-h).
          'm': {...keep[i].$2}..remove('c'),
          'oid': h.objectId,
          'hdr': h.encode(),
          'fk': fk.extractBytes(),
          'cid': cids[i],
          'size': datas[i].length,
          'hd': hidden,
        });
      } finally {
        fk.dispose();
      }
    }
    final cfk = engine.crypto.randomKey();
    try {
      final h = enc.newHeader(
        fk: cfk,
        type: ObjectType.container,
        padded: true,
      );
      item
        ..['files'] = files
        ..['coid'] = h.objectId
        ..['chdr'] = h.encode()
        ..['cfk'] = cfk.extractBytes()
        ..remove('inflight');
    } finally {
      cfk.dispose();
    }
  }

  /// Encrypts the nested objects and the container (CRYPTO-5.7-b,
  /// CRYPTO-5.7-d) with the keys of [item]: the same keys give the same
  /// bytes (SYNC-4.5-e).
  Future<_BuiltContainer> _buildContainer(
    Map<String, Object?> item,
    List<(int, Map<String, Object?>)> keep,
    List<Uint8List> datas,
  ) async {
    final crypto = engine.crypto;
    final enc = ObjectEncryptor(crypto);
    final files = (item['files']! as List).cast<Map<Object?, Object?>>();
    final nested = <(ContainerItem, Uint8List)>[];
    for (var i = 0; i < keep.length; i++) {
      final f = files[i];
      // The directory is built from the snapshot the registration uses
      // too (SYNC-6.5-b reads the directory without the journal).
      final mi = (f['m']! as Map).cast<String, Object?>();
      final fk = crypto.secureCopy(Uint8List.fromList(f['fk']! as Uint8List));
      try {
        final bytes = await _collect(
          enc.encrypt(
            fk: fk,
            header: ObjectHeader.decode(f['hdr']! as Uint8List),
            dataLength: datas[i].length,
            data: Stream.value(datas[i]),
          ),
        );
        nested.add((
          ContainerItem(
            objectId: f['oid']! as Uint8List,
            fk: f['fk']! as Uint8List,
            len: bytes.length,
            size: datas[i].length,
            mtime: mi['mtime']! as int,
            mime: mi['mime']! as String,
            path: mi['path'] as String?,
            cid: f['cid']! as Uint8List,
            hidden: f['hd'] == true,
          ),
          bytes,
        ));
        datas[i] = Uint8List(0); // memory: the source is not needed now
      } finally {
        fk.dispose();
      }
    }
    final plain = ContainerPlaintext.assemble(crypto, nested);
    nested.clear(); // memory: the nested objects are in [plain] now
    final cfk = crypto.secureCopy(
      Uint8List.fromList(item['cfk']! as Uint8List),
    );
    try {
      final part = await _collect(
        enc.encrypt(
          fk: cfk,
          header: ObjectHeader.decode(item['chdr']! as Uint8List),
          dataLength: plain.bytes.length,
          data: Stream.value(plain.bytes),
        ),
      );
      return _BuiltContainer(part, plain.bytes.length, plain.directory.entries);
    } finally {
      cfk.dispose();
    }
  }

  Future<Uint8List> _collect(Stream<PartChunk> chunks) async {
    final b = BytesBuilder(copy: false);
    await for (final c in chunks) {
      b.add(c.bytes);
    }
    return b.takeBytes();
  }

  /// SYNC-4.5-b, SYNC-4.5-h: queues the registration records of the
  /// uploaded container and removes the task with its members, in one
  /// transaction, however long ago the container went up.
  int _register(int id, Map<String, Object?> item) {
    final date = item['date']! as int;
    final coid = item['coid']! as Uint8List;
    final files = (item['files']! as List).cast<Map<Object?, Object?>>();
    final places = (item['places']! as List).cast<List<Object?>>();
    final containerAdd = KnownOp('object.add', {
      'object_id': coid,
      'type': ObjectType.container.code,
      'fk': item['cfk'],
      'size': item['size'],
      'mime': ContainerFormat.captionMime,
      'padded': true,
      'parts': [
        {'msg_id': item['msg'], 'part_hash': item['h']},
      ],
    });
    final records = <List<KnownOp>>[];
    var current = <KnownOp>[containerAdd];
    var cost = RecordCost()..add(containerAdd);
    final assets = <List<Object?>>[];
    for (var i = 0; i < files.length; i++) {
      final f = files[i];
      // The member as it was when the container was built: one removed
      // from the queue after the upload is still in the container and is
      // registered with the bytes uploaded (SYNC-4.5-h).
      final mi = (f['m']! as Map).cast<String, Object?>();
      final oid = f['oid']! as Uint8List;
      final pair = [
        KnownOp('object.add', {
          'object_id': oid,
          'type': ObjectType.file.code,
          'fk': f['fk'],
          'size': f['size'],
          'cid': f['cid'],
          'mime': mi['mime'],
          'padded': false,
          'parts': const <Object?>[],
          'in': {'o': coid, 'off': places[i][0], 'len': places[i][1]},
        }),
        _nodeOp(mi, oid),
      ];
      final next = cost.copy()..addAll(pair);
      if (!next.fits && current.length > 1) {
        records.add(current);
        current = [];
        cost = RecordCost();
      }
      current.addAll(pair);
      cost.addAll(pair);
      if (mi['asset'] != null) {
        assets.add([mi['asset'], f['cid'], mi['node']]);
      }
    }
    if (current.length > 1 || records.isEmpty) records.add(current);
    if (records.first.length < 2) {
      // No file left: the container stays unregistered; integrity checks
      // never adopt it either (SYNC-10-e: no entry to take).
      _dropContainerTask(id, item, unlink: false);
      return 0;
    }
    var queued = false;
    engine.transaction(() {
      // The task is still this one: another pass may have dropped it or
      // given it new keys meanwhile.
      final now = _item('upload_queue', id);
      if (now == null ||
          !bytesEqual((now['coid'] as Uint8List?) ?? Uint8List(0), coid) ||
          now['msg'] != item['msg']) {
        // Ours is sent but never registered: deleted, not an orphan. Unless
        // the other pass sent the same container (same keys): then ours is
        // only a second document, deleted once the container is registered
        // (SYNC-4.3-f), and abandoning the object would delete the part the
        // queued registration names.
        if (!_containerInUse(coid, now)) engine.abandonOwnUpload(coid);
        return;
      }
      queued = true;
      engine.enqueueRegistration(
        containerId: coid,
        msgDate: date,
        records: records,
        nowMs: nowMs(),
        sentLocal: item['sl'] as int?,
      );
      for (final a in assets) {
        engine.sql.exec(
          'INSERT OR REPLACE INTO local_assets(asset_key, cid, node_id) '
          'VALUES (?, ?, ?)',
          [a[0], a[1], engine.currentNode(a[2]! as Uint8List)],
        );
      }
      _dropContainerTask(id, item, unlink: false);
    });
    return queued ? files.length : 0;
  }
}

/// The container [coid] is still the task's ([task]: its current state)
/// or queued or registered: not abandoned.
extension on FileTransfers {
  bool _containerInUse(Uint8List coid, Map<String, Object?>? task) =>
      (task != null &&
          bytesEqual((task['coid'] as Uint8List?) ?? Uint8List(0), coid)) ||
      engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [coid]) ||
      engine.sql.exists('SELECT 1 FROM pending_groups WHERE container = ?', [
        coid,
      ]) ||
      engine.pendingOps().any(
        (o) => o.type == 'object.add' && bytesEqual(o.id('object_id'), coid),
      );
}

/// The main key, or whether the files are hidden (SYNC-10-f), changed since
/// the keys of the container were made.
final class _KeyChanged implements Exception {
  const _KeyChanged();
}

final class _BuiltContainer {
  _BuiltContainer(this.part, this.size, this.entries);

  /// The one part file of the container.
  final Uint8List part;

  /// Plaintext length without padding (`objects.size`).
  final int size;

  /// Directory entries (offsets and lengths of the nested objects).
  final List<ContainerEntry> entries;
}
