/// Whole-file uploads and downloads through the transfer queues
/// (INDEX_SYNC_SPEC.md 3.2, 4.3; docs/ARCHITECTURE.md, section 4).
///
/// Upload: parts are encrypted as a stream and sent one by one
/// (SYNC-4.3-a); `cid` comes from the same pass unless a live object of
/// the same size makes deduplication possible (SYNC-4.3-c); after a
/// restart the task goes on from the first part not sent (SYNC-4.3-d);
/// then `[object.add, node.create]` (or `node.version`) is queued.
/// Download: segments are read by range and written to the host's sink;
/// after a restart it goes on from the first segment not written.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' show min;
import 'dart:typed_data';

import '../backend/channel_backend.dart';
import '../backend/channel_errors.dart';
import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../crypto/primitives.dart';
import '../crypto/envelope.dart';
import '../crypto/errors.dart';
import '../crypto/object_cipher.dart';
import '../crypto/padme.dart';
import '../format/caption.dart';
import '../format/cbor.dart';
import '../format/container.dart';
import '../format/part_header.dart';
import '../sync/engine.dart';
import '../sync/ids.dart';
import '../sync/maintenance.dart' show SyncedSettings;
import '../sync/ops.dart';
import '../testing/crash_point.dart';
import 'local_io.dart';
import 'scheduler.dart';

part 'container_writer.dart';

/// A queued upload or download as the host sees it.
final class TransferInfo {
  const TransferInfo({
    required this.id,
    required this.upload,
    required this.priority,
    required this.done,
    required this.total,
  });
  final int id;
  final bool upload;
  final TransferPriority priority;

  /// Bytes sent or written so far, and the whole size.
  final int done;
  final int total;
}

/// Result of a finished upload.
final class UploadResult {
  const UploadResult({
    required this.nodeId,
    required this.objectId,
    required this.deduplicated,
    this.files = 1,
  });
  final Uint8List nodeId;
  final Uint8List objectId;

  /// The file referred to an existing live object (SYNC-4.3-b).
  final bool deduplicated;

  /// Files this upload queued for registration: 1, or for a container
  /// task (SYNC-4.5-b) its files, registered by the queued records rather
  /// than by one node ([nodeId] and [objectId] are then empty).
  final int files;

  static UploadResult container(int files) => UploadResult(
    nodeId: Uint8List(0),
    objectId: Uint8List(0),
    deduplicated: false,
    files: files,
  );
}

/// The source of a queued upload is gone or changed beyond repair.
final class SourceUnavailable implements Exception {
  const SourceUnavailable(this.reason);
  final String reason;
  @override
  String toString() => 'SourceUnavailable: $reason';
}

/// CBOR element limit of a queue item: local data this device wrote; a
/// container task keeps a snapshot of each of its thousands of files
/// (SYNC-4.5-e), well past the limit for data read from the channel.
const int queueItemMaxItems = 1 << 24;

/// SYNC-4.5-d: a container is downloaded whole when the files needed
/// together cover at least one in this many of its segments: about that
/// many times the traffic of reading them by range at most.
const int wholeContainerMaxExcess = 2;

final class FileTransfers {
  FileTransfers({
    required this.engine,
    required this.backend,
    required this.scheduler,
    required this.sources,
    required this.sinks,
    required this.nowMs,
    this.onProgress,
    this.readChannel,
  });

  /// Container tasks a pass is uploading now (SYNC-4.5-e).
  final Set<int> _busyContainers = {};
  final SyncEngine engine;
  final ChannelBackend backend;
  final TransferScheduler scheduler;
  final SourceResolver sources;
  final SinkOpener sinks;
  final int Function() nowMs;

  /// Called after every part or segment.
  final void Function(TransferInfo info)? onProgress;

  /// Reads the channel; whether it was read to its end (SYNC-4.5-i, item 4).
  final Future<bool> Function()? readChannel;

  // ================================================================ queue

  /// Queues an upload of local file [assetKey] as a new file [name] in
  /// [parentId] (null = root), or — with [replaceNodeId] and
  /// [baseObjectId] — as a new version of an existing file. Returns the
  /// queue id. The node id is chosen now ([nodeId]: a given one, for a
  /// file re-uploaded after a channel switch, SYNC-12.6-e), so a resumed
  /// task creates the same node.
  int enqueueUpload({
    required String assetKey,
    required String name,
    Uint8List? parentId,
    Uint8List? nodeId,
    Uint8List? replaceNodeId,
    Uint8List? baseObjectId,
    int mtimeMs = 0,
    String mime = 'application/octet-stream',
    String? path,
    TransferPriority priority = TransferPriority.interactive,
    List<KnownOp> then = const [],
    int? batch,
  }) {
    final item = <String, Object?>{
      // SYNC-4.5-f: the queue batch (one user action or backup run) whose
      // small files may share a container; see [newBatch].
      'batch': ?batch,
      'asset': assetKey,
      'name': name,
      'parent': ?parentId,
      'node': replaceNodeId ?? nodeId ?? newUuidV7(engine.crypto, nowMs()),
      'replace': replaceNodeId != null,
      'base': ?baseObjectId,
      'mtime': clampUserDateMs(mtimeMs), // SYNC-4.4-t, CRYPTO-7-e
      'mime': mime,
      'path': path ?? name,
      // The full path was given (a container directory needs it,
      // CRYPTO_SPEC.md 5.7); otherwise the writer finds it.
      if (path != null) 'xp': true,
      'prio': priority.index,
      'parts': <Object?>[],
      // SYNC-12.6-g: queued with the node operation, in the same record.
      if (then.isNotEmpty) 'then': [for (final o in then) o.toCbor()],
    };
    engine.sql.exec('INSERT INTO upload_queue(item) VALUES (?)', [
      cborEncode(item),
    ]);
    return engine.db.lastInsertRowId;
  }

  /// SYNC-4.5-f: a new queue batch for [enqueueUpload]: the uploads put
  /// by one user action (a folder, several selected files) or one backup
  /// run.
  int newBatch() {
    final n = ((engine.sql.local('upload_batch') as int?) ?? 0) + 1;
    engine.sql.setLocal('upload_batch', n);
    return n;
  }

  /// Queues a download of the current object of file [nodeId] to the
  /// host's destination [destKey]. Returns the queue id.
  int enqueueDownload({
    required Uint8List nodeId,
    required String destKey,
    TransferPriority priority = TransferPriority.interactive,
  }) {
    final n = engine.sql.one(
      'SELECT object_id FROM nodes WHERE node_id = ? AND kind = 2 '
      'AND purged = 0',
      [nodeId],
    );
    if (n == null) throw ArgumentError('no such file');
    final item = <String, Object?>{
      'node': nodeId,
      'obj': n['object_id'],
      'dest': destKey,
      'prio': priority.index,
      'written': 0,
    };
    engine.sql.exec('INSERT INTO download_queue(item) VALUES (?)', [
      cborEncode(item),
    ]);
    return engine.db.lastInsertRowId;
  }

