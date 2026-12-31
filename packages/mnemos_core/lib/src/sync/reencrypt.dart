/// Master key rotation, the part after the winning `keys.rotate`
/// (CRYPTO_SPEC.md 4.5, CRYPTO-4.5-c/f; INDEX_SYNC_SPEC.md SYNC-4.1-e):
/// re-encrypting objects with resumable progress, re-sealing captions of
/// own parts uploaded with the old key after the rotation, and the status
/// shown to the user.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../backend/channel_errors.dart';
import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../crypto/envelope.dart';
import '../crypto/errors.dart';
import '../crypto/object_cipher.dart';
import '../db/sql.dart';
import '../format/caption.dart';
import '../format/cbor.dart';
import '../format/part_header.dart';
import 'container_repack.dart';
import 'engine.dart';
import 'object_io.dart';
import 'ops.dart';
import 'packs.dart' show objectIsHidden;

/// CRYPTO-4.5-c item 4: progress is written every this many objects.
const int reencryptProgressEvery = 100;

/// Current path of a node, folders joined by `/` (null for a node that is
/// gone or lies in «Потерянные»-less limbo).
String? nodePath(Sql sql, Uint8List nodeId) {
  final names = <String>[];
  Uint8List? id = nodeId;
  for (var depth = 0; id != null; depth++) {
    if (depth > 10000) return null;
    final n = sql.one('SELECT parent_id, name FROM nodes WHERE node_id = ?', [
      id,
    ]);
    if (n == null) return null;
    names.add(n['name']! as String);
    id = n['parent_id'] as Uint8List?;
  }
  return names.reversed.join('/');
}

/// Current path of the first file on [object], null without one.
String? objectPath(Sql sql, Uint8List object) {
  final n = sql.one(
    'SELECT node_id FROM nodes WHERE object_id = ? AND purged = 0 '
    'ORDER BY node_id LIMIT 1',
    [object],
  );
  return n == null ? null : nodePath(sql, n['node_id']! as Uint8List);
}

/// What the rotation looks like now (CRYPTO-4.5-c item 6).
final class RotationStatus {
  const RotationStatus({
    required this.total,
    required this.remaining,
    required this.skipped,
    required this.oldAwaitingGc,
    required this.compacted,
    this.mirrorsWaiting = const [],
    this.rotated = true,
    this.lastReencryptDate,
    this.held = const {},
  }) : progressKnown = true;

  /// No rotation yet (nothing to show; never «complete» for the screen).
  const RotationStatus.none()
    : total = 0,
      remaining = 0,
      skipped = const [],
      oldAwaitingGc = 0,
      compacted = true,
      mirrorsWaiting = const [],
      rotated = false,
      lastReencryptDate = null,
      held = const {},
      progressKnown = true;

  /// The key was changed, but this device knows that only from a snapshot
  /// (CRYPTO-4.5-g, limitation 2): [remaining] and [skipped] are what it
  /// can tell is old itself. Never [reencrypted] or [complete].
  const RotationStatus.unknown({required this.remaining, required this.skipped})
    : total = 0,
      oldAwaitingGc = 0,
      compacted = false,
      mirrorsWaiting = const [],
      rotated = true,
      lastReencryptDate = null,
      held = const {},
      progressKnown = false;

  /// A rotation was decided.
  final bool rotated;

  /// False: [RotationStatus.unknown].
  final bool progressKnown;

  /// Old containers this device does not let go, by the reason
  /// (SYNC-7.2-e); they are among [oldAwaitingGc] or [remaining].
  final Map<HoldReason, int> held;

  /// Date (seconds) of the last `object.reencrypt` after the rotation, if
  /// any: old copies go no sooner than 30 days after it (CRYPTO_SPEC.md
  /// 4.5, item 6).
  final int? lastReencryptDate;

  /// Objects that needed re-encryption (done + remaining + skipped).
  final int total;
  final int remaining;

