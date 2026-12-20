/// Repacking of small-file containers (INDEX_SYNC_SPEC.md 7.3,
/// `SYNC-7.3-d` … `SYNC-7.3-g`): a container whose collected files take
/// too much of it is copied without them into a new container, the new one
/// is read back from the server, and one record moves the files over.
///
/// Heavy maintenance: the caller runs it only in the maintenance window
/// (INVARIANTS.md rule 33) or before «Сжать историю» (`SYNC-7.4-d`).
library;

import 'dart:typed_data';

import '../backend/channel_errors.dart';
import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../crypto/dedup.dart';
import '../crypto/errors.dart';
import '../crypto/object_cipher.dart';
import '../diag/diag_log.dart';
import '../format/cbor.dart';
import '../format/container.dart';
import '../format/part_header.dart';
import '../testing/crash_point.dart';
import 'engine.dart';
import 'maintenance.dart';
import 'object_io.dart';
import 'ops.dart';
import 'packs.dart';

/// SYNC-7.3-d: a container is repacked when its collected files
/// (`state = 3`) take at least 1/[repackDeadDivisor] of its plaintext.
const int repackDeadDivisor = 4;

/// SYNC-7.3-g: attempts to repack one container in one maintenance window.
const int maxRepackAttempts = 3;

/// SYNC-7.3-f: a device that did not create the container repacks it only
/// when the owner was last seen longer ago than this.
const int repackOwnerAbsentSeconds = 7 * 24 * 3600;

/// Why a container is not repacked although it is a candidate: the index
/// and the directory of the container contradict each other (SYNC-7.3-d,
/// «Записи оглавления и индекс», «Поля оглавления»). Only the code goes to
/// the diagnostic log: no names, paths or ids (INVARIANTS.md rule 25).
enum RepackRefusal {
  /// A row with `container = K` but another offset or length.
  offLen,

  /// A live row with `container = K` that the directory does not list.
  unlisted,

  /// A row with `container = K` in a state other than 0, 2 or 3.
  state,

  /// `s`, `mi` or `c` of the directory differ from the index.
  fields,

  /// A row for an object of the directory that is not in a container.
  notInContainer,

  /// The nested object of an entry that stays is not one part of type 1
  /// with the `object_id` of the entry (CRYPTO-5.7-d; item 6).
  shape,
}

/// What one call of [ContainerRepacker.repack] did.
enum RepackResult {
  /// `object.add` + `container.repack` are queued as one record.
  queued,

  /// Nothing was sent: not a candidate any more, out of attempts, already
  /// in flight, or a container this code must not repack.
  skipped,

  /// An attempt was spent: the old container did not download or open, or
  /// the new one did not come back from the server as uploaded
  /// (SYNC-7.3-e). Nothing is queued; the new container is deleted.
  failed,
}

final class ContainerRepacker {
  ContainerRepacker({
    required this.engine,
    required this.channel,
    required this.nowMs,
    this.log,
    this.readToEnd = _always,
  });

  static bool _always() => true;

  /// Whether the last read of the channel applied everything up to its
  /// last message (SYNC-7.3-d, «Свой новый контейнер без записи»). While
  /// it did not (an unavailable journal block, SYNC-4.4-b; a rebuild; a
  /// password wanted), an own record may lie past the stop: nothing is
  /// given up and nothing is repacked. The host tells; tests of the
  /// repacker alone read the channel themselves.

  final SyncEngine engine;
  final StorageChannel channel;
  final int Function() nowMs;
  final bool Function() readToEnd;

  /// Diagnostic log for [RepackRefusal]s; null in tests that do not look.
  final DiagLog? log;

  RepackResult _refuse(RepackRefusal why) {
    log?.warning('repack.refused', {'reason': why});
    return RepackResult.skipped;
  }

  /// New containers being built by this process: [settle] leaves them
  /// alone (a crashed run leaves none here, its job is abandoned).
  static final Set<String> _inFlight = {};

  final Map<String, int> _attempts = {};

  /// A new maintenance window begins: attempts count from zero
  /// (SYNC-7.3-g).
  void beginWindow() => _attempts.clear();

  // ================================================================ jobs

  static const _jobsKey = 'container_repack_jobs';

  List<Map<String, Object?>> _jobs() => [
    for (final j in (engine.sql.local(_jobsKey) as List?) ?? const [])
      (j! as Map).cast<String, Object?>(),
  ];

  void _saveJobs(List<Map<String, Object?>> jobs) =>
      engine.sql.setLocal(_jobsKey, jobs.isEmpty ? null : jobs);