  Map<String, Object?>? _item(String table, int id) {
    final r = engine.sql.one('SELECT item FROM $table WHERE id = ?', [id]);
    if (r == null) return null;
    return (cborDecode(r['item']! as Uint8List, maxItems: queueItemMaxItems)!
            as Map)
        .cast();
  }

  void _save(String table, int id, Map<String, Object?> item) => engine.sql
      .exec('UPDATE $table SET item = ? WHERE id = ?', [cborEncode(item), id]);

  /// Queued uploads and downloads (for the transfers screen).
  List<TransferInfo> list() => [
    for (final (table, upload) in [
      ('upload_queue', true),
      ('download_queue', false),
    ])
      for (final r in engine.sql.select(
        'SELECT id, item FROM $table ORDER BY id',
      ))
        _info(
          r['id']! as int,
          upload,
          (cborDecode(r['item']! as Uint8List, maxItems: queueItemMaxItems)!
                  as Map)
              .cast(),
        ),
  ];

  TransferInfo _info(int id, bool upload, Map<String, Object?> item) {
    if (item['kind'] == 'container') {
      // SYNC-4.5-b: one container upload; its files are queued in it.
      final total = (item['size'] as int?) ?? 0;
      return TransferInfo(
        id: id,
        upload: true,
        priority: TransferPriority.values[item['prio']! as int],
        done: item['msg'] != null ? total : 0,
        total: total,
      );
    }
    final total = upload
        ? (item['size'] as int?) ?? 0
        : (item['size'] as int?) ?? 0;
    final done = upload
        ? ((item['parts']! as List).length *
                  ObjectFormat.chunksPerPart *
                  ObjectFormat.chunkSize)
              .clamp(0, total)
        : item['written']! as int;
    return TransferInfo(
      id: id,
      upload: upload,
      priority: TransferPriority.values[item['prio']! as int],
      done: done,
      total: total,
    );
  }

  /// Ids of queued uploads, in order.
  List<int> pendingUploads() => [
    for (final r in engine.sql.select(
      'SELECT id FROM upload_queue ORDER BY id',
    ))
      r['id']! as int,
  ];

  List<int> pendingDownloads() => [
    for (final r in engine.sql.select(
      'SELECT id FROM download_queue ORDER BY id',
    ))
      r['id']! as int,
  ];

  /// Runs every queued transfer the network allows now (uploads first,
  /// through the scheduler); a backup task held for Wi-Fi stays queued and
  /// is not waited for. Returns how many finished (files: a container task
  /// counts its files, SYNC-4.5-b); a task that fails stays
  /// queued. Without [uploads] only downloads run (SYNC-13-c: the account
  /// holds writes).
  Future<int> runAll({bool uploads = true}) async {
    var n = await _runOnce(uploads: uploads);
    // Once: what is split yet again waits in the queue for the next run.
    if (_splitAgain) {
      _splitAgain = false;
      n += await _runOnce(uploads: uploads);
    }
    return n;
  }

  Future<int> _runOnce({required bool uploads}) async {
    bool allowedNow(String table, int id) {
      final item = _item(table, id);
      return item != null &&
          scheduler.allowed(TransferPriority.values[item['prio']! as int]);
    }

    // SYNC-4.5-f: small files of a batch go into containers first.
    var n = uploads ? await _packSmallFiles() : 0;
    final downloads = [
      for (final id in pendingDownloads())
        if (allowedNow('download_queue', id)) id,
    ];
    final whole = _wholeContainers(downloads);
    final together = {for (final ids in whole) ...ids};
    final futures = <Future<int>>[
      if (uploads)
        for (final id in pendingUploads())
          if (allowedNow('upload_queue', id) && !_inContainer(id))
            _count(() async => (await runUpload(id))?.files ?? 0),
      for (final id in downloads)
        if (!together.contains(id))
          _count(() async => await runDownload(id) ? 1 : 0),
      // Last: with a free slot the first in line starts at once, and a single
      // file is quicker.
      for (final ids in whole) _count(() => _runContainerDownload(ids)),
    ];
    for (final k in await Future.wait(futures)) {
      n += k;
    }
    return n;
  }

  /// SYNC-13-c: runs the first upload the network allows now, alone (the
  /// probe of a restricted account). Returns whether it finished; a
  /// refused upload stays queued with the parts it sent.
  Future<bool> runProbeUpload() async {
    for (final id in pendingUploads()) {
      final item = _item('upload_queue', id);
      if (item == null) continue;
      if (!scheduler.allowed(TransferPriority.values[item['prio']! as int])) {
        continue;
      }
      return _guard(() async => (await runUpload(id)) != null);
    }
    return false;
  }

  /// SYNC-10-f: a container task was given up, its files are packed again.
  var _splitAgain = false;

  /// A file queued inside a container task: uploaded by that task.
  bool _inContainer(int id) => _item('upload_queue', id)?['c'] != null;

  Future<int> _count(Future<int> Function() f) async {
    try {
      return await f();
    } on ChannelException {
      return 0;
    } on SourceUnavailable {
      return 0;
    }
  }

  Future<bool> _guard(Future<bool> Function() f) async {
    try {
      return await f();
    } on ChannelException {
      return false;
    } on SourceUnavailable {
      return false;
    }
  }

  // =============================================================== upload

  /// Runs upload [id] (scheduled by its priority). Returns null if the task
  /// is no longer queued.
  Future<UploadResult?> runUpload(int id) async {
    final item = _item('upload_queue', id);
    if (item == null) return null;
    final prio = TransferPriority.values[item['prio']! as int];
    return scheduler.run(prio, () => _upload(id));
  }

  Future<UploadResult?> _upload(int id) async {
    final item = _item('upload_queue', id);
    if (item == null) return null;
    if (item['kind'] == 'container') {
      // SYNC-4.5-b: the files are registered by queued records; there is
      // no single result.
      return UploadResult.container(await _uploadContainer(id));
    }
    final c = item['c'] as int?;
    if (c != null) return UploadResult.container(await _uploadContainer(c));
    final src = sources(item['asset']! as String);
    if (src == null) throw const SourceUnavailable('source is gone');
    final length = src.length;

    if (item['oid'] != null && item['size'] != length) {
      // SYNC-4.3-d: the source changed; start over with a new object.
      _restart(item);
    }

    if (item['oid'] == null) {
      item['size'] = length;
      // SYNC-4.3-c: a second pass only when deduplication is possible.
      final (live, cid) = await _dedupTarget(item, src, length);
      if (cid != null) item['cid'] = cid;
      if (live != null) return _finishDedup(id, item, live);
      _startObject(item);
      _save('upload_queue', id, item);
    }
    try {
      return await _sendParts(id, item, src);
    } on _SourceChanged {
      _restart(item);
      _save('upload_queue', id, item);
      return _upload(id);
    }
  }