  /// Objects without parts (`state = 4`) or with missing parts: they keep
  /// the rotation from completing (warning to the user).
  final List<Uint8List> skipped;

  /// Old objects (re-encrypted or not) still waiting for GC.
  final int oldAwaitingGc;

  /// «Сжать историю» ran after the rotation.
  final bool compacted;

  bool get reencrypted => progressKnown && remaining == 0;

  /// Enabled mirrors that have not copied the last `object.gc` of old
  /// objects and the compaction yet (SYNC-12.1-c): «ждёт зеркало <имя>».
  final List<Uint8List> mirrorsWaiting;

  bool get complete =>
      reencrypted &&
      skipped.isEmpty &&
      oldAwaitingGc == 0 &&
      compacted &&
      mirrorsWaiting.isEmpty;
}

final class Reencryptor {
  Reencryptor({required this.engine, required this.channel, this.containers});

  /// Does the rotation by containers (CRYPTO-4.5-g); without it [run]
  /// re-encrypts stand-alone objects only and files in containers keep the
  /// rotation from completing.
  final ContainerRepacker? containers;

  final SyncEngine engine;
  final StorageChannel channel;

  Sql get _sql => engine.sql;

  /// CRYPTO-4.5-c item 4 (session 2c): type 1, 3 or 6 objects in
  /// `state = 0` that are old ([_old]), after `meta.reencrypt_progress`, by ascending `object_id`.
  /// Objects already re-encrypted by an own pending `object.reencrypt` are
  /// left out, and so are the ones skipped with a warning ([skipped]).
  ///
  /// The cursor only orders the walk. [fromStart] gives everything that is
  /// left, also an object below the cursor that is live again: an operation
  /// queued by another device before the rotation and applied after the
  /// `object.reencrypt` of the object gives it a reference back (adversary
  /// of PR #136, B1). [run] takes those after the pass above the cursor and
  /// [status] counts them.
  List<Uint8List> candidates({bool fromStart = false}) {
    final rotMsg = engine.rotationBound()?.$1 ?? engine.afterRotation;
    // The cursor counts only when it was written after this rotation (a
    // previous rotation leaves its own cursor in meta). Without the cursor
    // nothing is redone: re-encrypted objects are no longer in state 0.
    final progressMsg = (_sql.local('reencrypt_progress_msg') as int?) ?? 0;
    final after = fromStart || progressMsg < rotMsg
        ? Uint8List(0)
        : (_sql.meta('reencrypt_progress') as Uint8List?) ?? Uint8List(0);
    final pending = {
      for (final op in engine.pendingOps())
        if (op.type == 'object.reencrypt') hexOf(op.id('old_object_id')),
    };
    return [
      for (final r in _sql.select(
        // A file in a container moves with its container (CRYPTO-4.5-g),
        // never as a stand-alone object.
        'SELECT object_id FROM objects WHERE type IN (1, 3, 6) AND state = 0 '
        'AND container IS NULL '
        'AND ${_old('objects')} AND object_id > ?3 AND object_id NOT IN '
        '(SELECT object_id FROM integrity_marks) ORDER BY object_id',
        [..._oldArgs(), after],
      ))
        if (!pending.contains(hexOf(r['object_id']! as Uint8List)))
          r['object_id']! as Uint8List,
    ];
  }

  /// Object [a] is old: registered no later than the last winning rotation,
  /// or uploaded under an older key (CRYPTO-4.5-g, «старый по загрузке»,
  /// [SyncEngine.oldByUpload]). Takes [_oldArgs] as `?1` and `?2`.
  static String _old(String a) =>
      '($a.created_at <= ?1 OR '
      'hex($a.object_id) IN (SELECT value FROM json_each(?2)))';

  List<Object?> _oldArgs() => [
    engine.rotationBound()?.$2 ?? -1, // none is old by its date
    jsonEncode([
      for (final id in engine.oldByUpload()) hexOf(id).toUpperCase(),
    ]),
  ];