  void _dropJob(Uint8List newId) => _saveJobs([
    for (final j in _jobs())
      if (!bytesEqual(j['new']! as Uint8List, newId)) j,
  ]);

  /// Repacks of this device that are neither applied nor given up.
  bool get hasJobs => _jobs().isNotEmpty;

  bool _inUse(Uint8List newId) =>
      engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [newId]) ||
      engine.sql.exists('SELECT 1 FROM pending_groups WHERE container = ?', [
        newId,
      ]) ||
      engine.pendingOps().any(
        (o) => o.type == 'object.add' && bytesEqual(o.id('object_id'), newId),
      );

  /// Whether the row of [newId] in the index is the registration job [j]
  /// asked for: made by this device, of the message it sent and read back,
  /// with the `part_hash` it uploaded.
  bool _ownRegistration(Uint8List newId, Map<String, Object?> j) {
    final r = engine.sql.one(
      'SELECT created_by, part_msg_ids, part_hashes FROM objects '
      'WHERE object_id = ?',
      [newId],
    );
    final hash = j['hash'];
    final msg = j['msg'];
    if (r == null || hash is! Uint8List || msg is! int) return false;
    final msgs = cborDecode(r['part_msg_ids']! as Uint8List)! as List;
    final hashes = cborDecode(r['part_hashes']! as Uint8List)! as List;
    return bytesEqual(r['created_by']! as Uint8List, engine.deviceId) &&
        msgs.length == 1 &&
        msgs.single == msg &&
        hashes.length == 1 &&
        bytesEqual(hashes.single! as Uint8List, hash);
  }

  /// Finishes what earlier repacks left. A new container that is applied:
  /// the check of SYNC-7.3-e is recorded for its files (SYNC-7.3-c); its
  /// operation may have been empty (the old container is then a candidate
  /// again). One that is neither registered nor queued (killed before the
  /// record was queued, or the record was dropped past the registration
  /// limit): its document is deleted, never an orphan.
  void settle() {
    for (final j in _jobs()) {
      final newId = j['new']! as Uint8List;
      if (_inFlight.contains(hexOf(newId))) continue;
      if (engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [
        newId,
      ])) {
        // Files that opened and matched their cid (SYNC-7.3-c); a carried
        // file (item 5) that was registered in the new container later is
        // not among them.
        // A row of the new container is not yet «my record was applied»:
        // a device with the keys could have registered the document first,
        // its own way. The check of SYNC-7.3-e counts only for the
        // registration this device made — its message, its bytes, and each
        // file at the offset of the directory that was read back.
        final ids = (j['ok'] as List?) ?? const [];
        final offs = (j['ok_off'] as List?) ?? const [];
        final ok = <String, int>{
          if (_ownRegistration(newId, j) && ids.length == offs.length)
            for (var i = 0; i < ids.length; i++)
              hexOf(ids[i]! as Uint8List): offs[i]! as int,
        };
        engine.transaction(() {
          for (final r in engine.sql.select(
            'SELECT object_id, container_off FROM objects '
            'WHERE container = ? AND state = 0',
            [newId],
          )) {
            final id = r['object_id']! as Uint8List;
            final off = ok[hexOf(id)];
            if (off == null || off != r['container_off']) continue;
            engine.sql.exec(
              'INSERT OR REPLACE INTO verified_objects'
              '(object_id, at_msg, cid_ok, container) VALUES (?, ?, 1, ?)',
              [id, engine.appliedUpto, newId],
            );
          }
          _dropJob(newId);
        });
      } else if (readToEnd() && !_inUse(newId)) {
        engine.transaction(() {
          engine.abandonOwnUpload(newId);
          _dropJob(newId);
        });
      }
    }
  }

  // ========================================================== candidates

  /// SYNC-7.3-d, SYNC-7.3-f: containers this device should repack now, in
  /// the order of `object_id`. With [beforeCompaction] (SYNC-7.4-d): every
  /// live container with a collected file, whoever created it.
  List<Uint8List> candidates(int nowSeconds, {bool beforeCompaction = false}) {
    final out = <Uint8List>[];
    for (final c in engine.sql.select(
      'SELECT c.object_id, c.size, c.created_by FROM objects c '
      'WHERE c.type = 7 AND c.state = 0 AND EXISTS (SELECT 1 FROM objects f '
      'WHERE f.container = c.object_id AND f.state = 3) ORDER BY c.object_id',
    )) {
      final id = c['object_id']! as Uint8List;
      if (!beforeCompaction) {
        final dead = engine.sql.select(
          'SELECT object_id, container_len FROM objects '
          'WHERE container = ? AND state = 3',
          [id],
        );
        var bytes = 0;
        for (final d in dead) {
          bytes += (d['container_len'] as int?) ?? 0;
        }
        final due =
            bytes * repackDeadDivisor >= (c['size']! as int) ||
            dead.any(
              (d) => objectIsHidden(engine, d['object_id']! as Uint8List),
            );
        if (!due) continue;
      }
      if (_mayRepack(
        c['created_by']! as Uint8List,
        nowSeconds,
        beforeCompaction,
      )) {
        out.add(id);
      }
    }
    return out;
  }

  /// SYNC-7.3-f.
  bool _mayRepack(Uint8List createdBy, int nowSeconds, bool beforeCompaction) {
    bool active(Uint8List id) => engine.sql.exists(
      'SELECT 1 FROM devices WHERE device_id = ? AND retired = 0',
      [id],
    );
    if (!active(engine.deviceId)) return false;
    final owner = active(createdBy)
        ? createdBy
        : engine.sql.one(
                'SELECT device_id FROM devices WHERE retired = 0 '
                'ORDER BY device_id LIMIT 1',
              )!['device_id']!
              as Uint8List;
    if (bytesEqual(owner, engine.deviceId) || beforeCompaction) return true;
    if (!engine.clockTrusted(nowSeconds)) return false; // SYNC-5.7-b
    final o = engine.sql.one(
      'SELECT coalesce(last_seen_at, registered_at) AS at FROM devices '
      'WHERE device_id = ?',
      [owner],
    );
    return nowSeconds - (o!['at']! as int) > repackOwnerAbsentSeconds;
  }

  /// [settle], then one attempt for every candidate. Returns how many
  /// repacks were queued.
  Future<int> run(int nowSeconds, {bool beforeCompaction = false}) async {
    if (engine.readOnly || !readToEnd()) return 0;
    settle();
    var queued = 0;
    for (final id in candidates(
      nowSeconds,
      beforeCompaction: beforeCompaction,
    )) {
      if (await repack(id) == RepackResult.queued) queued++;
    }
    return queued;
  }

  // ============================================================== repack

  /// Old containers an attempt is running for. The maintenance window and
  /// «Сжать историю» share one repacker, and the job that tells a second
  /// attempt to stay away is saved only after the download and the
  /// assembly; this set closes that gap (SYNC-7.3-g).
  final Set<String> _working = {};

  /// One attempt to repack container [oldId] (SYNC-7.3-d, steps 1–4).
  /// Skipped while another attempt for the same container is running.
  Future<RepackResult> repack(Uint8List oldId) async {
    final key = hexOf(oldId);
    if (!_working.add(key)) return RepackResult.skipped;
    try {
      return await _repack(oldId);
    } finally {
      _working.remove(key);
    }
  }

  Future<RepackResult> _repack(Uint8List oldId) async {
    if (engine.readOnly) return RepackResult.skipped;
    final key = hexOf(oldId);
    if ((_attempts[key] ?? 0) >= maxRepackAttempts) {
      return RepackResult.skipped; // SYNC-7.3-g
    }
    if (_jobs().any((j) => bytesEqual(j['old']! as Uint8List, oldId))) {
      return RepackResult.skipped; // an earlier repack is not applied yet
    }
    final old = engine.sql.one('SELECT * FROM objects WHERE object_id = ?', [
      oldId,
    ]);
    if (old == null || old['type'] != 7 || old['state'] != 0) {
      return RepackResult.skipped;
    }
    final crypto = engine.crypto;
    _attempts[key] = (_attempts[key] ?? 0) + 1;

    // Step 1: the whole old container, checked against its part_hash
    // (CRYPTO-5.3-c).
    final ContainerPlaintext plain;
    final oldFk = crypto.secureCopy(
      Uint8List.fromList(old['fk']! as Uint8List),
    );
    try {
      final msg =
          (cborDecode(old['part_msg_ids']! as Uint8List)! as List).single
              as int;
      final part = await channel.downloadDocument(msg);
      plain = await openContainer(
        crypto,
        source: MemoryPartSource([part]),
        containerObjectId: oldId,
        containerFk: oldFk,
        containerSize: old['size']! as int,
        partHash:
            (cborDecode(old['part_hashes']! as Uint8List)! as List).single
                as Uint8List,
      );
    } on MnemosCryptoException {
      return RepackResult.failed;
    } on ChannelException {
      // SYNC-7.3-g: a download that failed for any reason (gone, network,
      // flood) is a spent attempt, as in step 3; it must not end the
      // maintenance window of the caller.
      return RepackResult.failed;
    } finally {
      oldFk.dispose();
    }

    // Step 2: what stays (SYNC-7.3-d, «Записи оглавления и индекс»). Every
    // directory entry is matched with the index row of its object_id:
    final byId = <String, Map<String, Object?>>{};
    for (final e in plain.entries) {
      final r = engine.sql.one(
        'SELECT state, size, cid, mime, fk, container, container_off, '
        'container_len FROM objects WHERE object_id = ?',
        [e.objectId],
      );
      if (r != null) byId[hexOf(e.objectId)] = r;
    }
    // A live file of the index that the directory does not list: the index
    // contradicts it, nothing is repacked.
    final listed = {for (final e in plain.entries) hexOf(e.objectId)};
    for (final r in engine.sql.select(
      'SELECT object_id FROM objects WHERE container = ? AND state != 3',
      [oldId],
    )) {
      if (!listed.contains(hexOf(r['object_id']! as Uint8List))) {
        return _refuse(RepackRefusal.unlisted);
      }
    }
    final keep = <ContainerEntry>[]; // in the order of the old offsets
    final moving = <String>{}; // keep, minus carried ones (item 5)
    final ok = <Uint8List>[]; // moving files that opened and match their cid
    var dropped = 0;
    for (final e in plain.entries) {
      final r = byId[hexOf(e.objectId)];
      if (r == null) {
        // Item 5: not registered (yet): the bytes are not collected and
        // must not be dropped (INVARIANTS.md rules 16, 20). Carried as they
        // are with the same directory record, not opened, not in `entries`.
        if (!nestedShapeOk(plain, e)) return _refuse(RepackRefusal.shape);
        keep.add(e);
        continue;
      }
      if (r['container'] == null) {
        return _refuse(RepackRefusal.notInContainer); // item 4
      }
      if (!bytesEqual(r['container']! as Uint8List, oldId)) {
        dropped++; // item 2: the registered bytes are in another container
        continue;
      }
      if (r['container_off'] != e.off || r['container_len'] != e.len) {
        return _refuse(RepackRefusal.offLen); // item 3
      }
      final state = r['state'];
      if (state == 3) {
        dropped++;
        continue;
      }
      if (state != 0 && state != 2) return _refuse(RepackRefusal.state);
      // `s`, `mi` and, when both have it, `c` of the index are those of the
      // old directory: the copy is byte for byte and its row does not
      // change (CRYPTO-5.7-g). The FK is the `k` of the directory; a `k`
      // that is not the FK of the index does not stop the move.
      final cid = r['cid'] as Uint8List?;
      if (r['size'] != e.size ||
          r['mime'] != e.mime ||
          (cid != null && e.cid != null && !bytesEqual(cid, e.cid!))) {
        return _refuse(RepackRefusal.fields);
      }
      // Item 6: a writer would not put such a nested object into the new
      // container (adversary of PR #128, finding 6: before, the attempt
      // ended silently when the new container was assembled).
      if (!nestedShapeOk(plain, e)) return _refuse(RepackRefusal.shape);
      // SYNC-7.3-c: the file opens (also by its key_commit) and has its
      // `cid`; otherwise it moves all the same (never dropped) but is not
      // recorded as verified. Nor is it when its `k` is not the FK of the
      // index: a reader opens the file with `objects.fk`, so a check made
      // with another key says nothing (INVARIANTS.md rule 17).
      final indexFk = r['fk'] as Uint8List?;
      var opened = false;
      if (indexFk != null && bytesEqual(indexFk, e.fk)) {
        try {
          final f = await openContainerEntry(crypto, plain, e);
          opened =
              e.size >= freeSpaceCidLimit ||
              cid == null ||
              bytesEqual(
                await contentId(crypto, engine.keys, Stream.value(f.data)),
                cid,
              );
        } on MnemosCryptoException {
          opened = false;
        }
      }
      if (opened) ok.add(e.objectId);
      moving.add(hexOf(e.objectId));
      keep.add(e);
    }
    if (moving.isEmpty || dropped == 0) return RepackResult.skipped;
    keep.sort((x, y) => x.off.compareTo(y.off));

    // The same bytes in the order of the old offsets (the keys of the items
    // are not checked: a file that did not open still moves); `p` from the old
    // directory, never the current path (SYNC-7.3-d, item 2).
    final ContainerPlaintext repacked;
    try {
      repacked = ContainerPlaintext.assemble(crypto, [
        for (final e in keep)
          (
            ContainerItem(
              objectId: e.objectId,
              fk: e.fk,
              len: e.len,
              size: e.size,
              mtime: e.mtime,
              mime: e.mime,
              path: e.path,
              cid: e.cid,
            ),
            plain.nestedBytes(e),
          ),
      ], checkKeys: false);
      verifyRepackedCopies(
        crypto,
        sources: [plain],
        repacked: repacked,
        checkKeys: false,
      );
    } on MnemosCryptoException {
      return RepackResult.skipped;
    }

    // A new FK and object_id for the container (INVARIANTS.md rule 5).
    final Uint8List part, rawFk, newId;
    final fk = crypto.randomKey();
    try {
      final enc = ObjectEncryptor(crypto);
      final header = enc.newHeader(
        fk: fk,
        type: ObjectType.container,
        padded: true,
      );
      final b = BytesBuilder(copy: false);
      await for (final piece in enc.encrypt(
        fk: fk,
        header: header,
        dataLength: repacked.bytes.length,
        data: Stream.value(repacked.bytes),
      )) {
        if (piece.partIndex != 0) {
          throw StateError('a container of several parts');
        }
        b.add(piece.bytes);
      }
      part = b.takeBytes();
      rawFk = fk.extractBytes();
      newId = header.objectId;
    } finally {
      fk.dispose();
    }
    final hash = partHash(crypto, part);

    final flight = hexOf(newId);
    _inFlight.add(flight);
    try {
      engine.transaction(() {
        engine.noteOwnUpload(newId);
        _saveJobs([
          ..._jobs(),
          {
            'old': oldId,
            'new': newId,
            'ok': ok,
            // What [settle] compares the registration with (SYNC-7.3-c).
            'ok_off': [
              for (final id in ok)
                repacked.entries
                    .firstWhere((e) => bytesEqual(e.objectId, id))
                    .off,
            ],
            'hash': hash,
          },
        ]);
      });
      // Killed from here on, before the record is queued: [settle] gives
      // the new container up and its document is deleted when read.
      crashPoint('repack.sending');

      // Step 3: upload, then read back from the server.
      final sent = await sendObjectParts(
        crypto: crypto,
        keys: engine.keys,
        channel: channel,
        objectId: newId,
        type: ObjectType.container,
        files: [part],
        size: repacked.bytes.length,
        mtimeMs: clampUserDateMs(nowMs()),
        mime: ContainerFormat.captionMime,
        fk: rawFk,
      );
      final msgId = sent.single.msgId;
      engine.transaction(() {
        engine.recordOwnPart(newId, 0, msgId, sent.single.keyVersion);
        _saveJobs([
          for (final j in _jobs())
            if (bytesEqual(j['new']! as Uint8List, newId))
              {...j, 'msg': msgId}
            else
              j,
        ]);
      });
      crashPoint('repack.sent');

      if (!await _sameOnServer(msgId, hash)) {
        // SYNC-7.3-e: no record; the new container goes to own deletions.
        engine.transaction(() {
          engine.abandonOwnUpload(newId);
          _dropJob(newId);
        });
        return RepackResult.failed;
      }
      crashPoint('repack.verified');

      // Step 4: one record (a group is sealed alone and whole).
      final ops = [
        KnownOp('object.add', {
          'object_id': newId,
          'type': ObjectType.container.code,
          'fk': rawFk,
          'size': repacked.bytes.length,
          'mime': ContainerFormat.captionMime,
          'padded': true,
          'parts': [
            {'msg_id': msgId, 'part_hash': hash},
          ],
        }),
        KnownOp('container.repack', {
          'old_object_id': oldId,
          'new_object_id': newId,
          'entries': [
            for (final e in repacked.entries)
              if (moving.contains(hexOf(e.objectId)))
                {'object_id': e.objectId, 'off': e.off, 'len': e.len},
          ],
        }),
      ];
      if (!SyncEngine.fitsOneRecord(ops)) {
        engine.transaction(() {
          engine.abandonOwnUpload(newId);
          _dropJob(newId);
        });
        return RepackResult.skipped;
      }
      final now = nowMs();
      engine.enqueueRegistration(
        containerId: newId,
        msgDate: now ~/ 1000,
        records: [ops],
        nowMs: now,
        sentLocal: now ~/ 1000,
      );
      return RepackResult.queued;
    } finally {
      _inFlight.remove(flight);
    }
  }

  /// SYNC-7.3-e: the document of [msgId] as the server has it equals what
  /// was uploaded. The local copy is dropped first: a download would
  /// otherwise return it without asking the server.
  Future<bool> _sameOnServer(int msgId, Uint8List hash) async {
    try {
      await channel.forgetLocalCopy(msgId);
      verifyPartHash(
        engine.crypto,
        await channel.downloadDocument(msgId),
        hash,
      );
      return true;
    } on MnemosCryptoException {
      return false;
    } on ChannelException {
      // Not dropped or not downloaded is not «verified».
      return false;
    }
  }
}