  /// SYNC-4.3-b, SYNC-4.3-c: the live object with the content of [src]
  /// ([size] bytes), if any, and the content id when it was computed now.
  /// A content id computed earlier for this item at the same source size
  /// (`pcid`, `pcs`) is only a hint: when it names no live object the
  /// source is not read again; when it does, the id is computed anew (the
  /// source may have changed at the same size). The caller saves [item].
  Future<(Uint8List?, Uint8List?)> _dedupTarget(
    Map<String, Object?> item,
    LocalSource src,
    int size,
  ) async {
    if (!_liveObjectOfSize(size)) return (null, null);
    final hint = item['pcs'] == size ? item['pcid'] as Uint8List? : null;
    if (hint != null && _liveObjectByCid(hint) == null) return (null, null);
    final cid = await contentId(src.open());
    item
      ..['pcid'] = cid
      ..['pcs'] = size;
    return (_liveObjectByCid(cid), cid);
  }

  Future<Uint8List> contentId(Stream<List<int>> data) =>
      engine.crypto.blake2bStream(data, key: engine.keys.dupKey);

  bool _liveObjectOfSize(int size) => engine.sql.exists(
    'SELECT 1 FROM objects WHERE state = 0 AND type = 1 AND size = ? '
    'AND cid IS NOT NULL',
    [size],
  );

  Uint8List? _liveObjectByCid(Uint8List cid) =>
      engine.sql.one(
            'SELECT object_id FROM objects WHERE state = 0 AND type = 1 '
            'AND cid = ? '
            'ORDER BY object_id LIMIT 1',
            [cid],
          )?['object_id']
          as Uint8List?;

  void _restart(Map<String, Object?> item) {
    // Parts sent under the abandoned key are of no object: own channel
    // messages, deleted so they are never adopted as orphans (SYNC-10-b).
    final sent = [
      for (final p in (item['parts'] as List?) ?? const [])
        (p as Map)['m']! as int,
    ];
    if (sent.isNotEmpty) engine.queuePartDeletions(sent);
    // A part whose send may have arrived without its message id: its
    // document is deleted when read (SYNC-4.3-e).
    final oid = item['oid'] as Uint8List?;
    if (oid != null) engine.abandonOwnUpload(oid);
    item
      ..remove('inflight')
      ..remove('oid')
      ..remove('hdr')
      ..remove('fk')
      ..remove('cid')
      ..remove('size')
      ..['parts'] = <Object?>[];
  }

  void _startObject(Map<String, Object?> item) {
    final fk = engine.crypto.randomKey();
    try {
      final header = ObjectEncryptor(engine.crypto)
          .newHeader(fk: fk, type: ObjectType.file, padded: false);
      item['oid'] = header.objectId;
      item['hdr'] = header.encode();
      item['fk'] = fk.extractBytes();
    } finally {
      fk.dispose();
    }
  }

  UploadResult _finishDedup(
    int id,
    Map<String, Object?> item,
    Uint8List objectId,
  ) {
    final node = item['node']! as Uint8List;
    final ops = [_nodeOp(item, objectId)];
    _complete(id, item, ops, objectId);
    return UploadResult(nodeId: node, objectId: objectId, deduplicated: true);
  }

  KnownOp _nodeOp(Map<String, Object?> item, Uint8List objectId) {
    final node = item['node']! as Uint8List;
    final mtime = item['mtime']! as int;
    if (item['replace'] == true) {
      return KnownOp('node.version', {
        'node_id': node,
        'object_id': objectId,
        'base_object_id': item['base'] ?? objectId,
        'modified_at': mtime,
      });
    }
    return KnownOp('node.create', {
      'node_id': node,
      'parent_id': item['parent'],
      'kind': 2,
      'name': item['name'],
      'object_id': objectId,
      'modified_at': mtime,
    });
  }

  void _complete(
    int id,
    Map<String, Object?> item,
    List<KnownOp> ops,
    Uint8List objectId,
  ) {
    // One transaction: a crash in between must not queue the operations
    // twice (a second node.version would make a false conflict).
    final then = [
      for (final o in (item['then'] as List?) ?? const [])
        Op.fromCbor(o) as KnownOp,
    ];
    engine.transaction(() {
      engine.enqueue([...ops, ...then], nowMs: nowMs());
      engine.sql.exec('DELETE FROM upload_queue WHERE id = ?', [id]);
      // Local source of the node: «Освободить место», re-upload of a lost
      // object and the dedup re-check (SYNC-4.3-b, 7.3-b).
      engine.sql.exec(
        'INSERT OR REPLACE INTO local_assets(asset_key, cid, node_id) '
        'VALUES (?, ?, ?)',
        [
          item['asset'],
          item['cid'],
          engine.currentNode(item['node']! as Uint8List),
        ],
      );
    });
  }