  /// CRYPTO-4.5-g: files in containers that have an old FK — live files of
  /// a live container that are old, or lie in an old container (its
  /// directory holds their FK). Counted from the state every time: an applied
  /// `object.reencrypt` takes a file out.
  static final _oldInContainers =
      'FROM objects f JOIN objects k ON k.object_id = f.container '
      'WHERE f.type = 1 AND f.state = 0 AND k.type = 7 AND k.state = 0 '
      'AND (${_old('f')} OR ${_old('k')})';

  /// An object `o` the rotation counts as old once it has lost its
  /// references (CRYPTO_SPEC.md 4.5, item 6): old itself or, for a file in
  /// a container, lying in an old container (CRYPTO-4.5-g, «Завершение»).
  static final _oldFile =
      '(o.type IN (1, 3, 6) AND (${_old('o')} OR EXISTS (SELECT 1 '
      'FROM objects k WHERE k.object_id = o.container AND k.type = 7 AND '
      '${_old('k')})))';

  /// [_oldFile], or the old container itself: its document holds the old
  /// FKs of its files until it is collected.
  static final _oldObject = '($_oldFile OR (o.type = 7 AND ${_old('o')}))';

  /// CRYPTO-4.5-g: the unit of rotation is a container with such a file;
  /// the rotation does not complete while this set is not empty.
  List<Uint8List> containerCandidates() {
    return [
      for (final r in _sql.select(
        'SELECT DISTINCT f.container AS c $_oldInContainers ORDER BY c',
        _oldArgs(),
      ))
        r['c']! as Uint8List,
    ];
  }

  int _filesInContainers(List<Object?> old) =>
      _sql.one('SELECT count(*) AS n $_oldInContainers', old)!['n']! as int;

  /// Objects the re-encryption cannot handle (warning; the rotation does
  /// not complete with them).
  List<Uint8List> skipped() {
    return [
      for (final r in _sql.select(
        'SELECT object_id FROM objects WHERE type IN (1, 3, 6) AND '
        '${_old('objects')} AND (state = 4 OR (state = 0 AND (object_id IN '
        '(SELECT object_id FROM integrity_marks)))) '
        'ORDER BY object_id',
        _oldArgs(),
      ))
        r['object_id']! as Uint8List,
    ];
  }

  /// Re-encrypts up to [limit] objects (CRYPTO-4.5-c steps 1–2, item 4):
  /// each gets a new FK, `object_id` and `nonce_prefix`, is uploaded with
  /// captions of the current version and an `object.reencrypt` is queued;
  /// every [reencryptProgressEvery] objects (and after the last one) a
  /// `keys.reencrypt_progress` follows. Then the containers with a file
  /// that has an old FK, each as one unit (CRYPTO-4.5-g): `upto_object`
  /// does not cover them, the set is taken from the state. Returns the
  /// number of objects done (files of containers among them).
  Future<int> run({int limit = 1 << 30}) async {
    if (engine.needsPassword || engine.readOnly) return 0;
    if (engine.keys.currentVersion != engine.keyVersion) return 0;
    _settleInterrupted();
    var done = 0;
    // Progress never moves past an object that failed (a part missing or
    // unreadable now): it stays a candidate for the next run and on other
    // devices, and the rotation does not complete with it (item 4).
    Uint8List? safe;
    var failed = false;
    var sinceProgress = 0;
    final above = candidates();
    // A `keys.rotate` read meanwhile whose key this device lacks: what it
    // uploads now would be under an old key again (CRYPTO-4.5-g).
    bool stop() =>
        done >= limit || engine.keys.currentVersion != engine.keyVersion;
    for (final id in above) {
      if (stop()) break;
      final ok = await _reencryptOne(id);
      if (ok == null) continue;
      if (!ok) {
        failed = true;
        continue;
      }
      done++;
      if (!failed) {
        safe = id;
        if (++sinceProgress == reencryptProgressEvery) {
          _progress(id);
          sinceProgress = 0;
        }
      }
    }
    // The end of a run (also one cut short by [limit]) is a progress point.
    if (safe != null && sinceProgress > 0) _progress(safe);
    // CRYPTO-4.5-c item 4: old objects below the cursor that are live again.
    // The cursor does not move back: no `keys.reencrypt_progress` for them.
    final walked = {for (final id in above) hexOf(id)};
    for (final id in candidates(fromStart: true)) {
      if (stop()) break;
      if (walked.contains(hexOf(id))) continue;
      if (await _reencryptOne(id) ?? false) done++;
    }
    final c = containers;
    if (c != null) {
      c.settle(); // what an interrupted rotation left
      for (final id in containerCandidates()) {
        if (stop()) break;
        done += await c.rotate(id);
      }
    }
    return done;
  }

  /// SYNC-4.3-g, item 2: re-encrypts the objects only this device knows to
  /// be old. No `keys.reencrypt_progress`: the cursor is of [run]. An object
  /// the channel fails on is left to the next window. Returns the number of
  /// objects done.
  Future<int> runHidden() async {
    bool stop() => engine.keys.currentVersion != engine.keyVersion;
    if (engine.needsPassword || engine.readOnly || stop()) return 0;
    _settleInterrupted();
    final hidden = {
      for (final id in engine.oldByUpload(hidden: true)) hexOf(id),
    };
    if (hidden.isEmpty) return 0;
    var done = 0;
    for (final id in candidates(fromStart: true)) {
      if (stop()) return done;
      if (!hidden.contains(hexOf(id))) continue;
      done += await _orLeave(
        () async => await _reencryptOne(id) ?? false ? 1 : 0,
      );
    }
    final c = containers;
    if (c == null) return done;
    c.settle(); // what an interrupted rotation left
    for (final id in containerCandidates()) {
      if (stop()) break;
      if (hidden.contains(hexOf(id))) {
        done += await _orLeave(() => c.rotate(id));
      }
    }
    return done;
  }

  /// SYNC-4.3-g, item 2: the channel failing on one object does not end the
  /// maintenance window; what concerns the account or the whole channel does.
  static Future<int> _orLeave(Future<int> Function() one) async {
    try {
      return await one();
    } on AccountProblem {
      rethrow;
    } on ChannelUnfit {
      rethrow;
    } on ChannelException {
      return 0;
    }
  }

  /// SYNC-4.3-g, item 2: an upload of a run that was killed before its
  /// `object.reencrypt` was queued is given up: its documents are deleted,
  /// not adopted as a second file.
  void _settleInterrupted() {
    if (!(containers?.readToEnd() ?? true)) return;
    final queued = {
      for (final op in engine.pendingOps())
        if (op.type == 'object.reencrypt') hexOf(op.id('new_object_id')),
    };
    for (final r in _sql.select(
      'SELECT object_id, replaces FROM own_uploads WHERE abandoned = 0 AND '
      'adopted = 0 AND replaces IS NOT NULL AND object_id NOT IN '
      '(SELECT object_id FROM objects)',
    )) {
      final id = r['object_id']! as Uint8List;
      if (queued.contains(hexOf(id)) ||
          engine.reencrypting.contains(hexOf(r['replaces']! as Uint8List))) {
        continue;
      }
      engine.abandonOwnUpload(id);
    }
  }

  void _progress(Uint8List upto) => engine.enqueue([
    KnownOp('keys.reencrypt_progress', {'upto_object': upto}),
  ], nowMs: 0);

  /// True when done, false when it failed or another run is at it, null
  /// when nothing is left to do (SYNC-4.3-g, item 2: the lists of two runs
  /// overlap).
  Future<bool?> _reencryptOne(Uint8List oldId) async {
    final key = hexOf(oldId);
    if (engine.reencrypting.contains(key)) return false;
    if (!_sql.exists(
          'SELECT 1 FROM objects WHERE object_id = ? AND state = 0',
          [oldId],
        ) ||
        _sql.exists(
          'SELECT 1 FROM own_uploads WHERE replaces = ? AND abandoned = 0 '
          'AND adopted = 0 AND object_id NOT IN (SELECT object_id FROM objects)',
          [oldId],
        )) {
      return null;
    }
    engine.reencrypting.add(key);
    try {
      return await _reencrypt(oldId);
    } finally {
      engine.reencrypting.remove(key);
    }
  }