  Future<UploadResult> _sendParts(
    int id,
    Map<String, Object?> item,
    LocalSource src,
  ) async {
    final header = ObjectHeader.decode(item['hdr']! as Uint8List);
    final objectId = header.objectId;
    final size = item['size']! as int;
    final layout = ObjectLayout(size);
    final parts = (item['parts']! as List).cast<Map<Object?, Object?>>();
    final rawFk = item['fk']! as Uint8List;
    // SYNC-4.3-c: cid from the same pass when it is not known yet.
    var cid = item['cid'] as Uint8List?;
    final tee = cid == null ? _CidTee(this) : null;
    try {
      // SYNC-4.3-d: a resumed task first re-encrypts the parts already
      // sent (no network) and compares their part_hash: a source edited in
      // place with the same size starts over instead of mixing contents.
      // The cid of those bytes comes from this pass.
      for (var p = 0; p < parts.length; p++) {
        final hash = await _rehashPart(
          header: header,
          rawFk: rawFk,
          layout: layout,
          part: p,
          src: src,
          size: size,
          tee: tee,
        );
        if (!bytesEqual(hash, parts[p]['h']! as Uint8List)) {
          throw const _SourceChanged();
        }
      }
      while (parts.length < layout.partCount) {
        final p = parts.length;
        // SYNC-4.3-e (INVARIANTS rule 5): an earlier attempt at this part
        // may have reached Telegram. Encrypting it again with the same key
        // and nonces is safe only over the same plaintext: the hashes of
        // the blocks it streamed are compared, otherwise a new object.
        final inflight = item['inflight'] as Map?;
        engine.noteOwnUpload(objectId, rawFk);
        if (inflight != null && inflight['p'] == p) {
          if (_sealedUnderOlderKey(item, objectId)) {
            throw const _SourceChanged();
          }
          final hs = (inflight['hs']! as List).cast<Uint8List>();
          if (!await _sameBlocks(src, p, size, hs)) {
            throw const _SourceChanged();
          }
        } else {
          item['inflight'] = {'p': p, 'hs': <Uint8List>[]};
          _save('upload_queue', id, item);
        }
        final partStart = nowMs();
        final (sent, hash, kv) = await scheduler.request(
          () => _sendPart(
            header: header,
            rawFk: rawFk,
            layout: layout,
            part: p,
            src: src,
            size: size,
            item: item,
            tee: tee,
            sealing: (version) {
              // The scheduler repeats a send too.
              if (_sealedUnderOlderKey(item, objectId)) {
                throw const _SourceChanged();
              }
              item['inflight'] = {...item['inflight']! as Map, 'v': version};
              _save('upload_queue', id, item);
            },
            record: (hs) {
              final prior = ((item['inflight'] as Map?)?['hs'] as List?) ?? [];
              // Each block is compared with the earlier attempt BEFORE it is
              // encrypted: the file may change after [_sameBlocks] (review
              // H1). A mismatch aborts the send; nothing of it went out.
              final i = hs.length - 1;
              if (i < prior.length &&
                  !bytesEqual(hs[i], prior[i] as Uint8List)) {
                throw const _SourceChanged();
              }
              // A resend never shortens the list: blocks streamed by the
              // earlier attempt stay covered (they were checked equal).
              if (hs.length < prior.length) return;
              item['inflight'] = {...item['inflight']! as Map, 'hs': hs};
              _save('upload_queue', id, item);
            },
          ),
        );
        parts.add({'m': sent.id, 'h': hash, 'k': kv});
        item['parts'] = parts;
        item.remove('inflight');
        engine.recordOwnPart(objectId, p, sent.id, kv);
        _save('upload_queue', id, item);
        _traffic(upload: true, bytes: layout.partLength(p));
        onProgress?.call(_info(id, true, item));
        await scheduler.pace(
          upload: true,
          bytes: layout.partLength(p),
          startedMs: partStart,
        );
      }
      cid = tee != null ? await tee.finish() : cid;
    } finally {
      tee?.cancel();
    }
    if (cid == null) {
      if (src.length != size) throw const _SourceChanged();
      cid = await contentId(src.open());
    }
    item['cid'] = cid;
    final add = KnownOp('object.add', {
      'object_id': objectId,
      'type': ObjectType.file.code,
      'fk': rawFk,
      'size': size,
      'cid': cid,
      'mime': item['mime'],
      'padded': false,
      'parts': [
        for (final p in parts) {'msg_id': p['m'], 'part_hash': p['h']},
      ],
    });
    _complete(id, item, [add, _nodeOp(item, objectId)], objectId);
    return UploadResult(
      nodeId: item['node']! as Uint8List,
      objectId: objectId,
      deduplicated: false,
    );
  }