  Future<bool> _reencrypt(Uint8List oldId) async {
    final o = _sql.one('SELECT * FROM objects WHERE object_id = ?', [oldId])!;
    final type = ObjectType.fromCode(o['type']! as int);
    final size = o['size']! as int;
    final msgIds = (cborDecode(o['part_msg_ids']! as Uint8List)! as List)
        .cast<int>();
    final hashes = (cborDecode(o['part_hashes']! as Uint8List)! as List)
        .cast<Uint8List>();
    final files = <Uint8List>[];
    try {
      for (var i = 0; i < msgIds.length; i++) {
        final f = await channel.downloadDocument(msgIds[i]);
        verifyPartHash(engine.crypto, f, hashes[i]);
        files.add(f);
      }
    } on ChannelNotFound {
      return false;
    } on MnemosCryptoException {
      return false;
    }
    // Caption fields of the original first part (mtime), path of the node.
    final first = (await channel.getMessages([msgIds.first])).first;
    final cap = first == null
        ? null
        : openPartCaption(
            crypto: engine.crypto,
            keys: engine.keys,
            entry: first,
          );
    // SYNC-10-f: `hd` is decided again; without it a path of the old caption
    // must not name the hidden folder.
    bool isHidden() =>
        type == ObjectType.file &&
        engine.optimisticNodes(
          (_) => objectIsHidden(engine, oldId),
          nowSeconds: 0,
        );
    final hidden = isHidden();
    final current = engine.optimisticNodes(
      (sql) => objectPath(sql, oldId),
      nowSeconds: 0,
    );
    final path =
        current ??
        ((cap?.caption.hidden ?? false) && !hidden ? null : cap?.caption.path);
    final oldFk = engine.crypto.secureCopy(
      Uint8List.fromList(o['fk']! as Uint8List),
    );
    try {
      final reader = await ObjectReader.open(
        crypto: engine.crypto,
        fk: oldFk,
        source: MemoryPartSource(files),
        dataLength: size,
        partCount: files.length,
        expectedObjectId: oldId,
        expectedType: type,
      );
      try {
        final re = reencryptObject(engine.crypto, reader);
        var queued = false;
        try {
          final builders = <BytesBuilder>[];
          await for (final piece in re.parts) {
            while (builders.length <= piece.partIndex) {
              builders.add(BytesBuilder(copy: false));
            }
            builders[piece.partIndex].add(piece.bytes);
          }
          final newFiles = [for (final b in builders) b.takeBytes()];
          final rawFk = re.fk.extractBytes();
          engine.noteOwnUpload(re.header.objectId, rawFk, replaces: oldId);
          final parts = await sendObjectParts(
            crypto: engine.crypto,
            keys: engine.keys,
            channel: channel,
            objectId: re.header.objectId,
            type: type,
            files: newFiles,
            size: size,
            mtimeMs: cap?.caption.mtime ?? 0,
            mime: (o['mime'] as String?) ?? 'application/octet-stream',
            fk: rawFk,
            cid: o['cid'] as Uint8List?,
            path: path,
            hidden: () => hidden || isHidden(),
          );
          engine.recordOwnParts(re.header.objectId, [
            for (final p in parts) (p.msgId, p.keyVersion),
          ]);
          engine.enqueue([
            KnownOp('object.reencrypt', {
              'old_object_id': oldId,
              'new_object_id': re.header.objectId,
              'fk': rawFk,
              'parts': [
                for (final p in parts)
                  {'msg_id': p.msgId, 'part_hash': p.partHash},
              ],
            }),
          ], nowMs: 0);
          queued = true;
          return true;
        } finally {
          if (!queued) engine.abandonOwnUpload(re.header.objectId);
          re.fk.dispose();
        }
      } finally {
        reader.close();
      }
    } on MnemosCryptoException {
      return false;
    } finally {
      oldFk.dispose();
    }
  }