  /// SYNC-4.3-g, item 3: the first part may be in the channel under an older
  /// key, and nothing else would tell that this object is old: it gets new
  /// keys. Once a part has its message id, `own_parts` tells.
  bool _sealedUnderOlderKey(Map<String, Object?> item, Uint8List objectId) {
    final v = (item['inflight'] as Map?)?['v'] as int?;
    return v != null &&
        v < engine.keys.currentVersion &&
        (item['parts']! as List).isEmpty &&
        !engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [
          objectId,
        ]);
  }

  /// Encrypts and sends part [part]. The part hash, and with [tee] the
  /// `cid`, are computed from the same stream (one pass, SYNC-4.3-c).
  /// The last value is the key version the caption was sealed with (of the
  /// last call): the key may change while the bytes go up (CRYPTO-4.5-g).
  Future<(SentMessage, Uint8List, int)> _sendPart({
    required ObjectHeader header,
    required Uint8List rawFk,
    required ObjectLayout layout,
    required int part,
    required LocalSource src,
    required int size,
    required Map<String, Object?> item,
    required _CidTee? tee,
    required void Function(int version) sealing,
    required void Function(List<Uint8List> blockHashes) record,
  }) async {
    if (src.length != size) throw const _SourceChanged();
    const partBytes = ObjectFormat.chunksPerPart * ObjectFormat.chunkSize;
    final offset = part * partBytes;
    final end = offset + partBytes < size ? offset + partBytes : size;
    final crypto = engine.crypto;
    final fk = crypto.secureCopy(Uint8List.fromList(rawFk));
    final hashIn = StreamController<List<int>>();
    final hashF = crypto.blake2bStream(hashIn.stream);
    var pos = offset;
    final data = _recordAhead(
      src.open(offset).map((b) {
        tee?.feed(pos, b, end);
        pos += b.length;
        return b;
      }),
      offset: offset,
      end: end,
      record: record,
    );
    final it = StreamIterator(
      ObjectEncryptor(crypto).encrypt(
        fk: fk,
        header: header,
        dataLength: size,
        data: data,
        fromPart: part,
      ),
    );
    var sentBytes = 0;
    Stream<List<int>> bytesOfPart() async* {
      while (sentBytes < layout.partLength(part) && await it.moveNext()) {
        final c = it.current;
        if (c.partIndex != part) break;
        hashIn.add(c.bytes);
        sentBytes += c.bytes.length;
        yield c.bytes;
      }
    }

    try {
      Uint8List? hash;
      var kv = engine.keys.currentVersion;
      final sent = await backend.sendPart(
        partFileName(header.objectId, part),
        layout.partLength(part),
        bytesOfPart(),
        caption: () async {
          await hashIn.close();
          hash = await hashF;
          kv = engine.keys.currentVersion;
          sealing(kv);
          return _caption(
            header: header,
            rawFk: rawFk,
            layout: layout,
            part: part,
            size: size,
            item: item,
            partHash: hash!,
          );
        },
      );
      return (sent, hash ?? await hashF, kv);
    } finally {
      await it.cancel();
      fk.dispose();
      if (!hashIn.isClosed) unawaited(hashIn.close());
    }
  }

  /// SYNC-4.3-e: the plaintext of a part is recorded block by block
  /// ([inflightBlock] bytes, keyed BLAKE2b-256) BEFORE the block enters
  /// encryption, in the same pass as the upload (SYNC-4.3-c): every byte
  /// that can reach Telegram is covered by a stored hash. Bytes past the
  /// end of the part (read ahead by the encryptor, never sent) pass as is.
  Stream<List<int>> _recordAhead(
    Stream<List<int>> data, {
    required int offset,
    required int end,
    required void Function(List<Uint8List>) record,
  }) async* {
    final hashes = <Uint8List>[];
    var pos = offset;
    final buf = BytesBuilder(copy: true);
    Future<Uint8List> flush() async {
      final block = buf.takeBytes();
      hashes.add(await _blockHash(block));
      record(List.of(hashes));
      return block;
    }

    await for (final b in data) {
      var piece = b;
      while (piece.isNotEmpty) {
        if (pos >= end) {
          yield piece;
          break;
        }
        final room = inflightBlock - buf.length;
        final inPart = end - pos;
        final take = [
          piece.length,
          room,
          inPart,
        ].reduce((x, y) => x < y ? x : y);
        buf.add(piece.sublist(0, take));
        pos += take;
        piece = piece.sublist(take);
        if (buf.length == inflightBlock || pos == end) yield await flush();
      }
    }
    if (buf.isNotEmpty) yield await flush();
  }

  Future<Uint8List> _blockHash(List<int> block) =>
      engine.crypto.blake2bStream(Stream.value(block), key: engine.keys.dupKey);

  /// SYNC-4.3-e: whether the first `hashes.length` blocks of part [part]
  /// read now as they were recorded (read only on resume).
  Future<bool> _sameBlocks(
    LocalSource src,
    int part,
    int size,
    List<Uint8List> hashes,
  ) async {
    if (hashes.isEmpty) return true; // nothing of it was streamed
    if (src.length != size) return false;
    const partBytes = ObjectFormat.chunksPerPart * ObjectFormat.chunkSize;
    final offset = part * partBytes;
    final end = offset + partBytes < size ? offset + partBytes : size;
    final it = StreamIterator(src.open(offset));
    final buf = BytesBuilder(copy: true);
    var pos = offset;
    var i = 0;
    try {
      while (i < hashes.length && await it.moveNext()) {
        var piece = it.current;
        while (piece.isNotEmpty && i < hashes.length) {
          final blockEnd = offset + (i + 1) * inflightBlock < end
              ? offset + (i + 1) * inflightBlock
              : end;
          final take = piece.length < blockEnd - pos
              ? piece.length
              : blockEnd - pos;
          buf.add(piece.sublist(0, take));
          pos += take;
          piece = piece.sublist(take);
          if (pos == blockEnd) {
            if (!bytesEqual(await _blockHash(buf.takeBytes()), hashes[i])) {
              return false;
            }
            i++;
          }
        }
      }
    } finally {
      await it.cancel();
    }
    return i == hashes.length;
  }

  /// The part_hash of part [part] as encryption gives it now (encryption is
  /// deterministic for the stored FK and header), without sending.
  Future<Uint8List> _rehashPart({
    required ObjectHeader header,
    required Uint8List rawFk,
    required ObjectLayout layout,
    required int part,
    required LocalSource src,
    required int size,
    required _CidTee? tee,
  }) async {
    if (src.length != size) throw const _SourceChanged();
    const partBytes = ObjectFormat.chunksPerPart * ObjectFormat.chunkSize;
    final offset = part * partBytes;
    final end = offset + partBytes < size ? offset + partBytes : size;
    final crypto = engine.crypto;
    final fk = crypto.secureCopy(Uint8List.fromList(rawFk));
    var pos = offset;
    final data = src.open(offset).map((b) {
      tee?.feed(pos, b, end);
      pos += b.length;
      return b;
    });
    final chunks = StreamController<List<int>>();
    final hashF = crypto.blake2bStream(chunks.stream);
    try {
      var got = 0;
      await for (final c in ObjectEncryptor(crypto).encrypt(
        fk: fk,
        header: header,
        dataLength: size,
        data: data,
        fromPart: part,
      )) {
        if (c.partIndex != part) break;
        chunks.add(c.bytes);
        got += c.bytes.length;
        if (got >= layout.partLength(part)) break;
      }
    } finally {
      fk.dispose();
      await chunks.close();
    }
    return hashF;
  }

  /// The sealed caption of a part (CRYPTO-7-a/b) with its own `part_hash`
  /// (CRYPTO-5.3-c). `cid` is absent from captions sent before it is known
  /// (CRYPTO-7-c).
  String _caption({
    required ObjectHeader header,
    required Uint8List rawFk,
    required ObjectLayout layout,
    required int part,
    required int size,
    required Map<String, Object?> item,
    required Uint8List partHash,
  }) {
    final c = Caption(
      objectId: header.objectId,
      type: ObjectType.file,
      partIndex: part,
      partCount: layout.partCount,
      size: size,
      mtime: item['mtime']! as int,
      mime: item['mime']! as String,
      partHash: partHash,
      fk: rawFk,
      cid: item['cid'] as Uint8List?,
      path: item['path'] as String?,
      hidden: _destHidden([item]).single, // SYNC-10-f: anew for each part
    );
    return EnvelopeCodec(engine.crypto, engine.keys).sealCaption(
      objectId: header.objectId,
      partIndex: part,
      plaintext: c.encode(),
    );
  }

  // ============================================================= download

  /// Runs download [id]. Returns false if it is no longer queued.
  Future<bool> runDownload(int id) async {
    final item = _item('download_queue', id);
    if (item == null) return false;
    final prio = TransferPriority.values[item['prio']! as int];
    return scheduler.run(prio, () => _download(id));
  }

  Future<bool> _download(int id) async {
    final item = _item('download_queue', id);
    if (item == null) return false;
    final o = engine.sql.one('SELECT * FROM objects WHERE object_id = ?', [
      item['obj'],
    ]);
    if (o == null || o['state'] != 0) {
      throw const ChannelNotFound('object is not available');
    }
    final size = o['size']! as int;
    item['size'] = size;
    if (o['container'] != null) return _downloadNested(id, item, o);
    final msgIds = (cborDecode(o['part_msg_ids']! as Uint8List)! as List)
        .cast<int>();
    final written = item['written']! as int;
    final sink = await sinks(item['dest']! as String, resumeAt: written);
    final fk = engine.crypto.secureCopy(
      Uint8List.fromList(o['fk']! as Uint8List),
    );
    final hashes = (cborDecode(o['part_hashes']! as Uint8List)! as List)
        .cast<Uint8List>();
    final verified = {...((item['okParts'] as List?) ?? const []).cast<int>()};
    final parts = HashedPartSource(
      engine.crypto,
      _BackendParts(backend, scheduler, msgIds),
      hashes,
      msgIds.length,
      verified: verified,
      onVerified: (p) => item['okParts'] = (verified.toList()..sort()),
      onRefill: (n) => _traffic(upload: false, bytes: n),
    );
    ObjectReader? reader;
    try {
      reader = await ObjectReader.open(
        crypto: engine.crypto,
        fk: fk,
        source: parts,
        dataLength: size,
        partCount: msgIds.length,
        expectedObjectId: item['obj']! as Uint8List,
        expectedType: ObjectType.fromCode(o['type']! as int),
      );
      var pos = written;
      const step = ObjectFormat.chunkSize;
      while (pos < size) {
        final end = pos + step < size ? pos + step : size;
        final segStart = nowMs();
        final b = BytesBuilder(copy: false);
        await for (final c in reader.readRange(pos, end)) {
          b.add(c);
        }
        await sink.write(pos, b.takeBytes());
        final got = end - pos;
        _traffic(upload: false, bytes: got);
        pos = end;
        item['written'] = pos;
        _save('download_queue', id, item);
        onProgress?.call(_info(id, false, item));
        await scheduler.pace(upload: false, bytes: got, startedMs: segStart);
      }
      await reader.verifyTail();
      // CRYPTO-5.3-c (review B2): every part against its part_hash before
      // the result is final.
      await parts.verifyAll();
      await sink.finish(size);
      engine.sql.exec('DELETE FROM download_queue WHERE id = ?', [id]);
      return true;
    } finally {
      reader?.close();
      parts.close();
      fk.dispose();
      await sink.close();
    }
  }

  /// Containers (hex ids) whose whole download broke off or did not match
  /// `part_hash`: their files are read by range until the profile is opened
  /// again (SYNC-4.5-d).
  final Set<String> _rangeOnly = {};

  /// SYNC-4.5-d: the downloads of [ids] to take by one download of their
  /// container: at least two files of one priority whose ranges cover enough
  /// of its segments ([wholeContainerMaxExcess]). The others are read by
  /// range.
  List<List<int>> _wholeContainers(List<int> ids) {
    final groups = <String, List<int>>{};
    final segments = <String, Set<int>>{};
    final sizes = <String, int>{};
    for (final id in ids) {
      final item = _item('download_queue', id)!;
      final o = engine.sql.one(
        'SELECT o.container, o.container_off, o.container_len, c.size '
        'FROM objects o JOIN objects c ON c.object_id = o.container '
        'WHERE o.object_id = ? AND o.state = 0 AND c.state != 3',
        [item['obj']],
      );
      if (o == null) continue;
      final box = hexOf(o['container']! as Uint8List);
      if (_rangeOnly.contains(box)) continue;
      final key = '$box ${item['prio']}';
      final off = o['container_off']! as int;
      final end = off + (o['container_len']! as int) - 1;
      groups.putIfAbsent(key, () => []).add(id);
      sizes[key] = o['size']! as int;
      segments.putIfAbsent(key, () => {}).addAll([
        for (
          var s = off ~/ ObjectFormat.chunkSize;
          s <= end ~/ ObjectFormat.chunkSize;
          s++
        )
          s,
      ]);
    }
    return [
      for (final MapEntry(:key, value: ids) in groups.entries)
        if (ids.length > 1 &&
            segments[key]!.length * wholeContainerMaxExcess >=
                ObjectLayout(paddedTotalLength(sizes[key]!)).chunkCount)
          ids,
    ];
  }

  /// SYNC-4.5-d: runs the downloads [ids] (one container, one priority) as
  /// one task. While it waited for a slot, files may have been written or
  /// moved (SYNC-7.3-d): how they are downloaded is decided again. Returns
  /// how many finished.
  Future<int> _runContainerDownload(List<int> ids) {
    final prio = TransferPriority
        .values[_item('download_queue', ids.first)!['prio']! as int];
    return scheduler.run(prio, () async {
      final left = [
        for (final id in ids)
          if (_item('download_queue', id) != null) id,
      ];
      final groups = _wholeContainers(left);
      final together = {for (final g in groups) ...g};
      return _each([
        for (final g in groups) () => _downloadContainer(g, prio),
        for (final id in left)
          if (!together.contains(id)) () => _downloadHeld(id, prio),
      ]);
    });
  }

  /// Runs [tasks] one by one. As with separate downloads, one that fails
  /// does not stop the others; the first failure that [_count] does not
  /// take is reported at the end.
  Future<int> _each(List<Future<int> Function()> tasks) async {
    var n = 0;
    (Object, StackTrace)? failed;
    for (final t in tasks) {
      try {
        n += await _count(t);
      } catch (e, st) {
        failed ??= (e, st);
      }
    }
    if (failed != null) Error.throwWithStackTrace(failed.$1, failed.$2);
    return n;
  }

  /// Download [id] inside a slot already taken: stays queued when the
  /// network no longer allows [prio].
  Future<int> _downloadHeld(int id, TransferPriority prio) async =>
      scheduler.allowed(prio) && await _download(id) ? 1 : 0;

  /// Downloads [ids] with their container (SYNC-4.5-d). A container that
  /// does not match its `part_hash` is dropped, its files are read by range,
  /// and the mismatch is reported.
  Future<int> _downloadContainer(List<int> ids, TransferPriority prio) async {
    // The rows as they are before the download: a file that moves to
    // another container meanwhile (SYNC-7.3-d) is still in these bytes. The
    // task may have waited for another container of its slot.
    final rows = <int, Map<String, Object?>>{};
    for (final id in ids) {
      final item = _item('download_queue', id);
      if (item == null) continue;
      rows[id] = engine.sql.one('SELECT * FROM objects WHERE object_id = ?', [
        item['obj'],
      ])!;
    }
    if (rows.isEmpty) return 0;
    final boxId = rows.values.first['container']! as Uint8List;
    final c = engine.sql.one('SELECT * FROM objects WHERE object_id = ?', [
      boxId,
    ])!;
    final cfk = engine.crypto.secureCopy(
      Uint8List.fromList(c['fk']! as Uint8List),
    );
    final parts = _WholeParts(
      this,
      (cborDecode(c['part_msg_ids']! as Uint8List)! as List).cast<int>(),
      prio,
    );
    final WholeContainer box;
    try {
      box = await WholeContainer.read(
        engine.crypto,
        source: parts,
        containerObjectId: boxId,
        containerFk: cfk,
        containerSize: c['size']! as int,
        partHash:
            (cborDecode(c['part_hashes']! as Uint8List)! as List).single
                as Uint8List,
      );
    } catch (e) {
      if (parts.started) _rangeOnly.add(hexOf(boxId));
      if (e is! MnemosCryptoException) rethrow;
      return await _each([
        () => throw e,
        for (final id in rows.keys) () => _downloadHeld(id, prio),
      ]);
    } finally {
      cfk.dispose();
    }
    return _each([
      for (final MapEntry(key: id, value: o) in rows.entries)
        () async {
          final item = _item('download_queue', id);
          if (item == null) return 0;
          final file = await box.file(
            engine.crypto,
            off: o['container_off']! as int,
            len: o['container_len']! as int,
            objectId: o['object_id']! as Uint8List,
            fk: o['fk']! as Uint8List,
            size: o['size']! as int,
          );
          await _writeNested(id, item, file);
          return 1;
        },
    ]);
  }

  /// Writes a checked file of a container and takes download [id] off the
  /// queue.
  Future<void> _writeNested(
    int id,
    Map<String, Object?> item,
    ContainedFile file,
  ) async {
    final size = file.data.length;
    final sink = await sinks(item['dest']! as String, resumeAt: 0);
    try {
      await sink.write(0, file.data);
      await sink.finish(size);
      item
        ..['size'] = size
        ..['written'] = size;
      engine.sql.exec('DELETE FROM download_queue WHERE id = ?', [id]);
      onProgress?.call(_info(id, false, item));
    } finally {
      await sink.close();
    }
  }

  /// SYNC-4.5-d: a file in a container is read by a range of the
  /// container's segments (CRYPTO-5.7-f) and checked as a nested object
  /// (CRYPTO-5.7-d); the rest of the container is not downloaded. Small
  /// files (SYNC-4.5-a): written at once, no resumption inside.
  Future<bool> _downloadNested(
    int id,
    Map<String, Object?> item,
    Map<String, Object?> o,
  ) async {
    final c = engine.sql.one('SELECT * FROM objects WHERE object_id = ?', [
      o['container'],
    ]);
    if (c == null || c['state'] == 3) {
      throw const ChannelNotFound('container is not available');
    }
    final msgIds = (cborDecode(c['part_msg_ids']! as Uint8List)! as List)
        .cast<int>();
    final size = o['size']! as int;
    final cfk = engine.crypto.secureCopy(
      Uint8List.fromList(c['fk']! as Uint8List),
    );
    final ContainedFile file;
    try {
      file = await readContainedFile(
        engine.crypto,
        source: _BackendParts(backend, scheduler, msgIds),
        containerObjectId: c['object_id']! as Uint8List,
        containerFk: cfk,
        containerSize: c['size']! as int,
        off: o['container_off']! as int,
        len: o['container_len']! as int,
        objectId: o['object_id']! as Uint8List,
        fk: o['fk']! as Uint8List,
        size: size,
      );
    } finally {
      cfk.dispose();
    }
    _traffic(upload: false, bytes: file.nestedBytes.length);
    await _writeNested(id, item, file);
    return true;
  }

  // ============================================================== traffic

  void _traffic({required bool upload, required int bytes}) {
    final day = nowMs() ~/ 86400000;
    engine.sql.exec(
      'INSERT INTO traffic_stats(day, network, direction, bytes) '
      'VALUES (?, ?, ?, ?) ON CONFLICT(day, network, direction) '
      'DO UPDATE SET bytes = bytes + excluded.bytes',
      [day, scheduler.network.index, upload ? 1 : 0, bytes],
    );
  }

  /// Bytes by network type over the last [days] days (for warnings).
  Map<NetworkType, int> trafficSince(int days) {
    final from = nowMs() ~/ 86400000 - days + 1;
    final out = <NetworkType, int>{};
    for (final r in engine.sql.select(
      'SELECT network, sum(bytes) AS b FROM traffic_stats WHERE day >= ? '
      'GROUP BY network',
      [from],
    )) {
      out[NetworkType.values[r['network']! as int]] = r['b']! as int;
    }
    return out;
  }

  // ============================================================ SYNC-4.3-b

  /// After own records are applied: files whose object went away (a dedup
  /// reference that lost the race with GC, or any lost object) and that
  /// have a local source are queued again as new versions (7.3-b), also the
  /// versions of an open conflict. The source is the one with the lost
  /// content; for a current version without it, the last one of the file.
  /// Not again once the content came back as a conflict copy (5.4): the
  /// version of the conflict stays lost then.
  /// Returns the queue ids.
  List<int> requeueLost() {
    final out = <int>[];
    for (final r in engine.sql.select(
      'SELECT n.node_id, o.object_id, o.cid, n.name, n.modified_at, '
      'n.object_id = o.object_id AS current, '
      '(SELECT a.asset_key FROM local_assets a WHERE a.cid = o.cid OR '
      'a.node_id = n.node_id AND n.object_id = o.object_id '
      'ORDER BY coalesce(a.cid = o.cid, 0) DESC, '
      'coalesce(a.node_id = n.node_id, 0) DESC, a.rowid DESC LIMIT 1) '
      'AS asset_key '
      'FROM (SELECT node_id, object_id FROM nodes UNION '
      'SELECT node_id, object_id FROM conflicts) l '
      'JOIN objects o ON o.object_id = l.object_id '
      'JOIN nodes n ON n.node_id = l.node_id '
      'WHERE n.kind = 2 AND n.purged = 0 AND o.state = 3 AND '
      '(n.object_id = o.object_id OR NOT EXISTS (SELECT 1 FROM versions v '
      'JOIN objects g ON g.object_id = v.object_id WHERE '
      'v.node_id = n.node_id AND g.cid = o.cid AND g.state = 0)) '
      'ORDER BY n.node_id',
    )) {
      final asset = r['asset_key'] as String?;
      if (asset == null) continue;
      if (r['current'] != 1 && _conflictCopy(r['node_id'], r['cid'])) continue;
      final queued = engine.sql
          .select('SELECT item FROM upload_queue')
          .any(
            (q) =>
                ((cborDecode(q['item']! as Uint8List)! as Map)['asset']) ==
                asset,
          );
      if (queued || sources(asset) == null) continue;
      out.add(
        enqueueUpload(
          assetKey: asset,
          name: r['name']! as String,
          replaceNodeId: r['node_id']! as Uint8List,
          baseObjectId: r['object_id']! as Uint8List,
          mtimeMs: (r['modified_at'] as int?) ?? 0,
          priority: TransferPriority.backup,
        ),
      );
    }
    return out;
  }

  /// Whether apply made a conflict copy of file [node] with content [cid].
  bool _conflictCopy(Object? node, Object? cid) => engine.sql
      .select('SELECT object_id FROM objects WHERE cid = ?', [cid])
      .any(
        (o) => engine.sql.exists('SELECT 1 FROM nodes WHERE node_id = ?', [
          derivedNodeId(
            engine.crypto,
            'conflict',
            node! as Uint8List,
            o['object_id']! as Uint8List,
          ),
        ]),
      );
}

/// `cid` over the whole file while its parts are encrypted: only bytes
/// past what it has already hashed and before the end of the current part
/// are taken, so repeated parts (a retry) and read-ahead do not count twice.
final class _CidTee {
  _CidTee(FileTransfers t) {
    _result = t.contentId(_in.stream);
  }
  final StreamController<List<int>> _in = StreamController();
  late final Future<Uint8List> _result;
  int _pos = 0;
  bool _broken = false;

  void feed(int at, List<int> b, int limit) {
    final from = _pos - at;
    final to = (limit - at).clamp(0, b.length);
    if (from < 0) _broken = true; // a gap: never expected; recompute
    if (_broken || from >= to) return;
    _in.add(from == 0 && to == b.length ? b : b.sublist(from, to));
    _pos = at + to;
  }

  /// The cid, or null when the bytes did not come in one piece.
  Future<Uint8List?> finish() async {
    await _in.close();
    final r = await _result;
    return _broken ? null : r;
  }

  void cancel() {
    if (!_in.isClosed) {
      unawaited(_in.close());
      unawaited(_result.then((_) {}, onError: (_) {}));
    }
  }
}

/// SYNC-4.3-e: plaintext recorded per block before upload (16 MiB: about
/// 125 small database writes per 2 GB part, bounded memory on phones).
const int inflightBlock = 16 * 1024 * 1024;