  // ================================================ SYNC-4.1-e point 3

  /// Own parts placed after the last winning rotation with captions of an
  /// older key version: readers reject them (CRYPTO-4.5-e). Not of a
  /// container ([resealCaptions]) nor of a collected object, nor of one that
  /// waits for it without a node or a version: its content has moved, whether
  /// it is hidden now is not seen here (SYNC-10-f).
  List<int> partsToReseal() => [
    for (final r in _sql.select(
      'SELECT msg_id FROM own_parts WHERE msg_id > ? AND key_version < ? '
      'AND object_id NOT IN (SELECT object_id FROM objects WHERE type = 7 '
      'OR state = 3 OR (state = 2 AND object_id NOT IN (SELECT object_id '
      'FROM nodes WHERE object_id IS NOT NULL) AND object_id NOT IN (SELECT '
      'object_id FROM versions WHERE object_id IS NOT NULL))) '
      'ORDER BY msg_id',
      [engine.afterRotation, engine.keyVersion],
    ))
      r['msg_id']! as int,
  ];

  /// Re-seals the captions of [partsToReseal] with the current key version
  /// (the caption is edited, the file stays). Returns how many. Never of a
  /// container: its old caption is how other devices know not to repack it
  /// (SYNC-4.1-e, item 4). What the channel fails on is left to the next
  /// window.
  Future<int> resealCaptions() async {
    if (engine.writesBlocked ||
        engine.keys.currentVersion != engine.keyVersion) {
      return 0;
    }
    final ids = partsToReseal();
    var done = 0;
    for (var i = 0; i < ids.length; i += StorageChannel.batch) {
      final end = i + StorageChannel.batch < ids.length
          ? i + StorageChannel.batch
          : ids.length;
      done += await _orLeave(() => _reseal(ids.sublist(i, end)));
    }
    return done;
  }

  Future<int> _reseal(List<int> ids) async {
    final codec = EnvelopeCodec(engine.crypto, engine.keys);
    var done = 0;
    for (final e in (await channel.getMessages(ids)).nonNulls) {
      final c = openPartCaption(
        crypto: engine.crypto,
        keys: engine.keys,
        entry: e,
      );
      if (c == null || c.caption.type == ObjectType.container) continue;
      done += await _orLeave(() async {
        final text = codec.sealCaption(
          objectId: c.caption.objectId,
          partIndex: c.caption.partIndex,
          plaintext: _resealed(c.caption).encode(),
        );
        await channel.editCaption(e.id, text);
        // The version it was sent with stays: the old caption was in the
        // channel (CRYPTO-4.5-g, «старый по загрузке»).
        _sql.exec(
          'UPDATE own_parts SET sent_version = coalesce(sent_version, '
          'key_version), key_version = ? WHERE msg_id = ?',
          [engine.keys.currentVersion, e.id],
        );
        return 1;
      });
    }
    return done;
  }

  /// SYNC-4.1-e, item 4: the caption [c] with `hd` and the path decided
  /// again (SYNC-10-f): the folder of the file may be hidden since. Without
  /// a node both stay.
  Caption _resealed(Caption c) {
    if (c.type != ObjectType.file) return c;
    final (hidden, path) = engine.optimisticNodes(
      (sql) =>
          (objectIsHidden(engine, c.objectId), objectPath(sql, c.objectId)),
      nowSeconds: 0,
    );
    return Caption(
      objectId: c.objectId,
      type: c.type,
      partIndex: c.partIndex,
      partCount: c.partCount,
      size: c.size,
      mtime: c.mtime,
      mime: c.mime,
      partHash: c.partHash,
      fk: c.fk,
      cid: c.cid,
      path: path ?? c.path,
      pathTruncated: path == null && c.pathTruncated,
      hidden: hidden || path == null && c.hidden,
    );
  }