final class _SourceChanged implements Exception {
  const _SourceChanged();
}

/// Part files of an object read by ranges from the channel, through the
/// scheduler (flood pauses and retries).
PartSource backendParts(
  ChannelBackend backend,
  TransferScheduler scheduler,
  List<int> msgIds,
) => _BackendParts(backend, scheduler, msgIds);

final class _BackendParts implements PartSource {
  _BackendParts(this.backend, this.scheduler, this.msgIds);
  final ChannelBackend backend;
  final TransferScheduler scheduler;
  final List<int> msgIds;
  final Map<int, int> _lengths = {};

  int _msg(int p) {
    if (p < 0 || p >= msgIds.length) {
      throw const ChannelNotFound('part is missing');
    }
    return msgIds[p];
  }

  @override
  Future<int> partLength(int partIndex) async => _lengths[partIndex] ??=
      await scheduler.request(() => backend.documentSize(_msg(partIndex)));

  @override
  Future<Uint8List> read(int partIndex, int offset, int length) => scheduler
      .request(() => backend.readRange(_msg(partIndex), offset, length));
}

/// The part of a container read whole (SYNC-4.5-d), one segment per
/// request: the speed limit, the traffic count and the retries work as in
/// the download of a big file. Stops between segments when the network no
/// longer allows [prio].
final class _WholeParts implements PartSource {
  _WholeParts(this.t, List<int> msgIds, this.prio)
    : inner = _BackendParts(t.backend, t.scheduler, msgIds);
  final FileTransfers t;
  final PartSource inner;
  final TransferPriority prio;

  /// Whether anything was read.
  bool started = false;

  @override
  Future<int> partLength(int partIndex) => inner.partLength(partIndex);

  @override
  Future<Uint8List> read(int partIndex, int offset, int length) async {
    final out = Uint8List(length);
    for (var at = 0; at < length;) {
      if (!t.scheduler.allowed(prio)) {
        throw const NetworkError('held: the network changed');
      }
      final n = min(length - at, ObjectFormat.encryptedChunkSize);
      final startedMs = t.nowMs();
      out.setAll(at, await inner.read(partIndex, offset + at, n));
      at += n;
      started = true;
      t._traffic(upload: false, bytes: n);
      await t.scheduler.pace(upload: false, bytes: n, startedMs: startedMs);
    }
    return out;
  }
}

/// CRYPTO-5.3-c (review B2): hashes each part as it is read, in order,
/// and checks it against its `part_hash` as soon as the whole part is
/// hashed. Verified parts are reported ([onVerified]) and kept by the
/// download, so a resumed download does not read them again (review H2).
/// Bytes the reader skips (the start of the part a download resumes in,
/// the gap after the header) are read once more to fill the hash; they
/// are reported as traffic ([onRefill]).
final class HashedPartSource implements PartSource {
  HashedPartSource(
    this.crypto,
    this.inner,
    this.hashes,
    this.partCount, {
    required this.verified,
    required this.onVerified,
    required this.onRefill,
  });
  final CryptoPrimitives crypto;
  final int partCount;
  final PartSource inner;
  final List<Uint8List> hashes;
  final Set<int> verified;
  final void Function(int part) onVerified;
  final void Function(int bytes) onRefill;
  final Map<int, _PartHash> _parts = {};

  _PartHash _part(int p) => _parts.putIfAbsent(p, () => _PartHash(crypto));

  @override
  Future<int> partLength(int partIndex) => inner.partLength(partIndex);

  @override
  Future<Uint8List> read(int partIndex, int offset, int length) async {
    if (verified.contains(partIndex)) {
      return inner.read(partIndex, offset, length);
    }
    final h = _part(partIndex);
    await _fill(partIndex, h, offset);
    final b = await inner.read(partIndex, offset, length);
    h.feed(offset, b);
    if (h.done >= await inner.partLength(partIndex)) {
      await _check(partIndex, h);
    }
    return b;
  }

  /// Reads (and hashes) the bytes of part [p] between what is hashed and
  /// [to].
  Future<void> _fill(int p, _PartHash h, int to) async {
    while (h.done < to) {
      final n = to - h.done < ObjectFormat.chunkSize
          ? to - h.done
          : ObjectFormat.chunkSize;
      h.feed(h.done, await inner.read(p, h.done, n));
      onRefill(n);
    }
  }

  Future<void> _check(int p, _PartHash h) async {
    final got = await h.finish();
    _parts.remove(p);
    if (p >= hashes.length ||
        hashes[p].length != 32 ||
        !crypto.constantTimeEquals(got, hashes[p])) {
      throw const IntegrityException('part_hash does not match');
    }
    verified.add(p);
    onVerified(p);
  }

  /// Every part not verified yet (normally none: each was checked as it
  /// was read) is read to its end and checked.
  Future<void> verifyAll() async {
    if (hashes.length != partCount) {
      throw const IntegrityException('part_hashes do not match the parts');
    }
    for (var p = 0; p < hashes.length; p++) {
      if (verified.contains(p)) continue;
      final h = _part(p);
      await _fill(p, h, await inner.partLength(p));
      await _check(p, h);
    }
  }

  void close() {
    for (final h in _parts.values) {
      h.close();
    }
  }
}

final class _PartHash {
  _PartHash(CryptoPrimitives crypto) {
    _result = crypto.blake2bStream(_in.stream);
    // An unfinished hash (the download failed) must not be reported.
    _result.ignore();
  }
  final StreamController<List<int>> _in = StreamController();
  late final Future<Uint8List> _result;
  int done = 0;

  /// Takes the bytes of [b] (read at [at]) past [done]; earlier ones were
  /// hashed already.
  void feed(int at, Uint8List b) {
    final from = done - at;
    if (from < 0 || from >= b.length) return;
    _in.add(from == 0 ? b : Uint8List.sublistView(b, from));
    done = at + b.length;
  }

  Future<Uint8List> finish() {
    _in.close();
    return _result;
  }

  void close() {
    if (!_in.isClosed) _in.close();
  }
}

/// Batches of [StorageChannel.batch] for callers of this file.
const int transferBatch = StorageChannel.batch;