  // ========================================================== status

  RotationStatus status() {
    final rot = engine.lastRotation();
    if (rot == null &&
        engine.keyVersion == 1 &&
        // The state may be rebuilt just now (SyncEngine.resetForRebuild).
        engine.keys.currentVersion == 1 &&
        engine.rotationBound() == null) {
      return const RotationStatus.none();
    }
    final old = _oldArgs();
    // Without the cursor: it orders the walk, it does not say what is left.
    final remaining =
        candidates(fromStart: true).length + _filesInContainers(old);
    final skip = skipped();
    if (rot == null) {
      return RotationStatus.unknown(remaining: remaining, skipped: skip);
    }
    final (msg, date) = rot;
    final awaiting =
        _sql.one(
              'SELECT count(*) AS n FROM objects o WHERE $_oldObject '
              'AND o.state = 2',
              old,
            )!['n']!
            as int;
    // SYNC-7.2-c: collected, but the document is still in the channel.
    final held = [
      for (final id in engine.heldContainers().values)
        if (_sql.exists(
          'SELECT 1 FROM objects o WHERE $_oldObject AND o.object_id = ?',
          [...old, id],
        ))
          id,
    ].length;
    final why = <HoldReason, int>{};
    for (final MapEntry(key: id, value: r)
        in (containers?.holds() ?? const <String, HoldReason>{}).entries) {
      if (_sql.exists(
        'SELECT 1 FROM objects o WHERE $_oldObject AND hex(o.object_id) = ?',
        [...old, id.toUpperCase()],
      )) {
        why[r] = (why[r] ?? 0) + 1;
      }
    }
    final reencrypted =
        _sql.one(
              'SELECT count(*) AS n FROM objects o WHERE $_oldFile '
              'AND o.state IN (2, 3)',
              old,
            )!['n']!
            as int;
    final compactMsg = (_sql.meta('history_compact_msg') as int?) ?? 0;
    final last = _sql.local('last_reencrypt_date') as int?;
    return RotationStatus(
      lastReencryptDate: last != null && last >= date ? last : null,
      mirrorsWaiting: _mirrorsWaiting(old, compactMsg > msg ? compactMsg : 0),
      total: remaining + skip.length + reencrypted,
      remaining: remaining,
      skipped: skip,
      oldAwaitingGc: awaiting + held,
      held: why,
      compacted:
          compactMsg > msg && _sql.local('compaction_done') == compactMsg,
    );
  }

  /// SYNC-12.1-c (CRYPTO_SPEC.md 4.5, item 6): every enabled mirror must
  /// hold the last `object.gc` of the old objects and the compaction after
  /// the rotation. A position this device does not know (collected before
  /// the snapshot it loaded) counts as that snapshot's position.
  List<Uint8List> _mirrorsWaiting(List<Object?> oldArgs, int compactMsg) {
    final old = _sql.one(
      'SELECT count(*) AS n, max(g.msg_id) AS m, count(g.msg_id) AS k FROM '
      'objects o LEFT JOIN gc_msgs g ON g.object_id = o.object_id WHERE '
      '$_oldObject AND o.state = 3',
      oldArgs,
    )!;
    var need = (old['m'] as int?) ?? 0;
    if ((old['k']! as int) < (old['n']! as int)) {
      final base = engine.loadedSnapshotUpto ?? engine.appliedUpto;
      if (base > need) need = base;
    }
    if (compactMsg > need) need = compactMsg;
    if (need == 0) return const [];
    return [
      for (final r in _sql.select(
        'SELECT mirror_id FROM mirrors WHERE enabled = 1 AND '
        '(seen_upto_msg IS NULL OR seen_upto_msg < ?) ORDER BY mirror_id',
        [need],
      ))
        r['mirror_id']! as Uint8List,
    ];
  }
}
