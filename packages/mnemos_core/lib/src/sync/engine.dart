/// Journal engine of one profile: applies the channel in `msg_id` order
/// (INDEX_SYNC_SPEC.md 5.1), sends own records one at a time (4.1) and shows
/// own unsent operations on top (optimistic layer).
///
/// Transport-agnostic: the caller feeds channel messages in ascending order
/// and sends the texts this engine hands out (stage 2d wires it to TDLib).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:sqlite3/common.dart';

import '../crypto/bytes.dart';
import '../crypto/envelope.dart';
import '../crypto/errors.dart';
import '../crypto/key_hierarchy.dart';
import '../crypto/keys_selection.dart' show AcceptedKeys;
import '../crypto/primitives.dart';
import '../db/schema.dart';
import '../format/part_header.dart';
import '../db/sql.dart';
import '../format/cbor.dart';
import 'apply.dart';
import 'ids.dart';
import 'journal_record.dart';
import 'ops.dart';
import 'object_io.dart' show openPartCaption;
import 'recovery.dart'
    show PathPlacer, contentIsHidden, entryStaysOut, isHiddenPlace;
import 'seen_ops.dart';
import 'snapshot_file.dart';
import 'state_hash.dart' as sh;
import '../backend/channel_errors.dart' show ChannelNotFound;
import '../backend/storage_channel.dart' show ChannelEntry, parsePartFileName;

/// A message of the storage channel, as the engine needs it.
final class ChannelMessage {
  const ChannelMessage({
    required this.id,
    required this.date,
    this.text,
    this.fileName,
    this.caption,
  });

  /// The same message as the channel returns it.
  factory ChannelMessage.of(ChannelEntry e) => ChannelMessage(
    id: e.id,
    date: e.date,
    text: e.text,
    fileName: e.fileName,
    caption: e.caption,
  );

  /// Telegram `msg_id` (strictly increasing in the channel).
  final int id;

  /// Message date from the Telegram server, seconds (SYNC-5.7-a).
  final int date;

  /// Text of a text message (journal records start with `μj1:`); null for
  /// documents (object parts, `keys.bin`), which apply does not read.
  final String? text;

  /// Document file name and caption: apply does not read them; the engine
  /// only remembers snapshots it sees (INDEX_SYNC_SPEC.md 6.2, 6.4).
  final String? fileName;
  final String? caption;
}

/// Loads and decrypts a journal block (type-4 object) and returns its
/// plaintext `gzip(CBOR([op…]))` (stage 2d: download by msg ids, check
/// `part_hash`, decrypt with `fk`).
///
/// Contract: a [MnemosCryptoException] means the block failed its integrity
/// check (`part_hash`, decryption): the record is skipped as not authentic.
/// Any other exception is treated as transient (network, cache): it escapes
/// [SyncEngine.ingest], the position does not move and the caller retries.
typedef JournalBlockLoader = Future<Uint8List> Function(JournalBlockRef ref);

/// Why apply stopped. The position stays before the message; feed the same
/// message again once the cause is gone.
enum StopReason {
  /// An operation or rules version this code does not know (SYNC-4.2-u).
  readOnly,

  /// A winning `keys.rotate` to a version this device has no MK for
  /// (CRYPTO-4.5-b): sync stops until the user enters the password.
  needsPassword,

  /// `state_hash` differs from a `checkpoint` (SYNC-6.6-a): rebuild from
  /// the start ([SyncEngine.resetForRebuild]) and feed the channel again.
  hashMismatch,

  /// SYNC-4.4-b: the journal block of an authentic record cannot be read
  /// (a part deleted or damaged). Apply stops on it and retries at the next
  /// sync; only the user may skip it ([SyncEngine.skipUnavailableBlock]).
  blockUnavailable,
}

sealed class IngestResult {
  const IngestResult();
}

/// The message was processed (applied, or nothing to apply).
final class Ingested extends IngestResult {
  const Ingested({this.applied = false});

  /// A journal record was applied.
  final bool applied;
}

/// The message was skipped: a duplicate `(dev, seq)`, a record of a retired
/// device, or an integrity problem (rejected or unreadable record).
final class Skipped extends IngestResult {
  const Skipped(this.reason);
  final String reason;
}

final class Stopped extends IngestResult {
  const Stopped(this.reason, [this.detail = '']);
  final StopReason reason;
  final String detail;
}

/// A record ready to send. If [blockPlaintext] is set, the caller uploads it
/// as a type-4 object, then calls [SyncEngine.attachBlock] and asks again.
final class OutgoingRecord {
  const OutgoingRecord._(this.seq, this.text, this.blockPlaintext);
  final int seq;
  final String? text;
  final Uint8List? blockPlaintext;
}

/// States of a pending record (local table `pending_records`).
abstract final class _Rec {
  static const ready = 0;
  static const sent = 1;
  static const retry = 2;
}

/// Most operations in one record.
const int maxOpsPerRecord = 2000;

/// Most CBOR items in the operations of one record: half the decoder limit
/// ([CborLimits.maxItems]), so every record this code writes can be read.
const int maxItemsPerRecord = CborLimits.maxItems ~/ 2;

/// Most CBOR bytes of the operations of one record: half the block limit.
const int maxOpBytesPerRecord = maxBlockPlainBytes ~/ 2;

/// Number of CBOR data items in [v] (map keys included), as the decoder
/// counts them for [CborLimits.maxItems].
int cborItemCount(Object? v) => switch (v) {
  Uint8List() => 1, // a byte string is one item, not a list
  final Map<Object?, Object?> m =>
    1 +
        m.entries.fold(
          0,
          (n, e) => n + cborItemCount(e.key) + cborItemCount(e.value),
        ),
  final List<Object?> l => 1 + l.fold(0, (n, e) => n + cborItemCount(e)),
  _ => 1,
};

/// SYNC-6.6-a: an unchecked checkpoint is due after this many operations.
const int checkpointEvery = 1000;

/// SYNC-5.7-b: the clock may differ from a fresh message date by this much.
const int clockToleranceSeconds = 3600;

/// SYNC-4.5-h: the groups of a repack or a rotation are sent only within
/// 12 hours of the date of the message of their new container.
const int containerRegistrationLimitSeconds = 12 * 3600;

/// SYNC-5.5-g: a gap is reported when not closed after this many seconds.
const int gapWarningSeconds = 600;

/// Missing seq numbers tracked per record: a huge jump (bug or forgery by a
/// JK holder) must not stall ingest; the warning only needs the first ones.
const int maxTrackedGaps = 1000;

final class SyncEngine {
  SyncEngine({
    required CommonDatabase db,
    required this._crypto,
    required this._keys,
    required this._storageId,
    required this._deviceId,
    this._blockLoader,
  }) : _db = db,
       _sql = Sql(db) {
    createSchema(db);
  }

  final CommonDatabase _db;
  final Sql _sql;
  final CryptoPrimitives _crypto;
  final KeyRing _keys;
  final Uint8List _storageId;
  final Uint8List _deviceId;
  final JournalBlockLoader? _blockLoader;

  /// SYNC-12.2-b: used only while `skip_checkpoints` is set.
  SkippedPurges _skipped = SkippedPurges();

  /// SYNC-12.2-c: set while a mirror is read back.
  JournalGap? _gap;

  Sql get sql => _sql;
  Uint8List get deviceId => _deviceId;
  CommonDatabase get db => _db;
  CryptoPrimitives get crypto => _crypto;
  KeyRing get keys => _keys;
  Uint8List get storageId => _storageId;

  // ================================================================ state

  /// Last channel message processed (meta, positional, not hashed).
  int get appliedUpto => _sql.metaInt('applied_upto_msg', 0);

  int get keyVersion => _sql.metaInt('key_version', 1);
  int get rulesVersion => _sql.metaInt('rules_version', 1);

  /// Read-only after an unknown operation (SYNC-4.2-u) or a confirmed
  /// `state_hash` mismatch (SYNC-6.6-a): nothing is sent.
  String? get readOnlyReason => _sql.local('read_only') as String?;
  bool get readOnly => readOnlyReason != null;

  /// CRYPTO-4.5-b: the current key version is not in the key ring.
  bool get needsPassword => !_keys.hasVersion(keyVersion);

  /// Records skipped as not authentic or rejected (CRYPTO-6, 4.5-e).
  int get integrityWarnings => (_sql.local('integrity_warnings') as int?) ?? 0;

  SeenOps get seenOps => SeenOps.decode(_sql.metaRaw('seen_ops'));

  Uint8List stateHash() => sh.stateHash(_sql, _crypto);

  /// Clears read-only after the app was updated: apply resumes at the same
  /// message (section 4.2).
  void resume() => _sql.setLocal('read_only', null);

  /// SYNC-6.6-a reaction: drop the synced state; the caller then feeds the
  /// channel from the start of history. The same checkpoint failing again
  /// after the rebuild makes the profile read-only.
  void resetForRebuild() {
    _tx(() {
      // The checkpoint that failed: failing again after this rebuild is final.
      _sql.setLocal('rebuilt_for', _sql.local('mismatch_at'));
      final epoch = channelEpoch;
      _notePlaces();
      clearSyncedState(_db);
      // SYNC-5.8-a: the empty state already carries rules_version = 1.
      seedSyncedState(_db);
      // CRYPTO-6-d / SYNC-6.6-c: the channel keeps its epoch; records of
      // another epoch must not open while the state is rebuilt.
      if (epoch > 0) _sql.setMeta('channel_epoch', epoch);
      _sql.setLocal('last_journal_msg', null);
      _sql.setLocal('block_stop_msg', null);
      _sql.setLocal('ops_since_checkpoint', null);
      _sql.setLocal('snapshot_upto', null);
      _sql.setLocal('snapshot_key_version', null);
      _sql.exec('UPDATE pending_records SET sent_msg_id = NULL');
    });
  }

  // =============================================================== ingest

  /// Processes the next channel message. Messages must come in strictly
  /// increasing `msg_id` order; an id not above [appliedUpto] is ignored.
  Future<IngestResult> ingest(ChannelMessage m) async {
    if (m.id <= appliedUpto) return const Skipped('already processed');
    if (readOnly) return Stopped(StopReason.readOnly, readOnlyReason!);
    if (needsPassword) {
      return Stopped(StopReason.needsPassword, 'key_version $keyVersion');
    }
    final text = m.text;
    if (text == null || !text.startsWith(EnvelopeFormat.journalPrefix)) {
      _tx(() {
        _noteDocument(m);
        _advance(m.id);
      });
      return const Ingested();
    }
    _bumpHighWater(m.id);

    // ---- open the envelope (CRYPTO-6, CRYPTO-4.5-e) -------------------
    final int kv;
    try {
      kv = journalKeyVersionOf(text);
    } on MnemosCryptoException {
      return _skip(m, 'not a journal envelope');
    }
    final min = keyVersion;
    if (kv < min) {
      // CRYPTO-4.5-e: an old-version record after a winning rotation. If it
      // is our own, it is not confirmed: re-seal and resend (SYNC-4.1-e).
      _retryIfOwn(m, text, kv);
      return _skip(m, 'key_version $kv older than $min');
    }
    if (kv > min || !_keys.hasVersion(kv)) {
      // No winning rotation to this version: unreadable, skipped (CRYPTO-6).
      if (_gap != null) await _noteUnapplied(text, kv);
      return _skip(m, 'unknown key_version $kv');
    }
    // CRYPTO-6-d: sealed in the epoch of the state E; E + 1 only for the
    // record that switches to it (checked once decoded).
    final epoch = channelEpoch;
    final codec = EnvelopeCodec(_crypto, _keys);
    Uint8List padded;
    var nextEpoch = false;
    try {
      padded = codec.openJournalPadded(
        text,
        storageId: _storageId,
        channelEpoch: epoch,
        minKeyVersion: min,
      );
    } on MnemosCryptoException {
      try {
        padded = codec.openJournalPadded(
          text,
          storageId: _storageId,
          channelEpoch: epoch + 1,
          minKeyVersion: min,
        );
        nextEpoch = true;
      } on MnemosCryptoException {
        if (_gap != null) await _noteUnapplied(text, kv);
        return _skip(m, 'not authentic');
      }
    }

    // ---- decode the record (SYNC-4.4-a) --------------------------------
    // CRYPTO-6-c: the envelope is authentic, so a bad padding is a record
    // not understood (stop, SYNC-4.2-u), like bad gzip or CBOR inside it;
    // this holds for a record opened in epoch E + 1 too (CRYPTO-6-d).
    final JournalRecord record;
    try {
      final Uint8List payload;
      try {
        payload = unpadJournalPayload(padded);
      } on MalformedDataException catch (e) {
        throw RecordFormatException('padding: ${e.message}');
      }
      record = decodeRecordPayload(payload);
    } on RecordFormatException catch (e) {
      return _stopReadOnly(e.message);
    }
    if (nextEpoch &&
        !(record.ops ?? const <Op>[]).any(
          (o) =>
              o is KnownOp &&
              o.type == 'channel.switch' &&
              o['epoch'] == epoch + 1,
        )) {
      if (_gap != null) await _noteUnapplied(text, kv);
      return _skip(m, 'channel epoch ${epoch + 1} without channel.switch');
    }
    _noteMax('hw_record', m.id);
    final keyVersionBefore = keyVersion;

    // ---- duplicates and retired devices first (5.1, 5.5) --------------
    final seen = seenOps;
    final own = bytesEqual(record.dev, _deviceId);
    if (seen.contains(record.dev, record.seq)) {
      // SYNC-5.5-o: an own duplicate confirms the pending record only when
      // it carries the same operations (a database restored from an old
      // copy may have numbered other operations with the same seq).
      if (own) {
        final dupOps = record.ops;
        final dupBlock = record.block;
        _tx(() {
          _noteOwnSeq(record.seq);
          final same = dupBlock != null
              ? _sameBlockAsPending(record.seq, dupBlock)
              : _sameAsPending(record.seq, dupOps!);
          if (same) {
            _confirmOwn(record.seq);
          } else {
            _renumberPendingFrom(record.seq);
          }
        });
      }
      _tx(() => _advance(m.id));
      return const Skipped('duplicate (dev, seq)');
    }
    if (_sql.exists(
      'SELECT 1 FROM devices WHERE device_id = ? AND retired = 1',
      [record.dev],
    )) {
      _tx(() => _advance(m.id));
      return const Skipped('retired device');
    }

    // ---- operations; anything not understood stops (SYNC-4.2-u) -------
    List<Op> ops;
    final block = record.block;
    if (block != null) {
      final loader = _blockLoader;
      if (loader == null) {
        throw StateError('a journal block needs a JournalBlockLoader');
      }
      Uint8List? plain;
      String? unavailable;
      try {
        plain = await loader(block);
      } on NeedsNewerVersionException catch (e) {
        // Not understood is not unavailable: update the app (SYNC-4.2-u).
        return _stopReadOnly(e.toString());
      } on MnemosCryptoException catch (e) {
        unavailable = e.toString();
      } on ChannelNotFound catch (e) {
        unavailable = e.toString();
      }
      if (plain == null) {
        if (_sql.local('skip_block_msg') == m.id) {
          // The user chose to skip it (kept for a replay after a rebuild):
          // no seen_ops; the next checkpoint tells whether the state
          // diverged (6.6).
          _tx(() {
            _sql.setLocal('block_stop_msg', null);
            _advance(m.id);
          });
          return const Skipped('unavailable journal block skipped by the user');
        }
        return _blockUnavailable(m, unavailable!);
      }
      if (_sql.local('block_stop_msg') == m.id) {
        _sql.setLocal('block_stop_msg', null);
      }
      try {
        if (plain.length != block.size) {
          throw const RecordFormatException('journal block size mismatch');
        }
        ops = decodeBlockPlaintext(plain);
      } on RecordFormatException catch (e) {
        return _stopReadOnly(e.message);
      }
    } else {
      ops = record.ops!;
    }
    final unknown = ops.whereType<UnknownOp>().firstOrNull;
    if (unknown != null) {
      return _stopReadOnly('unknown operation ${unknown.type}');
    }

    _gap?.last = (record.dev, record.seq);

    // ---- checkpoints (SYNC-6.6-b): compare before this record --------
    final checks = ops.whereType<KnownOp>().where(
      (o) => o.type == 'checkpoint',
    );
    for (final c in checks) {
      final result = _verifyCheckpoint(c, m.id);
      if (result != null) return result;
    }

    // ---- apply the whole record atomically ---------------------------
    try {
      _tx(() {
        final rules = rulesFor(rulesVersion, _sql, _crypto);
        var index = 0;
        var rulesNow = rulesVersion;
        var r = rules;
        // One context per record: `addedInRecord` spans its operations,
        // `rules.upgrade` included (SYNC-7.3-d).
        final ctx = ApplyContext(
          msgId: m.id,
          date: m.date,
          dev: record.dev,
          sealedKeyVersion: kv,
          skipped: _emergency ? _skipped : null,
          gap: _gap,
        );
        for (final op in ops.cast<KnownOp>()) {
          if (r.apply(op, ctx)) {
            if (op.type == 'object.reencrypt') _noteMoved(op);
            _noteMirrorMove(op);
          }
          _logAction(m, index++, op, record.dev);
          if (rulesVersion != rulesNow) {
            // rules.upgrade: later operations use the new rules (5.8).
            rulesNow = rulesVersion;
            r = rulesFor(rulesNow, _sql, _crypto);
          }
        }
        seen.add(record.dev, record.seq);
        _sql.setMetaRaw('seen_ops', seen.encode());
        _noteApplied(m, record, ops.cast<KnownOp>(), own, keyVersionBefore);
        _settlePairs();
        _trackGaps(seen, record.dev, record.seq, m.date);
        _sql.setLocal('last_journal_msg', m.id);
        _sql.setLocal(
          'ops_since_checkpoint',
          ((_sql.local('ops_since_checkpoint') as int?) ?? 0) + ops.length,
        );
        _advance(m.id);
        if (own) {
          _confirmAppliedOwn(record, ops.cast<KnownOp>(), m.id);
          _noteMax('last_own_msg', m.id);
        }
      });
    } on StopApply catch (e) {
      return _stopReadOnly(e.reason);
    }
    return const Ingested(applied: true);
  }

  IngestResult? _verifyCheckpoint(KnownOp c, int at) {
    // SYNC-12.2-b: a state restored through an emergency mirror map has
    // other message dates; its checkpoints cannot match and are skipped
    // until the channel switch writes a new one.
    if (_emergency || _gap?.compare == false) return null;
    final upto = c.integer('upto_msg');
    final last = (_sql.local('last_journal_msg') as int?) ?? 0;
    // SYNC-6.6-b: only when no record was applied after upto_msg, and under
    // the same rules version; otherwise unverifiable and skipped.
    if (last > upto || upto > appliedUpto) return null;
    if (c.integer('rules_version') != rulesVersion) return null;
    _sql.setLocal('ops_since_checkpoint', 0);
    if (bytesEqual(stateHash(), c.id('state_hash'))) {
      _sql.setLocal('last_checkpoint_ok', upto);
      _sql.setLocal('mismatch_open', null);
      return null;
    }
    _sql.setLocal('mismatch_open', upto);
    // Reading a mirror back, the caller decides (SYNC-12.2-c).
    if (_gap == null &&
        _sql.local('mismatch_at') == at &&
        _sql.local('rebuilt_for') == at) {
      // Rebuilt and the same checkpoint still differs: read-only (6.6).
      return _stopReadOnly('state_hash mismatch after rebuild');
    }
    _sql.setLocal('mismatch_at', at);
    return const Stopped(StopReason.hashMismatch, 'state_hash mismatch');
  }

  /// Finds our own record among rejected old-version ones: by the message id
  /// the transport reported or, when that id is unknown (crash before
  /// `onSendSucceeded`, rebuild), by opening it with the old JK.
  void _retryIfOwn(ChannelMessage m, String text, int kv) {
    _sql.exec(
      'UPDATE pending_records SET state = ?, sent_msg_id = NULL '
      'WHERE sent_msg_id = ?',
      [_Rec.retry, m.id],
    );
    if (_sql.changes > 0 || !_keys.hasVersion(kv)) return;
    try {
      final r = decodeRecordPayload(
        EnvelopeCodec(_crypto, _keys).openJournal(
          text,
          storageId: _storageId,
          channelEpoch: channelEpoch,
          minKeyVersion: kv,
        ),
      );
      if (!bytesEqual(r.dev, _deviceId)) return;
      _noteOwnSeq(r.seq);
      _sql.exec(
        'UPDATE pending_records SET state = ?, sent_msg_id = NULL '
        'WHERE seq = ?',
        [_Rec.retry, r.seq],
      );
    } on MnemosCryptoException {
      // Not authentic: nothing of ours.
    } on RecordFormatException {
      // Not readable: nothing of ours.
    }
  }

  void _advance(int msgId) => _sql.setMeta('applied_upto_msg', msgId);

  void _bumpHighWater(int msgId) {
    final hw = (_sql.local('high_water') as int?) ?? 0;
    if (msgId > hw) _sql.setLocal('high_water', msgId);
  }

  Stopped _blockUnavailable(ChannelMessage m, String why) {
    if (_sql.local('block_stop_msg') != m.id) {
      _tx(() {
        _sql.setLocal('integrity_warnings', integrityWarnings + 1);
        _sql.setLocal('block_stop_msg', m.id);
      });
    }
    return Stopped(StopReason.blockUnavailable, 'msg ${m.id}: $why');
  }

  /// SYNC-4.4-b: the message apply stopped on because its journal block is
  /// unavailable, if any.
  int? get unavailableBlockMsg {
    final id = _sql.local('block_stop_msg') as int?;
    return id != null && id > appliedUpto ? id : null;
  }

  /// SYNC-4.4-b, «Пропустить недоступную запись»: the user skips the record
  /// apply stopped on. It is not added to `seen_ops`.
  void skipUnavailableBlock() {
    final id = unavailableBlockMsg;
    if (id != null) _sql.setLocal('skip_block_msg', id);
  }

  /// SYNC-12.2-b: the journal of an emergency mirror map is being applied.
  bool get _emergency => _sql.local('skip_checkpoints') == 1;

  /// SYNC-12.2-c: remembers a record skipped before apply for [historyGap].
  Future<void> _noteUnapplied(String text, int kv) async {
    final gap = _gap!;
    if (!_keys.hasVersion(kv)) {
      gap.newerKeyMissing = true; // an older one never gets here
      return;
    }
    final opened = EnvelopeCodec(_crypto, _keys).openJournalAnyEpoch(
      text,
      storageId: _storageId,
      maxEpoch: channelEpoch + maxEpochsAhead,
    );
    if (opened == null || opened.$1 < channelEpoch) return;
    final (epoch, padded) = opened;
    gap.unapplied.add((kv, epoch));
    // The state may still reach a later key version by a repeated
    // keys.rotate, and go past it; under its own version the record may be
    // of a holder of an old key (CRYPTO-4.5-e).
    final only = kv > keyVersion ? null : kv;
    for (final op in await _opsOfSkipped(padded) ?? const <Op?>[null]) {
      if (op is KnownOp && op.type != 'history.compact') continue;
      gap.unappliedStarts.add(
        op is KnownOp
            ? (
                only,
                hexOf(op.id('snapshot_object')),
                (epoch, op.integer('upto_msg')),
              )
            : (only, null, null),
      );
    }
  }

  /// Operations of a skipped authentic record; null if it cannot be read.
  /// A transient error of the block loader escapes, as in [ingest].
  Future<List<Op>?> _opsOfSkipped(Uint8List padded) async {
    try {
      final record = decodeRecordPayload(unpadJournalPayload(padded));
      final block = record.block;
      if (block == null) return record.ops;
      final plain = await _blockLoader!(block);
      return plain.length == block.size ? decodeBlockPlaintext(plain) : null;
    } on MnemosCryptoException {
      return null;
    } on RecordFormatException {
      return null;
    } on ChannelNotFound {
      return null;
    }
  }

  /// SYNC-12.2-c: every epoch is a restore into another channel, made by
  /// hand; trying them all takes about 50 ms for a planted message.
  static const maxEpochsAhead = 1000;

  Skipped _skip(ChannelMessage m, String reason) {
    _tx(() {
      _sql.setLocal('integrity_warnings', integrityWarnings + 1);
      _advance(m.id);
    });
    return Skipped(reason);
  }

  /// Makes the profile read-only (SYNC-6.6-c: no snapshot left to rebuild
  /// from and the start of history is known).
  Stopped stopReadOnly(String reason) => _stopReadOnly(reason);

  /// SYNC-6.6-c: whether the start of history is known — a compaction was
  /// applied, a loaded snapshot carried `history_start_msg`, or the channel
  /// is of a later epoch (its history starts at S'). Then a rebuild never
  /// starts from message 0: the journal before S is gone. Survives
  /// [resetForRebuild].
  bool get historyStartKnown =>
      ((_sql.local('history_start_known') as int?) ?? 0) > 0 ||
      channelEpoch > 0;

  void _noteHistoryStart(int msgId) {
    if (msgId > ((_sql.local('history_start_known') as int?) ?? 0)) {
      _sql.setLocal('history_start_known', msgId);
    }
  }

  Stopped _stopReadOnly(String reason) {
    _sql.setLocal('read_only', reason);
    return Stopped(StopReason.readOnly, reason);
  }

  void _logAction(ChannelMessage m, int index, KnownOp op, Uint8List dev) {
    Uint8List? subject;
    for (final k in const ['node_id', 'object_id', 'album_id', 'share_id']) {
      if (op.has(k) && op[k] is Uint8List) {
        subject = op.id(k);
        break;
      }
    }
    _sql.exec(
      'INSERT OR REPLACE INTO action_log(msg_id, op_index, type, dev, date, '
      'subject) VALUES (?, ?, ?, ?, ?, ?)',
      [m.id, index, op.type, dev, m.date, subject],
    );
  }

  // ========================================================= gaps, rollback

  void _trackGaps(SeenOps seen, Uint8List dev, int seq, int date) {
    _sql.exec('DELETE FROM seq_gaps WHERE dev = ? AND seq = ?', [dev, seq]);
    final missing = seen.gapsOf(dev, limit: maxTrackedGaps);
    for (final s in missing) {
      _sql.exec(
        'INSERT OR IGNORE INTO seq_gaps(dev, seq, since_date) VALUES (?, ?, ?)',
        [dev, s, date],
      );
    }
  }

  /// SYNC-5.5-g: devices with records missing for more than 10 minutes:
  /// hex(dev) → number of missing records. [nowSeconds] is the date of the
  /// newest channel message (or the device clock, for display only).
  Map<String, int> gapWarnings(int nowSeconds) {
    final out = <String, int>{};
    for (final r in _sql.select(
      'SELECT dev, count(*) AS n FROM seq_gaps WHERE since_date + ? <= ? '
      'GROUP BY dev ORDER BY dev',
      [gapWarningSeconds, nowSeconds],
    )) {
      out[hexOf(r['dev']! as Uint8List)] = r['n']! as int;
    }
    return out;
  }

  /// SYNC-5.5-r: the channel "got younger" when its newest message is below
  /// the highest journal message this device has seen, or a rollback was
  /// detected at a sync ([rollbackDetected]). Only a warning: the local
  /// state is never rolled back automatically.
  bool rollbackSuspected(int channelTopMsgId) {
    final hw = (_sql.local('high_water') as int?) ?? 0;
    return rollbackDetected || channelTopMsgId < hw;
  }

  void _noteMax(String key, int msgId) {
    final v = (_sql.local(key) as int?) ?? 0;
    if (msgId > v) _sql.setLocal(key, msgId);
  }

  /// SYNC-5.5-r (review C3): the messages to look up after each sync: the
  /// newest authentic journal record seen and the last own applied record.
  /// Those before the start of history may be gone legitimately ("Сжать
  /// историю") and are not asked for.
  /// [also]: the probes taken before the channel was read (the newest
  /// record then may have been dropped with new messages after it).
  List<int> rollbackProbe({Iterable<int> also = const []}) {
    final start = _sql.metaInt('history_start_msg', 0);
    return {
      for (final k in const ['hw_record', 'last_own_msg'])
        if (_sql.local(k) case final int id) id,
      ...also,
    }.where((id) => id > start).toList()..sort();
  }

  /// A rollback found at a sync; kept until the user decides
  /// ([resolveRollback]).
  bool get rollbackDetected => _sql.local('rollback_detected') == 1;

  void markRollback() => _sql.setLocal('rollback_detected', 1);

  /// The user accepted the rollback (or the state was sent anew): the
  /// warning goes and the probes start again from what follows.
  void resolveRollback() => _tx(() {
    for (final k in const ['rollback_detected', 'hw_record', 'last_own_msg']) {
      _sql.setLocal(k, null);
    }
    _sql.setLocal('high_water', appliedUpto);
  });

  // ======================================================= 2c bookkeeping

  /// SYNC-4.3-e, SYNC-4.3-f: a part document of an object this device
  /// began to send is its own (`own_parts`), even when the send never
  /// returned its message id; of an abandoned object it is deleted.
  void _noteOwnDocument(ChannelMessage m) {
    final name = parsePartFileName(m.fileName);
    if (name == null) return;
    final (hex, index) = name;
    final oid = hexDecode(hex);
    final own = _sql.one(
      'SELECT abandoned, fk_hash FROM own_uploads WHERE object_id = ?',
      [oid],
    );
    final fkHash = own?['fk_hash'] as Uint8List?;
    if (own == null || fkHash == null) return;
    // A name anyone in the channel can give: only a part whose caption
    // opens with the storage keys and names the same object and part is
    // taken for ours (adversary #108 recheck, N4), and only with the FK of
    // the upload: an old key opens and seals captions too, but does not give
    // the FK of a new upload (adversary #136, C1).
    final opened = m.caption == null
        ? null
        : openPartCaption(
            crypto: _crypto,
            keys: _keys,
            entry: ChannelEntry(
              id: m.id,
              date: m.date,
              fileName: m.fileName,
              caption: m.caption,
            ),
          );
    final c = opened?.caption;
    final fk = c?.fk;
    if (c == null ||
        fk == null ||
        !bytesEqual(c.objectId, oid) ||
        c.partIndex != index ||
        !bytesEqual(_crypto.blake2b(fk), fkHash)) {
      return;
    }
    _sql.exec(
      'INSERT OR IGNORE INTO own_parts(msg_id, object_id, part_index, '
      'key_version) VALUES (?, ?, ?, ?)',
      [m.id, oid, index, opened!.keyVersion],
    );
    if (own['abandoned'] == 1) {
      _sql.exec('INSERT OR IGNORE INTO part_deletions(msg_id) VALUES (?)', [
        m.id,
      ]);
    }
  }

  /// The writer is about to send a part of [objectId] (SYNC-4.3-e): its
  /// documents read from the channel are own ones, told by its [fk].
  /// [replaces]: the object a stand-alone re-encryption replaces
  /// (SYNC-4.3-g, item 2).
  void noteOwnUpload(Uint8List objectId, Uint8List fk, {Uint8List? replaces}) =>
      _sql.exec(
        'INSERT INTO own_uploads(object_id, abandoned, fk_hash, replaces) '
        'VALUES (?, 0, ?, ?) ON CONFLICT(object_id) DO UPDATE SET '
        'fk_hash = excluded.fk_hash WHERE fk_hash IS NULL',
        [objectId, _crypto.blake2b(fk), replaces],
      );

  /// Stand-alone objects some run re-encrypts now, as hex of the old id
  /// (SYNC-4.3-g, item 2): the rotation screen and the maintenance window
  /// may run at once.
  final Set<String> reencrypting = {};

  /// SYNC-4.3-g, item 4: the new objects of dropped `object.reencrypt`
  /// operations, as hex, with the old objects that stay. Not one that is in
  /// the index after all: another device may have adopted it (SYNC-10-b);
  /// nor one that was (`adopted`): a rebuild empties the index for a while.
  Map<String, Uint8List> _givenUp() => {
    for (final r in _sql.select(
      'SELECT object_id, replaces FROM own_uploads '
      'WHERE abandoned = 1 AND replaces IS NOT NULL AND adopted = 0 AND '
      'object_id NOT IN (SELECT object_id FROM objects)',
    ))
      hexOf(r['object_id']! as Uint8List): _movedTo(
        r['replaces']! as Uint8List,
      ),
  };

  /// Operations that register, move or collect the objects they name.
  static const _ownIds = {
    'object.add',
    'object.reencrypt',
    'container.repack',
    'object.gc',
  };

  /// SYNC-4.3-g, item 4: [op] with the references to the objects of [ids]
  /// replaced.
  static Map<String, Object?> _replaceIds(
    KnownOp op,
    Map<String, Uint8List> ids,
  ) => ids.isEmpty
      ? op.toCbor()
      : _mapReferences(op, (v) {
          var id = v;
          while (ids[hexOf(id)] != null) {
            id = ids[hexOf(id)]!;
          }
          return id;
        });

  /// [op] with [to] applied to every reference to an object in it.
  static Map<String, Object?> _mapReferences(
    KnownOp op,
    Uint8List Function(Uint8List id) to,
  ) {
    if (_ownIds.contains(op.type)) return op.toCbor();
    Object? swap(Object? key, Object? v) {
      if (v is Uint8List &&
          (key == 'object_id' || key == 'base_object_id' || key == 'keep')) {
        return to(v);
      }
      if (v is List && (key == 'split' || key == 'entries')) {
        return [
          for (final e in v)
            {for (final f in (e as Map).entries) f.key: swap(f.key, f.value)},
        ];
      }
      return v;
    }

    return {for (final f in op.toCbor().entries) f.key: swap(f.key, f.value)};
  }

  /// SYNC-4.3-g, item 4: [op] as it is queued, with the references to the
  /// objects of [ids] replaced. An `object.add` ends that for its object:
  /// this device registers it itself, and what is queued behind means it.
  /// Not one without a node (its id is in [bare], SYNC-10-e): the file stays
  /// on the old object. An `object.reencrypt` leaves its pair (item 5). Called in the
  /// order of the queue, inside a transaction.
  Map<String, Object?> _queued(
    KnownOp op,
    Map<String, Uint8List> ids, {
    Set<String> bare = const {},
  }) {
    if (op.type == 'object.add') {
      final id = op.id('object_id');
      if (bare.contains(hexOf(id))) return op.toCbor();
      if (ids.remove(hexOf(id)) != null) {
        _sql.exec('UPDATE own_uploads SET adopted = 1 WHERE object_id = ?', [
          id,
        ]);
      }
    } else if (op.type == 'object.reencrypt') {
      _sql.exec(
        'INSERT INTO own_uploads(object_id, replaces) VALUES (?, ?) '
        'ON CONFLICT(object_id) DO UPDATE SET '
        'replaces = coalesce(replaces, excluded.replaces)',
        [op.id('new_object_id'), op.id('old_object_id')],
      );
    }
    return _followed(op, _replaceIds(op, ids));
  }

  // ------------------------------------------------ SYNC-4.5-i

  static String _nodeKey(Uint8List id) => 'node:${hexOf(id)}';

  /// SYNC-4.5-i: the node the file of the own node [id] is on: another one
  /// when another device registered the file first, otherwise [id].
  Uint8List currentNode(Uint8List id) =>
      _sql.local(_nodeKey(id)) as Uint8List? ?? id;

  /// [c], the fields of [op], with the own nodes that never came to be
  /// replaced (SYNC-4.5-i). An own `node.create` keeps its id.
  Map<String, Object?> _followed(KnownOp op, Map<String, Object?> c) {
    if (!_sql.exists(
      "SELECT 1 FROM sync_state WHERE key >= 'node:' AND key < 'node;'",
    )) {
      return c;
    }
    final create = op.type == 'node.create';
    Object? swap(Object? v) => switch (v) {
      final Uint8List id => id.length == 16 ? currentNode(id) : id,
      final List<Object?> l => [for (final e in l) swap(e)],
      final Map<Object?, Object?> m => {
        for (final e in m.entries) e.key: swap(e.value),
      },
      _ => v,
    };
    return {
      for (final e in c.entries)
        e.key: create && e.key == 'node_id' ? e.value : swap(e.value),
    };
  }

  /// SYNC-4.5-i, item 1: the versions made together with the registration
  /// of [object], as (file, object): the same second and device. On another
  /// object after a re-encryption. [created]: only of files made then too.
  List<(Uint8List, Uint8List)> _registeredWith(
    Uint8List object, {
    bool created = false,
  }) => [
    for (final r in _sql.select(
      'SELECT v.node_id, v.object_id FROM objects f '
      'JOIN objects o ON o.object_id = f.object_id OR '
      'o.cid = f.cid AND o.created_at > f.created_at '
      'JOIN versions v ON v.object_id = o.object_id AND '
      'v.created_at = f.created_at AND v.created_by = f.created_by '
      'JOIN nodes n ON n.node_id = v.node_id '
      'WHERE f.object_id = ? AND (n.created_at = f.created_at OR ?)',
      [object, created ? 0 : 1],
    ))
      (r['node_id']! as Uint8List, r['object_id']! as Uint8List),
  ];

  /// SYNC-4.5-i, item 1: the file another device made for [object], with
  /// the object it is on now. Null unless there is exactly one: a second
  /// file is better than an edit of a wrong one.
  (Uint8List, Uint8List)? _adoptedNode(Uint8List object) {
    final all = _registeredWith(object, created: true);
    final direct = [
      for (final h in all)
        if (bytesEqual(h.$2, object)) h,
    ];
    if (direct.isNotEmpty) return direct.length == 1 ? direct.single : null;
    // Equal files registered in one second look the same once re-encrypted.
    final twins = _sql.exists(
      'SELECT 1 FROM objects f JOIN objects g ON g.cid = f.cid AND '
      'g.created_at = f.created_at AND g.object_id <> f.object_id '
      'WHERE f.object_id = ?',
      [object],
    );
    return all.length == 1 && !twins ? all.single : null;
  }

  /// What is queued on [object] finds the same content on [now]
  /// (SYNC-4.3-g, item 5).
  void _setMoved(Uint8List object, Uint8List now) => _sql.exec(
    'INSERT INTO own_uploads(object_id, moved) VALUES (?, ?) '
    'ON CONFLICT(object_id) DO UPDATE SET moved = excluded.moved',
    [object, now],
  );

  /// SYNC-4.5-i, item 3: [object] was collected while its registration
  /// waited: its node operation names a live object with the same content,
  /// if there is one.
  void _findCollected(Uint8List object) {
    final r = _sql.one(
      'SELECT g.object_id FROM objects f JOIN objects g ON g.cid = f.cid '
      'WHERE f.object_id = ? AND f.state = 3 AND g.state = 0 AND g.type = 1 '
      'ORDER BY g.object_id LIMIT 1',
      [object],
    );
    if (r != null) _setMoved(object, r['object_id']! as Uint8List);
  }

  /// SYNC-4.5-i, item 3: the same for the ungrouped operations of [rows]
  /// up to the first group: collected since their group was settled.
  void _findCollectedOf(List<Map<String, Object?>> rows) {
    for (final r in rows.takeWhile((r) => r['grp'] == null)) {
      final op = Op.fromCbor(cborDecode(r['op']! as Uint8List));
      if (op is KnownOp &&
          (op.type == 'node.create' || op.type == 'node.version') &&
          op.has('object_id') &&
          _sql.exists(
            'SELECT 1 FROM objects WHERE object_id = ? AND state = 3 AND '
            'container IS NOT NULL',
            [op.id('object_id')],
          )) {
        _findCollected(op.id('object_id'));
      }
    }
  }

  /// SYNC-4.5-i: whether the node operation [op] of a container's file can
  /// go, because another device registered the file: its work is done, or
  /// the file is on another node, remembered for what names the own one
  /// ([_requeueNodes]). Otherwise it has to be sent without the
  /// `object.add`. Inside a transaction.
  bool _nodeSettled(KnownOp op) {
    final own = op.id('node_id'), object = op.id('object_id');
    if (op.type == 'node.version') {
      final file = currentNode(own);
      // Applied already: in the history, or on a copy made by apply (5.2-t,
      // 5.4).
      if (_sql.exists(
            'SELECT 1 FROM versions WHERE node_id = ? AND object_id = ?',
            [file, object],
          ) ||
          _sql.exists('SELECT 1 FROM nodes WHERE node_id IN (?, ?)', [
            derivedNodeId(_crypto, 'conflict', file, object),
            derivedNodeId(_crypto, 'lost', file, object),
          ])) {
        return true;
      }
      if (_registeredWith(object).any((h) => bytesEqual(h.$1, file))) {
        return true;
      }
      _findCollected(object);
      return false;
    }
    if (_sql.exists('SELECT 1 FROM nodes WHERE node_id = ?', [own])) {
      // A restored database: its record may name a live object (item 6), the
      // one in the history of the node.
      final r = _sql.one(
        'SELECT g.object_id FROM objects f JOIN objects g ON g.cid = f.cid '
        'JOIN versions v ON v.object_id = g.object_id AND v.node_id = ? '
        'WHERE f.object_id = ? AND f.state = 3 AND '
        'g.object_id <> f.object_id ORDER BY g.object_id LIMIT 1',
        [own, object],
      );
      if (r != null) _setMoved(object, r['object_id']! as Uint8List);
      return true;
    }
    final to = _adoptedNode(object);
    if (to == null) {
      _findCollected(object);
      return false;
    }
    final (node, now) = to;
    _sql.setLocal(_nodeKey(own), node);
    _sql.exec('UPDATE pending_ops SET node = ? WHERE node = ?', [node, own]);
    _sql.exec('UPDATE local_assets SET node_id = ? WHERE node_id = ?', [
      node,
      own,
    ]);
    if (!bytesEqual(now, object)) _setMoved(object, now);
    return true;
  }

  /// The unsealed operations after [_nodeSettled].
  void _requeueNodes() => _rewriteUnsealed((op) => _followed(op, op.toCbor()));

  /// SYNC-4.3-g, item 5: an applied `object.reencrypt`. When it moved the
  /// references of its old object, an own one ends its pair, and an old
  /// object of a pair is remembered with the one its files are on now.
  void _noteMoved(KnownOp op) {
    final from = op.id('old_object_id'), to = op.id('new_object_id');
    if (!_live(to)) return; // the file had gone or moved before
    const own = 'object_id = ? AND replaces = ? AND abandoned = 0';
    _sql.exec('DELETE FROM own_uploads WHERE $own AND fk_hash IS NULL', [
      to,
      from,
    ]);
    _sql.exec('UPDATE own_uploads SET replaces = NULL WHERE $own', [to, from]);
    _sql.exec(
      'INSERT INTO own_uploads(object_id, moved) SELECT ?1, ?2 WHERE EXISTS '
      '(SELECT 1 FROM own_uploads WHERE replaces = ?1 OR moved = ?1 OR '
      '(object_id = ?1 AND replaces IS NOT NULL)) '
      'ON CONFLICT(object_id) DO UPDATE SET moved = excluded.moved',
      [from, to],
    );
  }

  /// SYNC-12.1-g: what an applied [op] put in place of what, a file in a
  /// container counting as the container: a mirror with a limit never leaves
  /// out what replaces a copy it holds.
  void _noteMirrorMove(KnownOp op) {
    if (op.type != 'object.reencrypt' && op.type != 'container.repack') return;
    if (!_sql.exists('SELECT 1 FROM mirrors')) return;
    _sql.exec(
      'INSERT OR IGNORE INTO mirror_moves(new_id, old_id) '
      'WITH u(n, o) AS (SELECT coalesce(n.container, n.object_id), '
      'coalesce(o.container, o.object_id) FROM objects n, objects o '
      'WHERE n.object_id = ? AND o.object_id = ?) '
      'SELECT n, o FROM u UNION '
      'SELECT u.n, m.old_id FROM u JOIN mirror_moves m ON m.new_id = u.o',
      [op.id('new_object_id'), op.id('old_object_id')],
    );
  }

  /// SYNC-12.1-g: where the files lie before the state is dropped, for
  /// [_noteMirrorMovesInside]. A state that is rebuilt is dropped twice, the
  /// second time empty.
  void _notePlaces() {
    if (!_sql.exists('SELECT 1 FROM mirrors')) return;
    _sql.exec('DELETE FROM mirror_before');
    _sql.exec(
      'INSERT INTO mirror_before(object_id, unit, node_id, created_at) '
      'SELECT o.object_id, coalesce(o.container, o.object_id), v.node_id, '
      'v.created_at FROM objects o LEFT JOIN versions v ON v.object_id = '
      'o.object_id WHERE o.type = 1 AND o.state IN (0, 1, 2)',
    );
  }

  /// SYNC-12.1-g: the moves a loaded snapshot already contains. A repack
  /// keeps the object and changes its container; `object.reencrypt` puts
  /// the new object into the version of the old one.
  void _noteMirrorMovesInside() {
    _sql.exec(
      'INSERT OR IGNORE INTO mirror_moves(new_id, old_id) '
      'WITH u(n, o) AS ('
      'SELECT n.container, b.unit FROM mirror_before b JOIN objects n '
      'ON n.object_id = b.object_id WHERE n.container <> b.unit '
      'UNION SELECT coalesce(n.container, n.object_id), b.unit '
      'FROM mirror_before b JOIN versions v ON v.node_id = b.node_id AND '
      'v.created_at = b.created_at JOIN objects n ON n.object_id = '
      'v.object_id WHERE NOT EXISTS (SELECT 1 FROM mirror_before x WHERE '
      'x.object_id = v.object_id)) '
      'SELECT n, o FROM u WHERE n <> o UNION '
      'SELECT u.n, m.old_id FROM u JOIN mirror_moves m ON m.new_id = u.o',
    );
    _sql.exec('DELETE FROM mirror_before');
  }

  /// SYNC-4.3-g, item 5: own `object.reencrypt` operations a loaded snapshot
  /// already contains. Only one that created its new object moved the files:
  /// another device may have registered that object before it. Then the old
  /// object, live again, belongs to another file: [_settlePairs] must not
  /// put the queue on it. In a database restored from a copy the operation
  /// may be unsealed; the new object may then come from an own `object.add`
  /// just as well, so its pair does not end. Inside a transaction.
  void _settleOwnReencrypts(SeenOps seen) {
    for (final r in _sql.select(
      'SELECT seq, op FROM pending_ops ORDER BY local_id',
    )) {
      final op = Op.fromCbor(cborDecode(r['op']! as Uint8List));
      if (op is! KnownOp || op.type != 'object.reencrypt') continue;
      final id = op.id('new_object_id');
      if (!_sql.exists(
        'SELECT 1 FROM objects WHERE object_id = ? AND created_by = ?',
        [id, _deviceId],
      )) {
        continue;
      }
      final seq = r['seq'] as int?;
      if (seq != null && seen.contains(_deviceId, seq)) _noteMoved(op);
      _sql.exec('UPDATE own_uploads SET adopted = 1 WHERE object_id = ?', [id]);
    }
  }

  bool _live(Uint8List id) => _sql.exists(
    'SELECT 1 FROM objects WHERE object_id = ? AND state = 0',
    [id],
  );

  /// The object the files of [id] are on after later re-encryptions.
  Uint8List _movedTo(Uint8List id) {
    final seen = <String>{};
    var at = id;
    while (seen.add(hexOf(at))) {
      final next = _sql.one(
        'SELECT moved FROM own_uploads WHERE object_id = ?',
        [at],
      )?['moved'];
      if (next == null) break;
      at = next as Uint8List;
    }
    return at;
  }

  /// SYNC-4.3-g, item 5: new objects registered past their own
  /// `object.reencrypt`, once for each. Until now only the file itself
  /// showed them, so what is queued means the file, which is still on the
  /// old object. References with a node are settled at sealing. Inside a
  /// transaction.
  void _settlePairs() {
    final now = _sql.select(
      'SELECT u.object_id, u.replaces FROM own_uploads u '
      'JOIN objects n ON n.object_id = u.object_id '
      'WHERE u.replaces IS NOT NULL AND u.adopted = 0',
    );
    if (now.isEmpty) return;
    final ids = <String, Uint8List>{};
    for (final r in now) {
      final id = r['object_id']! as Uint8List;
      _sql.exec('UPDATE own_uploads SET adopted = 1 WHERE object_id = ?', [id]);
      final file = _movedTo(r['replaces']! as Uint8List);
      if (_live(file)) ids[hexOf(id)] = file;
    }
    _requeue(ids);
  }

  /// The unsealed operations with the references to [ids] replaced.
  void _requeue(Map<String, Uint8List> ids) {
    if (ids.isEmpty) return;
    final groups = <int, List<Op>>{};
    for (final r in _sql.select(
      'SELECT grp, op FROM pending_ops WHERE seq IS NULL AND grp IS NOT NULL',
    )) {
      (groups[r['grp']! as int] ??= []).add(
        Op.fromCbor(cborDecode(r['op']! as Uint8List)),
      );
    }
    final bare = {for (final g in groups.values) ..._bareAdds(g)};
    _rewriteUnsealed((op) => _queued(op, ids, bare: bare));
  }

  /// SYNC-10-e: the objects (hex) the registration [group] adds without a
  /// node.
  static Set<String> _bareAdds(Iterable<Op> group) {
    final adds = <String>{}, named = <String>{};
    for (final op in group.whereType<KnownOp>()) {
      if (op.type == 'object.add') adds.add(hexOf(op.id('object_id')));
      if ((op.type == 'node.create' || op.type == 'node.version') &&
          op.has('object_id')) {
        named.add(hexOf(op.id('object_id')));
      }
    }
    return adds.difference(named);
  }

  void _rewriteUnsealed(Map<String, Object?> Function(KnownOp op) change) {
    for (final r in _sql.select(
      'SELECT local_id, op FROM pending_ops WHERE seq IS NULL '
      'ORDER BY local_id',
    )) {
      final before = r['op']! as Uint8List;
      final op = Op.fromCbor(cborDecode(before));
      if (op is! KnownOp) continue;
      final after = cborEncode(change(op));
      if (bytesEqual(before, after)) continue;
      _sql.exec('UPDATE pending_ops SET op = ? WHERE local_id = ?', [
        after,
        r['local_id'],
      ]);
    }
  }

  /// SYNC-4.3-g, item 5: the families of objects with the same content tied
  /// by pairs and later moves: hex of a member → all members. Mostly empty.
  /// [queued], for the display: also pairs whose `object.reencrypt` has not
  /// been applied yet.
  Map<String, List<Uint8List>> _families({bool queued = false}) {
    final out = <String, List<Uint8List>>{};
    for (final r in _sql.select(
      'SELECT object_id, replaces AS other FROM own_uploads '
      'WHERE replaces IS NOT NULL AND (abandoned = 1 OR adopted > 0 OR ?) '
      'UNION ALL SELECT object_id, moved FROM own_uploads '
      'WHERE moved IS NOT NULL',
      [queued ? 1 : 0],
    )) {
      final a = r['object_id']! as Uint8List, b = r['other']! as Uint8List;
      final fa = out[hexOf(a)] ?? [a], fb = out[hexOf(b)] ?? [b];
      final all = identical(fa, fb) ? fa : [...fa, ...fb];
      for (final m in all) {
        out[hexOf(m)] = all;
      }
    }
    return out;
  }

  /// SYNC-4.3-g, item 5: [op] as it is sent or shown: an object of
  /// [families] it names is replaced by the member its node refers to in the
  /// index. [node]: the node the user edited, of an operation without one.
  /// [added]: objects registered earlier in the same record.
  KnownOp _resolved(
    KnownOp op,
    Uint8List? node,
    Map<String, List<Uint8List>> families,
    Set<String> added,
  ) {
    if (families.isEmpty || _ownIds.contains(op.type)) return op;
    final nodeId = op.has('node_id') ? op.id('node_id') : node;
    List<Uint8List> refs(String sql) => [
      for (final r in _sql.select(sql, [nodeId]))
        if (r['object_id'] case final Uint8List o) o,
    ];
    final current = refs('SELECT object_id FROM nodes WHERE node_id = ?');
    List<Uint8List> versions() =>
        refs('SELECT object_id FROM versions WHERE node_id = ?');
    List<Uint8List> conflicts() =>
        refs('SELECT object_id FROM conflicts WHERE node_id = ?');

    Uint8List content(Uint8List id) {
      final family = families[hexOf(id)];
      if (family == null || added.contains(hexOf(id))) return id;
      int? state(Uint8List o) =>
          _sql.one('SELECT state FROM objects WHERE object_id = ?', [
                o,
              ])?['state']
              as int?;
      final s = state(id);
      if (s != null && s != 3) return id;
      return family.where((o) => state(o) == 0).firstOrNull ?? id;
    }

    Uint8List? held(Uint8List id, List<Uint8List> refs) {
      final family = families[hexOf(id)];
      if (family == null) return id;
      bool has(Uint8List o) => refs.any((r) => bytesEqual(r, o));
      return has(id) ? id : family.where(has).firstOrNull;
    }

    final f = op.toCbor();
    switch (op.type) {
      case 'node.version':
        final base = op.id('base_object_id');
        f['base_object_id'] = held(base, current) ?? base;
        f['object_id'] = content(op.id('object_id'));
      case 'node.revert':
        final id = op.id('object_id');
        f['object_id'] = held(id, versions()) ?? content(id);
      case 'conflict.resolve' when op.has('keep'):
        final id = op.id('keep');
        f['keep'] = held(id, [...current, ...conflicts()]) ?? content(id);
      case 'conflict.resolve':
        final open = conflicts();
        f['split'] = [
          for (final s in op.structs('split'))
            {
              ...s,
              'object_id':
                  held(s['object_id']! as Uint8List, open) ??
                  content(s['object_id']! as Uint8List),
            },
        ];
      case 'node.create' || 'device.send' when op.has('object_id'):
        f['object_id'] = content(op.id('object_id'));
      case 'media.edit' when node != null:
        final id = op.id('object_id');
        f['object_id'] = held(id, current) ?? held(id, versions()) ?? id;
    }
    return KnownOp(op.type, f);
  }

  /// SYNC-4.3-g, item 5: whether [op] must wait until the operations
  /// [before] it are applied: it names the new object of a re-encryption
  /// among them, or an object of [families] for a node they change.
  bool _needsIndex(
    KnownOp op,
    Uint8List? node,
    List<KnownOp> before,
    Map<String, List<Uint8List>> families,
  ) {
    if (before.isEmpty) return false;
    final named = <String>{};
    _mapReferences(op, (id) {
      named.add(hexOf(id));
      return id;
    });
    if (named.isEmpty) return false;
    final nodeId = op.has('node_id') ? op.id('node_id') : node;
    final inFamily = nodeId != null && named.any(families.containsKey);
    bool changes(KnownOp b) =>
        b.has('node_id') && bytesEqual(b.id('node_id'), nodeId!) ||
        b.has('split') &&
            b
                .structs('split')
                .any(
                  (s) => bytesEqual(s['new_node_id']! as Uint8List, nodeId!),
                );
    return before.any(
      (b) => b.type == 'object.reencrypt'
          ? named.contains(hexOf(b.id('new_object_id')))
          : inFamily && changes(b),
    );
  }

  /// SYNC-4.3-g, item 4: [dropped] `object.reencrypt` operations have left
  /// the queue: what is queued behind them names the old objects again. Not
  /// the ones applied already (the confirmation was lost, SYNC-7.5-a).
  /// Inside a transaction.
  void _giveUpReencrypts(Iterable<Op> dropped) {
    var any = false;
    for (final op in dropped) {
      if (op is! KnownOp || op.type != 'object.reencrypt') continue;
      if (_sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [
        op.id('new_object_id'),
      ])) {
        continue;
      }
      any = true;
      _sql.exec(
        'INSERT INTO own_uploads(object_id, abandoned, replaces) '
        'VALUES (?1, 1, ?2) ON CONFLICT(object_id) DO UPDATE SET '
        'abandoned = 1, replaces = coalesce(replaces, ?2)',
        [op.id('new_object_id'), op.id('old_object_id')],
      );
    }
    if (any) _requeue(_givenUp());
  }

  /// The writer gave up [objectId] for new keys (SYNC-4.3-e, SYNC-4.5-e):
  /// every own document of it, read already or later, is deleted.
  void abandonOwnUpload(Uint8List objectId) => _tx(() {
    _sql.exec('UPDATE own_uploads SET abandoned = 1 WHERE object_id = ?', [
      objectId,
    ]);
    _sql.exec(
      'INSERT OR IGNORE INTO part_deletions(msg_id) '
      'SELECT msg_id FROM own_parts WHERE object_id = ?',
      [objectId],
    );
  });

  /// Remembers a snapshot part seen in the channel (INDEX_SYNC_SPEC.md 6.2,
  /// `channel_snapshots`). Anything that is not an authentic type-2 part
  /// caption is ignored: apply never reads documents.
  void _noteDocument(ChannelMessage m) {
    _noteOwnDocument(m);
    final caption = m.caption;
    if (caption == null) return;
    if (_gap case final gap?) {
      final kv = captionKeyVersionOf(caption);
      if (kv != null && kv > keyVersion && !_keys.hasVersion(kv)) {
        gap.newerKeyMissing = true;
      }
    }
    final found = openPartCaption(
      crypto: _crypto,
      keys: _keys,
      entry: ChannelEntry(
        id: m.id,
        date: m.date,
        fileName: m.fileName,
        caption: m.caption,
      ),
      minKeyVersion: keyVersion, // CRYPTO-4.5-e at this position
    );
    final c = found?.caption;
    if (c == null || c.type != ObjectType.indexSnapshot) return;
    _sql.exec(
      'INSERT OR IGNORE INTO channel_snapshots(object_id, part_index, '
      'part_count, msg_id, size, part_hash, fk_wrapped, key_version) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
      [
        c.objectId,
        c.partIndex,
        c.partCount,
        m.id,
        c.size,
        c.partHash,
        c.fkWrapped,
        found!.keyVersion,
      ],
    );
  }

  /// Local bookkeeping after an applied record: message dates (GC and
  /// purge senders, SYNC-7.2-a), winning rotations (CRYPTO-4.5-e
  /// positions), journal block parts (compaction, SYNC-7.4-b) and the part
  /// deletions an own `object.gc` allows (SYNC-7.2-c).
  void _noteApplied(
    ChannelMessage m,
    JournalRecord record,
    List<KnownOp> ops,
    bool own,
    int keyVersionBefore,
  ) {
    _sql.exec('INSERT OR REPLACE INTO msg_dates(msg_id, date) VALUES (?, ?)', [
      m.id,
      m.date,
    ]);
    if (keyVersion != keyVersionBefore) {
      _sql.exec(
        'INSERT OR REPLACE INTO key_rotations(msg_id, key_version, date) '
        'VALUES (?, ?, ?)',
        [m.id, keyVersion, m.date],
      );
    }
    final block = record.block;
    if (block != null) {
      for (final p in block.partMsgIds) {
        _sql.exec(
          'INSERT OR IGNORE INTO journal_blocks(record_msg, part_msg) '
          'VALUES (?, ?)',
          [m.id, p],
        );
      }
    }
    if (ops.any((o) => o.type == 'keys.reencrypt_progress')) {
      // Which rotation the cursor belongs to (Reencryptor.candidates).
      _sql.setLocal('reencrypt_progress_msg', m.id);
    }
    for (final op in ops.where((o) => o.type == 'history.compact')) {
      if (_sql.meta('history_compact_msg') == m.id) {
        _sql.setLocal('compact_snapshot', [m.id, op.id('snapshot_object')]);
        _noteHistoryStart(op.integer('upto_msg'));
      }
    }
    for (final op in ops.where((o) => o.type == 'object.gc')) {
      // SYNC-12.1-c: where each object was collected (rotation status).
      _sql.exec(
        'INSERT OR REPLACE INTO gc_msgs(object_id, msg_id) VALUES (?, ?)',
        [op.id('object_id'), m.id],
      );
    }
    if (own) {
      for (final op in ops.where((o) => o.type == 'object.gc')) {
        final o = _sql.one(
          'SELECT state, part_msg_ids FROM objects WHERE object_id = ?',
          [op.id('object_id')],
        );
        if (o == null || o['state'] != 3) continue;
        for (final id in cborDecode(o['part_msg_ids']! as Uint8List)! as List) {
          // 0: a part that was not in the mirror a channel switch came
          // from (SYNC-12.1-d): nothing to delete.
          if ((id as int) <= 0) continue;
          _sql.exec('INSERT OR IGNORE INTO part_deletions(msg_id) VALUES (?)', [
            id,
          ]);
        }
      }
    }
    _sql.setLocal(
      'ops_since_snapshot',
      ((_sql.local('ops_since_snapshot') as int?) ?? 0) + ops.length,
    );
    _sql.setLocal('last_applied_date', m.date);
  }

  /// The journal block a record in the channel refers to, if it opens with
  /// the keys of this device (SYNC-7.4-b: blocks of records at or after the
  /// start of history are kept, even when this device joined from a
  /// snapshot and never applied those records). Null for anything else.
  /// Records of the current epoch and of the one before (copies kept in a
  /// channel that became the main one) are read: keeping more is harmless.
  JournalBlockRef? blockRefOf(String text) {
    final int kv;
    try {
      kv = journalKeyVersionOf(text);
    } on MnemosCryptoException {
      return null;
    }
    if (!_keys.hasVersion(kv)) return null;
    final e = channelEpoch;
    for (final epoch in [e, if (e > 0) e - 1]) {
      try {
        return decodeRecordPayload(
          EnvelopeCodec(_crypto, _keys).openJournal(
            text,
            storageId: _storageId,
            channelEpoch: epoch,
            minKeyVersion: kv,
          ),
        ).block;
      } on MnemosCryptoException {
        continue;
      } on RecordFormatException {
        return null;
      }
    }
    return null;
  }

  /// Date of an applied journal message, if this device applied it.
  int? messageDate(int msgId) =>
      _sql.one('SELECT date FROM msg_dates WHERE msg_id = ?', [msgId])?['date']
          as int?;

  /// CRYPTO-4.5-e: lowest key version allowed for data at [msgId], from the
  /// winning rotations this device applied (version 1 before any).
  int minKeyVersionAt(int msgId) {
    final r = _sql.one(
      'SELECT key_version FROM key_rotations WHERE msg_id < ? '
      'ORDER BY msg_id DESC LIMIT 1',
      [msgId],
    );
    final read = (r?['key_version'] as int?) ?? 1;
    // A later rotation may have come inside the loaded snapshot: its version
    // covers the positions after it.
    final base = (_sql.local('snapshot_upto') as int?) ?? 0;
    final loaded = msgId > base && base > 0
        ? ((_sql.local('snapshot_key_version') as int?) ?? 1)
        : 1;
    return read > loaded ? read : loaded;
  }

  /// Message id and date of the last winning `keys.rotate`. Null: there was
  /// none, or it came inside a snapshot and only its version is known; an
  /// earlier one is not given instead (CRYPTO-4.5-g, limitation 2).
  (int, int)? lastRotation() =>
      _sql.exists(
        'SELECT 1 FROM key_rotations WHERE msg_id = '
        '(SELECT max(msg_id) FROM key_rotations) AND key_version = ?',
        [keyVersion],
      )
      ? rotationBound()
      : null;

  /// Message id and date of the last winning `keys.rotate` this device read:
  /// the last winning one is not before it. What is old by it is old; what
  /// is not may be, when [lastRotation] is not known.
  (int, int)? rotationBound() {
    final r = _sql.one(
      'SELECT msg_id, date FROM key_rotations ORDER BY msg_id DESC LIMIT 1',
    );
    return r == null ? null : (r['msg_id']! as int, r['date']! as int);
  }

  /// Every message after this one lies after the last winning rotation, also
  /// when that one came inside the loaded snapshot.
  int get afterRotation =>
      lastRotation()?.$1 ?? _versionSeen?.$1 ?? loadedSnapshotUpto ?? 0;

  /// CRYPTO-4.5-g: position and date of the first snapshot this device
  /// learned the current key version from. A later one does not move it.
  (int, int)? get _versionSeen {
    final v = _sql.local(_versionSeenKey) as List?;
    return v == null || v[0] != keyVersion ? null : (v[1] as int, v[2] as int);
  }

  static const _versionSeenKey = 'key_version_seen';

  /// SYNC-7.5-a: the ids this device had before it was reconnected.
  static const _formerIdsKey = 'former_device_ids';

  /// This device under all its ids, as `hex()` of SQLite gives them.
  List<String> get _allIds => [
    for (final id in [
      _deviceId,
      ...(_sql.local(_formerIdsKey) as List? ?? const []).cast<Uint8List>(),
    ])
      hexOf(id).toUpperCase(),
  ];

  /// CRYPTO-4.5-g, «старый по загрузке»: stand-alone objects and containers
  /// registered after the last winning rotation although a part of them went
  /// to the channel under an older key: it lies before the `keys.rotate`
  /// (every device sees that), or it is an own part sent with an older
  /// caption (only this device knows). [only] asks about one object.
  // shortcut: decodes the parts of every object registered since the
  // rotation, keep the first part id in a column if the screen gets slow.
  ///
  /// [hidden]: only those no other device can tell are old, all their parts
  /// lie after the rotation (SYNC-4.3-g). With no rotation read, those
  /// registered since [_versionSeen]: a registration under the old key past
  /// the rotation is rejected, so it came after that snapshot.
  List<Uint8List> oldByUpload({Uint8List? only, bool hidden = false}) {
    final rot = rotationBound();
    final seen = _versionSeen;
    if (rot == null && (seen == null || keyVersion == 1)) return const [];
    final date = rot?.$2 ?? seen!.$2 - 1;
    return [
      for (final r in _sql.select(
        'SELECT object_id, part_msg_ids, object_id IN (SELECT object_id FROM '
        'own_parts WHERE coalesce(sent_version, key_version) < ?1) AS own '
        'FROM objects WHERE type IN (1, 3, 6, 7) AND container IS NULL AND '
        '(created_at > ?2 OR ?4 IS NOT NULL AND hex(created_by) NOT IN '
        '(SELECT value FROM json_each(?4))) AND '
        '(?3 IS NULL OR object_id = ?3)',
        // An orphan of this device may have been adopted before the snapshot.
        [keyVersion, date, only, rot == null ? jsonEncode(_allIds) : null],
      ))
        if (rot != null &&
                (cborDecode(r['part_msg_ids']! as Uint8List)! as List)
                    .cast<int>()
                    .any((p) => p < rot.$1)
            ? !hidden
            : r['own'] == 1)
          r['object_id']! as Uint8List,
    ];
  }

  /// Whether container [id] is old for the last winning rotation: the
  /// rotation moves its files, a repack does not take it (CRYPTO-4.5-g,
  /// SYNC-7.3-d).
  /// [uploaded]: hex ids of [oldByUpload], for a caller that asks about many.
  bool isOldContainer(Uint8List id, {Set<String>? uploaded}) {
    final rot = rotationBound();
    return rot != null &&
            _sql.exists(
              'SELECT 1 FROM objects WHERE object_id = ? AND type = 7 AND '
              'created_at <= ?',
              [id, rot.$2],
            ) ||
        (uploaded?.contains(hexOf(id)) ?? oldByUpload(only: id).isNotEmpty);
  }

  /// SYNC-6.6-a / 6.2: snapshots are built only from a confirmed state that
  /// agrees with the last checkpoint, never in read-only mode or without
  /// the current key.
  bool get snapshotAllowed =>
      !readOnly && !needsPassword && _sql.local('mismatch_open') == null;

  /// Operations applied since the last snapshot this device made or loaded.
  int get opsSinceSnapshot => (_sql.local('ops_since_snapshot') as int?) ?? 0;

  /// Date of the last applied journal message (0 before any).
  int get lastAppliedDate => (_sql.local('last_applied_date') as int?) ?? 0;

  /// Builds the snapshot file of the confirmed state (SYNC-6.1-a).
  Uint8List buildSnapshot(CommonSqlite3 sqlite, {required String appVersion}) {
    if (!snapshotAllowed) {
      throw StateError('a snapshot is not allowed in this state (6.2)');
    }
    return buildSnapshotFile(
      sqlite: sqlite,
      sql: _sql,
      crypto: _crypto,
      createdBy: _deviceId,
      createdAt: lastAppliedDate,
      appVersion: appVersion,
    );
  }

  /// Notes that a snapshot of the current state was published.
  void noteSnapshotMade() {
    _sql.setLocal('ops_since_snapshot', 0);
    _sql.setLocal('last_snapshot_date', lastAppliedDate);
  }

  /// Replaces the synchronised state by an opened snapshot (6.4, 7.4-c).
  /// Own pending operations stay and are sent as usual; own records the
  /// snapshot already contains are confirmed.
  void loadSnapshot(OpenedSnapshot snap) {
    final info = snap.info;
    _tx(() {
      _notePlaces();
      clearSyncedState(_db);
      copySnapshotTables(snap, _db);
      _noteMirrorMovesInside();
      _sql.setMeta('applied_upto_msg', info.appliedUpto);
      _sql.setLocal('last_journal_msg', info.appliedUpto);
      _sql.setLocal('ops_since_checkpoint', 0);
      _sql.setLocal('ops_since_snapshot', 0);
      _sql.setLocal('last_snapshot_date', info.createdAt);
      _sql.setLocal('last_applied_date', info.createdAt);
      _sql.setLocal('snapshot_upto', info.appliedUpto);
      _sql.setLocal('snapshot_key_version', info.keyVersion);
      final first = _sql.local(_versionSeenKey) as List?;
      final version = first?[0] as int? ?? 0;
      if (version < info.keyVersion ||
          version == info.keyVersion && (first![1] as int) > info.appliedUpto) {
        _sql.setLocal(_versionSeenKey, [
          info.keyVersion,
          info.appliedUpto,
          info.createdAt,
        ]);
      }
      _sql.setLocal('mismatch_open', null);
      // SYNC-6.6-c: a snapshot is a new base; the next candidate may fail
      // the same checkpoint without making the profile read-only.
      _sql.setLocal('rebuilt_for', null);
      final start = _sql.metaInt('history_start_msg', 0);
      if (start > 0) _noteHistoryStart(start);
      noteKnownEpoch(info.channelEpoch);
      _bumpHighWater(info.appliedUpto);
      for (final r in _sql.select(
        'SELECT node_id, name FROM nodes WHERE purged = 0',
      )) {
        _sql.exec('INSERT INTO fts_names(name, node_id) VALUES (?, ?)', [
          r['name'],
          r['node_id'],
        ]);
      }
      final seen = seenOps;
      _settleOwnReencrypts(seen);
      _settlePairs();
      adoptSeqFromSeen(); // SYNC-5.5-o
      final renumber = <int>[];
      for (final r in _sql.select(
        'SELECT seq, state, sent_msg_id FROM pending_records ORDER BY seq',
      )) {
        final seq = r['seq']! as int;
        final sentAt = r['sent_msg_id'] as int?;
        if (seen.contains(_deviceId, seq)) {
          // SYNC-5.5-o (review M1): ours only if its message is known and
          // lies inside the snapshot. Any other record with this seq (never
          // confirmed sent, or sent after the snapshot) may belong to
          // another copy of this device: renumbered and sent again, never
          // lost. Re-applying the same operations is harmless (their ids).
          final mine = sentAt != null && sentAt <= info.appliedUpto;
          if (mine) {
            _confirmOwn(seq, msgId: sentAt);
          } else {
            renumber.add(seq);
          }
        } else {
          _sql.exec(
            'UPDATE pending_records SET sent_msg_id = NULL WHERE seq = ?',
            [seq],
          );
        }
      }
      _renumber(renumber);
    });
  }

  /// The snapshot loaded last (its `applied_upto_msg`), if any.
  int? get loadedSnapshotUpto => _sql.local('snapshot_upto') as int?;

  /// Part messages to delete (SYNC-7.2-c, 7.4-b, 10-c), ascending.
  /// SYNC-4.3-f: a message of an own upload that is a registered part of an
  /// object in `state` 0, 1, 2 or 4 is never deleted from this queue
  /// (someone registered it, an adopted orphan for example): it leaves the
  /// queue, and only garbage collection deletes it. A second document of a
  /// registered own object (a send repeated after a crash) is queued.
  /// Those of [heldContainers] stay in the queue and are left out.
  List<int> pendingPartDeletions({int limit = 100}) {
    _tx(() {
      _queueOwnDuplicates();
      for (final r in _sql.select(
        'SELECT d.msg_id, o.part_msg_ids FROM part_deletions d '
        'JOIN own_parts p ON p.msg_id = d.msg_id '
        'JOIN objects o ON o.object_id = p.object_id '
        'WHERE o.state IN (0, 1, 2, 4)',
      )) {
        final parts = cborDecode(r['part_msg_ids']! as Uint8List)! as List;
        if (parts.contains(r['msg_id'])) {
          _sql.exec('DELETE FROM part_deletions WHERE msg_id = ?', [
            r['msg_id'],
          ]);
        }
      }
    });
    final held = heldContainers();
    return [
      for (final r in _sql.select(
        'SELECT msg_id FROM part_deletions ORDER BY msg_id LIMIT ?',
        [limit + held.length],
      ))
        if (!held.containsKey(r['msg_id'])) r['msg_id']! as int,
    ].take(limit).toList();
  }

  /// What holds a file (SYNC-7.1-r) holds the object of row [o]: a node that
  /// is not a tombstone, itself or in its history, or an open transfer.
  static String fileNeeded(String o) =>
      '(EXISTS (SELECT 1 FROM nodes WHERE object_id = $o.object_id AND '
      'purged = 0) OR EXISTS (SELECT 1 FROM versions v JOIN nodes n ON '
      'n.node_id = v.node_id WHERE v.object_id = $o.object_id AND '
      'n.purged = 0) OR EXISTS (SELECT 1 FROM transfers WHERE object_id = '
      '$o.object_id AND done = 0))';

  /// SYNC-10-e, «Последняя копия»: the needed files whose rows name a
  /// container and have no bytes in the channel, by hex of `object_id`.
  Map<String, Uint8List> lostInContainers() => {
    for (final r in _sql.select(
      'SELECT object_id FROM objects o WHERE type = 1 AND container IS NOT '
      'NULL AND (state IN (3, 4) OR state = 0 AND container IN '
      '(SELECT object_id FROM integrity_marks)) AND ${fileNeeded('o')} '
      'ORDER BY object_id',
    ))
      hexOf(r['object_id']! as Uint8List): r['object_id']! as Uint8List,
  };

  /// The containers whose directories have none of the files [lost]
  /// (directories do not change): what [noteSearched] kept, unless a file is
  /// new since.
  Map<String, Uint8List> searchedFor(Map<String, Uint8List> lost) {
    final before = _sql.local(_searchedKey) as Map?;
    final known = {
      for (final id in (before?['files'] as List?) ?? const [])
        hexOf(id! as Uint8List),
    };
    return {
      if (lost.keys.every(known.contains))
        for (final id in (before?['boxes'] as List?) ?? const [])
          hexOf(id! as Uint8List): id as Uint8List,
    };
  }

  static const _searchedKey = 'last_copy_searched';

  void noteSearched(
    Map<String, Uint8List> lost,
    Map<String, Uint8List> boxes,
  ) => _sql.setLocal(
    _searchedKey,
    lost.isEmpty
        ? null
        : {'files': lost.values.toList(), 'boxes': boxes.values.toList()},
  );

  /// Collected containers whose document this device is to delete, by the
  /// message of the document.
  Map<int, Uint8List> deletedContainers() {
    final queue = {
      for (final r in _sql.select('SELECT msg_id FROM part_deletions'))
        r['msg_id']! as int,
    };
    if (queue.isEmpty) return const {};
    return {
      for (final r in _sql.select(
        'SELECT object_id, part_msg_ids FROM objects '
        'WHERE type = 7 AND state = 3',
      ))
        for (final m in cborDecode(r['part_msg_ids']! as Uint8List)! as List)
          if (queue.contains(m)) m as int: r['object_id']! as Uint8List,
    };
  }

  /// SYNC-7.2-c, INVARIANTS.md rule 14: [deletedContainers] that may have the
  /// last copy of a needed file (a reference that came after the check of
  /// SYNC-7.2-e): not deleted until the file is back or the container is
  /// known not to have it (`ContainerRepacker.rescue`).
  Map<int, Uint8List> heldContainers() {
    final lost = lostInContainers();
    if (lost.isEmpty) return const {};
    final searched = searchedFor(lost);
    return {
      for (final MapEntry(key: msg, value: id) in deletedContainers().entries)
        if (!searched.containsKey(hexOf(id))) msg: id,
    };
  }

  /// SYNC-4.3-f: an own object registered and read up to its last part:
  /// its other documents (a send that arrived but whose message id was
  /// lost, then repeated) are queued for deletion, and the object is no
  /// longer watched.
  void _queueOwnDuplicates() {
    for (final r in _sql.select(
      'SELECT u.object_id, o.part_msg_ids FROM own_uploads u '
      'JOIN objects o ON o.object_id = u.object_id '
      'WHERE u.abandoned = 0 AND u.adopted < 2',
    )) {
      final parts = (cborDecode(r['part_msg_ids']! as Uint8List)! as List)
          .cast<int>();
      if (parts.isEmpty ||
          parts.reduce((a, b) => a > b ? a : b) > appliedUpto) {
        continue; // not read that far yet
      }
      for (final p in _sql.select(
        'SELECT msg_id FROM own_parts WHERE object_id = ?',
        [r['object_id']],
      )) {
        if (!parts.contains(p['msg_id'])) {
          _sql.exec('INSERT OR IGNORE INTO part_deletions(msg_id) VALUES (?)', [
            p['msg_id'],
          ]);
        }
      }
      // A pair stays for the operations that name it (SYNC-4.3-g, item 5).
      _sql.exec(
        'DELETE FROM own_uploads WHERE object_id = ? AND replaces IS NULL '
        'AND moved IS NULL',
        [r['object_id']],
      );
      _sql.exec('UPDATE own_uploads SET adopted = 2 WHERE object_id = ?', [
        r['object_id'],
      ]);
    }
  }

  void queuePartDeletions(Iterable<int> msgIds) => _tx(() {
    for (final id in msgIds) {
      _sql.exec('INSERT OR IGNORE INTO part_deletions(msg_id) VALUES (?)', [
        id,
      ]);
    }
  });

  void markPartsDeleted(Iterable<int> msgIds) => _tx(() {
    for (final id in msgIds) {
      _sql.exec('DELETE FROM part_deletions WHERE msg_id = ?', [id]);
    }
  });

  /// Records one own uploaded part as soon as it is sent (transfer queue:
  /// orphan adoption skips it, SYNC-10-b; re-sealing, SYNC-4.1-e).
  void recordOwnPart(Uint8List objectId, int partIndex, int msgId, int kv) =>
      _sql.exec(
        'INSERT OR REPLACE INTO own_parts(msg_id, object_id, part_index, '
        'key_version) VALUES (?, ?, ?, ?)',
        [msgId, objectId, partIndex, kv],
      );

  /// Records an own uploaded part (re-sealing after a rotation, SYNC-4.1-e).
  void recordOwnParts(Uint8List objectId, List<(int, int)> msgIdAndKv) =>
      _tx(() {
        for (var i = 0; i < msgIdAndKv.length; i++) {
          _sql.exec(
            'INSERT OR REPLACE INTO own_parts(msg_id, object_id, part_index, '
            'key_version) VALUES (?, ?, ?, ?)',
            [msgIdAndKv[i].$1, objectId, i, msgIdAndKv[i].$2],
          );
        }
      });

  // ================================================================ outbox

  /// Queues own operations (plaintext in the encrypted local database,
  /// CRYPTO-4.5-f / SYNC-4.1-e). They are sealed only when sent.
  /// An operation too large for one record ([maxItemsPerRecord],
  /// [maxOpBytesPerRecord]) is refused with [ArgumentError]: the caller
  /// splits it (for example a `packs.repack` into several packs).
  /// [node]: the file the user edited, for a `media.edit`, which names only
  /// an object (SYNC-4.3-g, item 5). Kept locally, never sent.
  void enqueue(List<KnownOp> ops, {required int nowMs, Uint8List? node}) {
    for (final op in ops) {
      final c = op.toCbor();
      if (cborItemCount(c) > maxItemsPerRecord - 16 ||
          cborEncode(c).length > maxOpBytesPerRecord) {
        throw ArgumentError('operation ${op.type} is too large for a record');
      }
    }
    _tx(() {
      final ids = _givenUp();
      for (final op in ops) {
        _sql.exec(
          'INSERT INTO pending_ops(op, queued_at, node) VALUES (?, ?, ?)',
          [
            cborEncode(_queued(op, ids)),
            nowMs,
            node == null ? null : currentNode(node),
          ],
        );
      }
    });
  }

  /// CRYPTO-4.3-f: the device logged in with a `keys.bin` the journal does
  /// not announce (a rollback or a planted file): it sends nothing until
  /// the user enters the password of the current file.
  bool get keysHeld => _sql.local('keys_held') != null;
  set keysHeld(bool v) => _sql.setLocal('keys_held', v ? 1 : null);

  /// CRYPTO-4.3-c item 3: hash and `current_key_version` of the last
  /// accepted `keys.bin`, kept locally.
  AcceptedKeys? get acceptedKeys {
    final h = _sql.local('accepted_keys_hash');
    final v = _sql.local('accepted_keys_version');
    final f = _sql.local('accepted_keys_flags');
    return h is Uint8List && v is int
        ? AcceptedKeys(hash: h, keyVersion: v, flags: f is int ? f : 0)
        : null;
  }

  set acceptedKeys(AcceptedKeys? k) => _tx(() {
    _sql.setLocal('accepted_keys_hash', k?.hash);
    _sql.setLocal('accepted_keys_version', k?.keyVersion);
    _sql.setLocal('accepted_keys_flags', k?.flags);
  });

  /// `keys_hash` of the last `keys.update` or winning `keys.rotate` of the
  /// journal (CRYPTO-4.3-c item 3), null if there is none.
  Uint8List? get announcedKeysHash => _sql.meta('keys_hash') as Uint8List?;

  /// Nothing may be written to the channel: read-only, without the MK of
  /// the current version, or with a `keys.bin` not accepted
  /// (CRYPTO-4.3-f: «профиль не пишет до решения пользователя»).
  bool get writesBlocked => readOnly || needsPassword || keysHeld;

  /// SYNC-7.5-a: this device was retired (`device.retire` with its id, in
  /// the journal or in a loaded snapshot). Its records are ignored by
  /// everyone, so it sends none; reading goes on.
  bool get retired => _sql.exists(
    'SELECT 1 FROM devices WHERE device_id = ? AND retired = 1',
    [_deviceId],
  );

  /// Operations a reconnected device does not send again: decisions and
  /// positions of the retired device (SYNC-7.5-a).
  static const reconnectDropped = {
    'checkpoint',
    'device.register',
    'device.seen',
    'mirror.seen',
    'mirror.take',
    'object.gc',
    'history.compact',
    'keys.update',
    'keys.rotate',
    'rules.upgrade',
  };

  /// SYNC-7.5-a: the local queue for a reconnect under a new device id:
  /// [register] (the new device's `device.register`) first, then every own
  /// operation not confirmed yet, in order, without a seq; nothing in
  /// flight; the seq counter from 1. Returns how many operations are kept.
  int prepareReconnect(KnownOp register) {
    var n = 0;
    _tx(() => n = _prepareReconnect(register));
    return n;
  }

  int _prepareReconnect(KnownOp register) {
    final kept = [
      for (final r in _sql.select(
        'SELECT op, queued_at, grp, node FROM pending_ops ORDER BY local_id',
      ))
        if (!reconnectDropped.contains(
          Op.fromCbor(cborDecode(r['op']! as Uint8List)).type,
        ))
          r,
    ];
    _sql.exec('DELETE FROM pending_ops');
    _sql.exec('DELETE FROM pending_records');
    final now = kept.isEmpty ? 0 : kept.first['queued_at']! as int;
    _sql.exec('INSERT INTO pending_ops(op, queued_at) VALUES (?, ?)', [
      cborEncode(register.toCbor()),
      now,
    ]);
    for (final r in kept) {
      // Registration groups stay groups (SYNC-4.5-h).
      _sql.exec(
        'INSERT INTO pending_ops(op, queued_at, grp, node) '
        'VALUES (?, ?, ?, ?)',
        [r['op'], r['queued_at'], r['grp'], r['node']],
      );
    }
    for (final k in const ['last_seq', 'last_own_msg']) {
      _sql.setLocal(k, null);
    }
    _sql.setLocal(_formerIdsKey, [
      ...?(_sql.local(_formerIdsKey) as List?),
      _deviceId,
    ]);
    // Records of the old device kept for a mirror are keyed by seq, which
    // starts again at 1 (review M2); re-sent under the retired id they
    // would be ignored anyway.
    _sql.exec('DELETE FROM own_records');
    return kept.length;
  }

  List<KnownOp> pendingOps() => [
    for (final r in _sql.select('SELECT op FROM pending_ops ORDER BY local_id'))
      Op.fromCbor(cborDecode(r['op']! as Uint8List)) as KnownOp,
  ];

  int get _lastSeq => (_sql.local('last_seq') as int?) ?? 0;

  // ======================================================== clock

  /// Notes a message the device has just received (its own confirmed
  /// record or part, for example) with the device clock at that moment.
  void noteFreshMessage({required int date, required int nowSeconds}) =>
      _sql.setLocal('fresh_msg', [date, nowSeconds]);

  /// SYNC-5.7-b: automatic deletions (and the container registration limit,
  /// SYNC-4.5-h) trust the clock only when a message was received within
  /// the last hour (device clock) and the clock agrees with its date within
  /// one hour.
  /// SYNC-4.5-h: whether the 12 hours from the container message are
  /// over. With a trusted clock (SYNC-5.7-b) they count from the message
  /// date; otherwise from [sentLocal], the device time when the send
  /// returned (an offset clock still measures elapsed time), and a clock
  /// set back before it counts as expired.
  bool registrationExpired({
    required int nowSeconds,
    required int msgDate,
    required int? sentLocal,
  }) {
    if (clockTrusted(nowSeconds)) {
      return nowSeconds - msgDate >= containerRegistrationLimitSeconds;
    }
    if (sentLocal == null || nowSeconds < sentLocal) return true;
    return nowSeconds - sentLocal >= containerRegistrationLimitSeconds;
  }

  bool clockTrusted(int nowSeconds) {
    final f = _sql.local('fresh_msg') as List?;
    if (f == null) return false;
    final date = f[0]! as int, receivedAt = f[1]! as int;
    if (nowSeconds < receivedAt ||
        nowSeconds - receivedAt > clockToleranceSeconds) {
      return false;
    }
    return (nowSeconds - date).abs() <= clockToleranceSeconds;
  }

  static const _checkedGcKey = 'checked_gc';

  /// SYNC-7.2-e: the queued `object.gc` of [containers] were checked against
  /// the journal as applied now.
  void noteCheckedGc(List<Uint8List> containers) => _sql.setLocal(
    _checkedGcKey,
    containers.isEmpty ? null : {'upto': appliedUpto, 'ids': containers},
  );

  /// SYNC-7.2-e: takes them out of the queue unless sealed; with [stale]
  /// only when something was applied since the check. The next maintenance
  /// window checks and queues them again.
  void dropCheckedGc({bool stale = false}) {
    final checked = _sql.local(_checkedGcKey) as Map?;
    if (checked == null || stale && checked['upto'] == appliedUpto) return;
    final ids = {
      for (final id in checked['ids']! as List) hexOf(id! as Uint8List),
    };
    _tx(() {
      for (final r in _sql.select(
        'SELECT local_id, op FROM pending_ops WHERE seq IS NULL',
      )) {
        final op = Op.fromCbor(cborDecode(r['op']! as Uint8List));
        if (op is KnownOp &&
            op.type == 'object.gc' &&
            ids.contains(hexOf(op.id('object_id')))) {
          _sql.exec('DELETE FROM pending_ops WHERE local_id = ?', [
            r['local_id'],
          ]);
        }
      }
      _sql.setLocal(_checkedGcKey, null);
    });
  }

  /// Operations of the next record to seal, or null when nothing is
  /// queued. Ungrouped operations are taken in order, bounded so every
  /// reader can decode the record (CBOR item and size limits), and never
  /// together with a group; a group (SYNC-4.5-h) is sealed alone and whole
  /// after [_prepareGroup].
  List<Map<String, Object?>>? _nextUnsealed(int nowMs) {
    // A group row lives while any operation of the group is queued (a
    // reconnect may queue a sealed group again, SYNC-7.5-a).
    _sql.exec(
      'DELETE FROM pending_groups WHERE grp NOT IN '
      '(SELECT grp FROM pending_ops WHERE grp IS NOT NULL)',
    );
    dropCheckedGc(stale: true);
    while (true) {
      final candidates = _sql.select(
        'SELECT local_id, op, grp, node FROM pending_ops WHERE seq IS NULL '
        'ORDER BY local_id LIMIT ?',
        [maxOpsPerRecord],
      );
      if (candidates.isEmpty) return null;
      final grp = candidates.first['grp'] as int?;
      if (grp != null) {
        final ops = _prepareGroup(grp, nowMs);
        if (ops == null) continue; // dropped: look again
        return ops;
      }
      _findCollectedOf(candidates);
      final pending = <Map<String, Object?>>[];
      final families = _families();
      final before = <KnownOp>[];
      var items = 0, bytes = 0;
      for (final r in candidates) {
        if (r['grp'] != null) break;
        final b = r['op']! as Uint8List;
        final n = cborItemCount(cborDecode(b));
        if (pending.isNotEmpty &&
            (items + n > maxItemsPerRecord ||
                bytes + b.length > maxOpBytesPerRecord)) {
          break;
        }
        final op = Op.fromCbor(cborDecode(b)) as KnownOp;
        if (_needsIndex(op, r['node'] as Uint8List?, before, families)) break;
        before.add(op);
        pending.add(r);
        items += n;
        bytes += b.length;
      }
      return pending;
    }
  }

  /// SYNC-4.5-h: a registration group about to be sealed. Files already in
  /// `objects` (adopted, or registered by an earlier attempt) are dropped
  /// with their node operation, and so is the container's own `object.add`
  /// when it is known; what is queued behind goes on with the node the file
  /// has (SYNC-4.5-i). Groups of a repack or a rotation past the 12-hour
  /// limit from the container message are dropped, with every unsent group
  /// of that container: the files are still in the old one. A repack group
  /// (SYNC-7.3-d: `object.add` of the new container + `container.repack`)
  /// goes whole or, when its container is known, not at all. A group of a
  /// rotation by containers (CRYPTO-4.5-g: `object.reencrypt` with `in`)
  /// loses the operations whose new object is known. Node operations still
  /// needed without their `object.add` leave the group at once: a cut-off
  /// before the sealing must neither drop them nor settle them again
  /// (SYNC-4.5-i, item 3). In a group of an adoption they are dropped
  /// instead, and so are those of files that must not come back any more
  /// (SYNC-10-e). Returns the operations left, or null when the group was
  /// dropped or is left empty.
  /// Null too when a hidden file of an adoption got another place ([rehide],
  /// SYNC-10-f): the caller looks at the queue again.
  List<Map<String, Object?>>? _prepareGroup(
    int grp,
    int nowMs, {
    bool rehide = true,
  }) {
    final g = _sql.one(
      'SELECT container, msg_date, sent_local, adoption FROM pending_groups '
      'WHERE grp = ?',
      [grp],
    );
    // Not the groups of a recovery by captions of the same container: they
    // register files, however late.
    void dropMoves() {
      for (final r in _sql.select(
        'SELECT grp FROM pending_groups WHERE container = ?',
        [g!['container']],
      )) {
        final rows = _sql.select(
          'SELECT op FROM pending_ops WHERE seq IS NULL AND grp = ?',
          [r['grp']],
        );
        if (!_movesFiles(rows)) continue;
        _sql.exec('DELETE FROM pending_ops WHERE seq IS NULL AND grp = ?', [
          r['grp'],
        ]);
        _sql.exec('DELETE FROM pending_groups WHERE grp = ?', [r['grp']]);
        _giveUpReencrypts([
          for (final o in rows) Op.fromCbor(cborDecode(o['op']! as Uint8List)),
        ]);
      }
    }

    final now = nowMs ~/ 1000;
    if (g == null) {
      // A group without its row cannot be checked: not sent (writer bug).
      _tx(() {
        _sql.exec('DELETE FROM pending_ops WHERE seq IS NULL AND grp = ?', [
          grp,
        ]);
      });
      return null;
    }
    final rows = _sql.select(
      'SELECT local_id, op, grp, node FROM pending_ops '
      'WHERE seq IS NULL AND grp = ? '
      'ORDER BY local_id',
      [grp],
    );
    final adoption = Adoption.fromCbor(g['adoption'] as Uint8List?);
    if ((g['container']! as Uint8List).isEmpty) {
      // SYNC-10-f: stand-alone files of an adoption.
      return adoption != null && _rehide(adoption, rows, rows) ? null : rows;
    }
    final moves = _movesFiles(rows);
    if (moves &&
        registrationExpired(
          nowSeconds: now,
          msgDate: g['msg_date']! as int,
          sentLocal: g['sent_local'] as int?,
        )) {
      _tx(dropMoves);
      return null;
    }
    // CRYPTO-4.5-g: the new container of a repack or a rotation went out
    // under the old key after a `keys.rotate` this device had not read.
    // Other devices could not tell that it is old, so it is given up: the
    // files are still in the old container. Not once a group of it was
    // applied: its other entries would stay without rows.
    if (moves &&
        !_sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [
          g['container'],
        ]) &&
        _sentPastRotation(g['container']! as Uint8List)) {
      _tx(dropMoves);
      return null;
    }
    final known = <String>{}, adding = <String>{};
    bool inObjects(Object? id) =>
        id is Uint8List &&
        _sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [id]);
    final keep = <Map<String, Object?>>[];
    final drop = <Object?>[];
    final nodes = <(Object?, KnownOp)>[];
    final free = <Object?>[]; // still needed, without the group
    var files = 0;
    for (final r in rows) {
      final op = Op.fromCbor(cborDecode(r['op']! as Uint8List));
      final f = op is KnownOp ? op.fields : const <String, Object?>{};
      final id = f['object_id'];
      final isNode = op.type == 'node.create' || op.type == 'node.version';
      if (op.type == 'object.add' && inObjects(id)) {
        drop.add(r['local_id']);
        if (f['in'] != null) known.add(hexOf(id! as Uint8List));
      } else if (isNode && id is Uint8List && known.contains(hexOf(id))) {
        nodes.add((r['local_id'], op as KnownOp));
      } else if (isNode && id is Uint8List && !adding.contains(hexOf(id))) {
        free.add(r['local_id']);
      } else if (op.type == 'container.repack' &&
          inObjects(f['new_object_id'])) {
        // SYNC-7.3-d: the record was applied already (queued again after a
        // reconnect): the repack without the `object.add` of its container
        // would be empty.
        drop.add(r['local_id']);
      } else if (op.type == 'object.reencrypt' &&
          f['in'] != null &&
          inObjects(f['new_object_id'])) {
        // CRYPTO-4.5-g: applied already (the confirmation was lost).
        drop.add(r['local_id']);
      } else {
        if (op.type == 'object.add' && f['in'] != null) {
          files++;
          adding.add(hexOf(id! as Uint8List));
        }
        if (op.type == 'container.repack') files++;
        if (op.type == 'object.reencrypt' && f['in'] != null) files++;
        keep.add(r);
      }
    }
    final out = <KnownOp>[]; // SYNC-10-e: registered without a node after all
    if (adoption != null) {
      final cids = <String, Uint8List?>{};
      keep.removeWhere((r) {
        final op = Op.fromCbor(cborDecode(r['op']! as Uint8List));
        if (op is! KnownOp) return false;
        if (op.type == 'object.add') {
          cids[hexOf(op.id('object_id'))] = op.fields['cid'] as Uint8List?;
        }
        if (op.type != 'node.create' ||
            !adoption.staysOut(this, op.id('object_id'), cids) ||
            _named(op.id('node_id'))) {
          return false;
        }
        out.add(op);
        drop.add(r['local_id']);
        return true;
      });
      final going = {
        for (final r in keep) r['local_id'],
        ...free,
        for (final (local, op) in nodes)
          if (_named(op.id('node_id'))) local,
      };
      if (rehide &&
          _rehide(adoption, rows, [
            for (final r in rows)
              if (going.contains(r['local_id'])) r,
          ])) {
        return null;
      }
    }
    _tx(() {
      for (final (local, op) in nodes) {
        (_nodeSettled(op) || adoption != null && !_named(op.id('node_id'))
                ? drop
                : free)
            .add(local);
      }
      for (final id in free) {
        _sql.exec('UPDATE pending_ops SET grp = NULL WHERE local_id = ?', [id]);
      }
      // Nothing left to register: the container's object.add alone would
      // leave it without holders (SYNC-4.5-b), so it goes too.
      for (final r in files == 0 ? keep : const <Map<String, Object?>>[]) {
        _sql.exec('DELETE FROM pending_ops WHERE local_id = ?', [
          r['local_id'],
        ]);
      }
      for (final id in drop) {
        _sql.exec('DELETE FROM pending_ops WHERE local_id = ?', [id]);
      }
      if (nodes.isNotEmpty) _requeueNodes();
      // SYNC-4.3-g, item 4: without its node the object ends no pair.
      for (final op in out) {
        _sql.exec(
          'UPDATE own_uploads SET adopted = 0 WHERE object_id = ? AND '
          'abandoned = 1 AND replaces IS NOT NULL',
          [op.id('object_id')],
        );
      }
      if (out.isNotEmpty) _requeue(_givenUp());
    });
    if (files == 0 && free.isEmpty) return null;
    if (nodes.isEmpty && free.isEmpty) return keep;
    // Read again: settling may have changed them.
    final left = {if (files > 0) ...keep.map((r) => r['local_id']), ...free};
    return [
      for (final r in rows)
        if (left.contains(r['local_id']))
          _sql.one(
            'SELECT local_id, op, grp, node FROM pending_ops '
            'WHERE local_id = ?',
            [r['local_id']],
          )!,
    ];
  }

  /// SYNC-10-f: the hidden files among the `node.create` of [rows], which
  /// belong to the group [all] of [adoption], go to another place when theirs
  /// is not hidden any more, is in the bin or is gone. The folders this takes
  /// are queued ahead of the group. Returns whether anything changed.
  bool _rehide(
    Adoption adoption,
    List<Map<String, Object?>> all,
    List<Map<String, Object?>> rows,
  ) {
    KnownOp opOf(Map<String, Object?> r) =>
        Op.fromCbor(cborDecode(r['op']! as Uint8List)) as KnownOp;
    final adds = {
      for (final op in all.map(opOf))
        if (op.type == 'object.add') hexOf(op.id('object_id')): op,
    };
    bool hides(String hex) {
      if (adoption.hidden.contains(hex)) return true;
      final add = adds[hex];
      return add != null &&
          contentIsHidden(
            this,
            add.fields['cid'] as Uint8List?,
            size: add.integer('size'),
          );
    }

    final placer = PathPlacer(this);
    final moved = <(Object?, KnownOp)>[];
    for (final r in rows) {
      final op = opOf(r);
      if (op.type != 'node.create') continue;
      final object = op.id('object_id'), hex = hexOf(object);
      if (!hides(hex) ||
          isHiddenPlace(_sql, op.fields['parent_id'] as Uint8List?)) {
        continue;
      }
      final (folder, name) = placer.placeHidden(
        adoption.paths[hex],
        adoption.truncated.contains(hex),
        object,
      );
      moved.add((
        r['local_id'],
        KnownOp('node.create', {
          ...op.fields,
          'parent_id': folder,
          'name': name,
        }),
      ));
    }
    if (moved.isEmpty) return false;
    _tx(() {
      var local =
          (_sql.one('SELECT min(local_id) AS m FROM pending_ops')!['m']!
              as int) -
          placer.ops.length;
      for (final op in placer.ops) {
        _sql.exec(
          'INSERT INTO pending_ops(local_id, op, queued_at) VALUES (?, ?, 0)',
          [local++, cborEncode(op.toCbor())],
        );
      }
      for (final (id, op) in moved) {
        _sql.exec('UPDATE pending_ops SET op = ? WHERE local_id = ?', [
          cborEncode(op.toCbor()),
          id,
        ]);
      }
    });
    return true;
  }

  /// SYNC-10-e: whether something the user did since names the own node
  /// [id] of an adoption still queued: an operation or an upload task.
  bool _named(Uint8List id) => _sql.exists(
    'SELECT 1 FROM pending_ops WHERE seq IS NULL AND '
    '(instr(op, ?1) > 0 OR node = ?1) AND (grp IS NULL OR grp NOT IN '
    '(SELECT grp FROM pending_groups WHERE adoption IS NOT NULL)) '
    'UNION ALL SELECT 1 FROM upload_queue WHERE instr(item, ?1) > 0',
    [id],
  );

  /// SYNC-4.5-h: whether the group [rows] is of a repack or a rotation.
  static bool _movesFiles(List<Map<String, Object?>> rows) => rows.any((r) {
    final op = Op.fromCbor(cborDecode(r['op']! as Uint8List));
    return op.type == 'container.repack' || op.type == 'object.reencrypt';
  });

  /// SYNC-4.5-i, item 6: settles the registration groups at the head of the
  /// queue whose container is known, as sealing would. Returns their rows as
  /// they were before. Inside a transaction.
  List<Map<String, Object?>> _settleHeadGroups() {
    final out = <Map<String, Object?>>[];
    while (true) {
      final rows = _sql.select(
        'SELECT local_id, op, queued_at, grp FROM pending_ops '
        'WHERE seq IS NULL AND grp = (SELECT p.grp FROM pending_ops p '
        'JOIN pending_groups g ON g.grp = p.grp '
        'JOIN objects o ON o.object_id = g.container WHERE p.local_id = '
        '(SELECT min(local_id) FROM pending_ops WHERE seq IS NULL)) '
        'ORDER BY local_id',
      );
      if (rows.isEmpty || _movesFiles(rows)) return out;
      out.addAll(rows);
      if (_prepareGroup(rows.first['grp']! as int, 0, rehide: false) != null) {
        return out;
      }
    }
  }

  /// An own part of [objectId] lies (or, when only its version is known, may
  /// lie) after the last winning rotation although it was sent with a caption
  /// of an older key version.
  bool _sentPastRotation(Uint8List objectId) => _sql.exists(
    'SELECT 1 FROM own_parts WHERE object_id = ? AND msg_id > ? AND '
    'coalesce(sent_version, key_version) < ?',
    [objectId, rotationBound()?.$1 ?? 0, keyVersion],
  );

  /// CRYPTO-4.5-g: a stand-alone re-encryption not sealed yet whose new
  /// object went up under the old key past a rotation is given up: every
  /// device sees the old object as old, and the next run takes it.
  void _dropLateReencrypts() {
    if (keyVersion == 1) return;
    // Asked first, so that the queue is not decoded every time.
    final late = {
      for (final r in _sql.select(
        'SELECT msg_id FROM own_parts WHERE msg_id > ? AND '
        'coalesce(sent_version, key_version) < ? AND object_id NOT IN '
        '(SELECT object_id FROM objects) AND object_id NOT IN '
        '(SELECT object_id FROM own_uploads WHERE abandoned = 1)',
        [rotationBound()?.$1 ?? 0, keyVersion],
      ))
        r['msg_id']! as int,
    };
    if (late.isEmpty) return;
    for (final r in _sql.select(
      'SELECT local_id, op FROM pending_ops WHERE seq IS NULL AND grp IS NULL',
    )) {
      final op = Op.fromCbor(cborDecode(r['op']! as Uint8List));
      if (op is! KnownOp || op.type != 'object.reencrypt') continue;
      final parts = op.fields['parts']! as List;
      if (!parts.any((p) => late.contains((p as Map)['msg_id']))) continue;
      final id = op.id('new_object_id');
      _tx(() {
        _sql.exec('DELETE FROM pending_ops WHERE local_id = ?', [
          r['local_id'],
        ]);
        noteOwnUpload(id, op.fields['fk']! as Uint8List);
        abandonOwnUpload(id);
        _giveUpReencrypts([op]);
      });
    }
  }

  /// SYNC-4.5-b, SYNC-4.5-h: queues the registration of container
  /// [containerId] (its message dated [msgDate], seconds) as [records]:
  /// groups, each sealed alone and whole into one record, in this order.
  /// The first must begin with the container's `object.add` and hold at
  /// least one file. Each group must fit one record ([fitsOneRecord]).
  /// An `object.add` whose record has no node operation for it registers a
  /// file without a node (SYNC-10-e). An empty [containerId]: a group of no
  /// container (SYNC-10-f), stand-alone files. [adoption]: the
  /// groups are not the writer's, see [Adoption].
  void enqueueRegistration({
    required Uint8List containerId,
    required int msgDate,
    required List<List<KnownOp>> records,
    required int nowMs,
    int? sentLocal,
    Adoption? adoption,
  }) {
    for (final r in records) {
      if (r.isEmpty || !fitsOneRecord(r)) {
        throw ArgumentError('a registration record does not fit');
      }
    }
    _tx(() {
      final ids = _givenUp();
      for (final r in records) {
        _sql.exec(
          'INSERT INTO pending_groups(container, msg_date, sent_local, '
          'adoption) VALUES (?, ?, ?, ?)',
          [containerId, msgDate, sentLocal, adoption?.toCbor(r)],
        );
        final grp = _db.lastInsertRowId;
        final bare = _bareAdds(r);
        for (final op in r) {
          _sql.exec(
            'INSERT INTO pending_ops(op, queued_at, grp) VALUES (?, ?, ?)',
            [cborEncode(_queued(op, ids, bare: bare)), nowMs, grp],
          );
        }
      }
    });
  }

  /// Whether [ops] fit one record (operation count, CBOR items and size).
  static bool fitsOneRecord(List<KnownOp> ops) {
    return (RecordCost()..addAll(ops)).fits;
  }

  /// SYNC-4.1-c: the next record to send, or null. Only one record is in
  /// flight: `seq + 1` waits until `seq` is confirmed (applied from the
  /// channel, not rejected). Nothing is sent before the channel is read to
  /// the end ([caughtUp], SYNC-4.1-e), in read-only mode or without the MK
  /// of the current key version.
  OutgoingRecord? nextOutgoing({required bool caughtUp, required int nowMs}) {
    if (!caughtUp ||
        readOnly ||
        needsPassword ||
        behindEpoch ||
        retired ||
        keysHeld) {
      return null;
    }
    var rec = _sql.one('SELECT * FROM pending_records ORDER BY seq LIMIT 1');
    if (rec == null) {
      _dropLateReencrypts();
      final pending = _nextUnsealed(nowMs);
      if (pending == null) return null;
      final seq = _nextSeq();
      _tx(() {
        final families = _families();
        final added = <String>{};
        for (final r in pending) {
          final op = Op.fromCbor(cborDecode(r['op']! as Uint8List)) as KnownOp;
          if (op.type == 'object.add') added.add(hexOf(op.id('object_id')));
          _sql.exec(
            'UPDATE pending_ops SET seq = ?, op = ? WHERE local_id = ?',
            [
              seq,
              cborEncode(
                _resolved(
                  op,
                  r['node'] as Uint8List?,
                  families,
                  added,
                ).toCbor(),
              ),
              r['local_id'],
            ],
          );
        }
        _sql.exec('INSERT INTO pending_records(seq, state) VALUES (?, ?)', [
          seq,
          _Rec.ready,
        ]);
        _sql.setLocal('last_seq', seq);
      });
      rec = _sql.one('SELECT * FROM pending_records WHERE seq = ?', [seq])!;
    }
    final seq = rec['seq']! as int;
    if (rec['state'] == _Rec.sent) return null; // waiting for confirmation
    final ops = [
      for (final r in _sql.select(
        'SELECT op FROM pending_ops WHERE seq = ? ORDER BY local_id',
        [seq],
      ))
        Op.fromCbor(cborDecode(r['op']! as Uint8List)),
    ];
    final blockBytes = rec['block'] as Uint8List?;
    JournalRecord record;
    if (blockBytes != null) {
      record = JournalRecord(
        dev: _deviceId,
        seq: seq,
        at: nowMs,
        block: JournalBlockRef.fromCbor(cborDecode(blockBytes))!,
      );
    } else {
      record = JournalRecord(dev: _deviceId, seq: seq, at: nowMs, ops: ops);
      if (!recordFitsText(record)) {
        return OutgoingRecord._(seq, null, encodeBlockPlaintext(ops));
      }
    }
    final text = _seal(encodeRecordPayload(record));
    _sql.exec('UPDATE pending_records SET state = ? WHERE seq = ?', [
      _Rec.sent,
      seq,
    ]);
    return OutgoingRecord._(seq, text, null);
  }

  /// Seals with JK of the current (winning) key version — never with a
  /// version whose rotation has not won yet (CRYPTO-4.5, item 5).
  String _seal(Uint8List payload) {
    final kv = keyVersion;
    final plain = padJournalPayload(payload);
    try {
      final env = sealEnvelope(
        crypto: _crypto,
        key: _keys.journalKey(kv),
        keyVersion: kv,
        plaintext: plain,
        ad: EnvelopeCodec.journalAd(kv, _storageId, channelEpoch),
      );
      return envelopeToText(EnvelopeFormat.journalPrefix, env);
    } finally {
      wipe(plain);
    }
  }

  /// The type-4 block of record [seq] was uploaded.
  void attachBlock(int seq, JournalBlockRef ref) {
    _sql.exec('UPDATE pending_records SET block = ? WHERE seq = ?', [
      cborEncode(ref.toCbor()),
      seq,
    ]);
  }

  /// The transport reports the message id of record [seq]
  /// (`updateMessageSendSucceeded`). Not a confirmation yet (4.1).
  void onSendSucceeded(int seq, int msgId) {
    _sql.exec('UPDATE pending_records SET sent_msg_id = ? WHERE seq = ?', [
      msgId,
      seq,
    ]);
  }

  /// SYNC-4.1-d: final failure (`updateMessageSendFailed`): the same seq is
  /// sent again.
  void onSendFailed(int seq) {
    _sql.exec(
      'UPDATE pending_records SET state = ?, sent_msg_id = NULL WHERE seq = ?',
      [_Rec.retry, seq],
    );
  }

  /// Records marked sent by an earlier run of the profile whose sending
  /// was cut off (a crash before the transport took the message, or a
  /// failure reported to nobody): sent again with the same seq after the
  /// channel was read (SYNC-4.1-d; a duplicate is skipped, 5.5). Returns
  /// how many.
  int resetUnconfirmedSends() {
    final n = _sql.select('SELECT seq FROM pending_records WHERE state = ?', [
      _Rec.sent,
    ]).length;
    _sql.exec(
      'UPDATE pending_records SET state = ?, sent_msg_id = NULL '
      'WHERE state = ?',
      [_Rec.retry, _Rec.sent],
    );
    return n;
  }

  void _confirmOwn(int seq, {int? msgId}) {
    if (msgId != null && _keepOwnRecords) {
      // SYNC-12.6-e: kept while a mirror may not have it yet.
      final rows = _sql.select(
        'SELECT op, queued_at FROM pending_ops WHERE seq = ? '
        'ORDER BY local_id',
        [seq],
      );
      if (rows.isNotEmpty) {
        _sql.exec(
          'INSERT OR REPLACE INTO own_records(seq, msg_id, ops, queued) '
          'VALUES (?, ?, ?, ?)',
          [
            seq,
            msgId,
            cborEncode([
              for (final r in rows) cborDecode(r['op']! as Uint8List),
            ]),
            cborEncode([for (final r in rows) r['queued_at']]),
          ],
        );
      }
    }
    _followConfirmed(seq);
    _sql.exec('DELETE FROM pending_ops WHERE seq = ?', [seq]);
    _sql.exec('DELETE FROM pending_records WHERE seq = ?', [seq]);
    pruneOwnRecords();
  }

  /// SYNC-4.5-i: node operations of the confirmed record [seq] were empty for
  /// files another device had registered first. Those still needed
  /// ([_nodeSettled]) are queued again in their place; not those of an
  /// adoption (SYNC-10-e).
  void _followConfirmed(int seq) {
    var any = false;
    for (final r in _sql.select(
      'SELECT local_id, op, grp IN (SELECT grp FROM pending_groups WHERE '
      'adoption IS NOT NULL) AS adopted '
      'FROM pending_ops WHERE seq = ? AND grp IS NOT NULL '
      'ORDER BY local_id',
      [seq],
    )) {
      final op = Op.fromCbor(cborDecode(r['op']! as Uint8List));
      if (op is! KnownOp ||
          op.type != 'node.create' && op.type != 'node.version' ||
          !op.has('object_id')) {
        continue;
      }
      any = true;
      if (_nodeSettled(op) || r['adopted'] == 1 && !_named(op.id('node_id'))) {
        continue;
      }
      _sql.exec(
        'UPDATE pending_ops SET seq = NULL, grp = NULL WHERE local_id = ?',
        [r['local_id']],
      );
    }
    if (any) _requeueNodes();
  }

  /// SYNC-5.5-o: the next own seq is above every own number this device
  /// has seen (local counter, `seen_ops`, own records in the channel).
  int _nextSeq() {
    final top = seenOps.maxSeq(_deviceId);
    return (top > _lastSeq ? top : _lastSeq) + 1;
  }

  /// SYNC-5.5-o: an own record seen in the channel lifts the counter.
  void _noteOwnSeq(int seq) {
    if (seq > _lastSeq) _sql.setLocal('last_seq', seq);
  }

  List<Uint8List> _pendingOpBytes(int seq) => [
    for (final r in _sql.select(
      'SELECT op FROM pending_ops WHERE seq = ? ORDER BY local_id',
      [seq],
    ))
      r['op']! as Uint8List,
  ];

  bool _sameOps(List<Uint8List> a, List<KnownOp> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!bytesEqual(a[i], cborEncode(b[i].toCbor()))) return false;
    }
    return true;
  }

  /// Whether pending record [seq] holds exactly [ops] (true when there is
  /// no pending record [seq]: nothing to lose).
  /// An own duplicate stored as a journal block: the same record only if
  /// the pending record refers to the same block object (review M1).
  bool _sameBlockAsPending(int seq, JournalBlockRef block) {
    final r = _sql.one('SELECT block FROM pending_records WHERE seq = ?', [
      seq,
    ]);
    if (r == null) return _pendingOpBytes(seq).isEmpty;
    final mine = r['block'] as Uint8List?;
    if (mine == null) return false;
    final ref = JournalBlockRef.fromCbor(cborDecode(mine));
    return ref != null && bytesEqual(ref.objectId, block.objectId);
  }

  bool _sameAsPending(int seq, List<Op> ops) {
    final mine = _pendingOpBytes(seq);
    if (mine.isEmpty) return true;
    return ops.every((o) => o is KnownOp) &&
        _sameOps(mine, ops.cast<KnownOp>());
  }

  /// An own record was applied from the channel (SYNC-4.1-c, 5.5-o).
  void _confirmAppliedOwn(JournalRecord record, List<KnownOp> ops, int msgId) {
    final seq = record.seq;
    _noteOwnSeq(seq);
    final mine = _pendingOpBytes(seq);
    if (mine.isNotEmpty && _sameOps(mine, ops)) {
      _confirmOwn(seq, msgId: msgId);
      return;
    }
    if (_keepOwnRecords) {
      // SYNC-12.6-e: sent before the database was restored from a copy. A
      // rebuild reads records again that are kept with their own times.
      _sql.exec(
        'INSERT OR IGNORE INTO own_records(seq, msg_id, ops, queued) '
        'VALUES (?, ?, ?, ?)',
        [
          seq,
          msgId,
          cborEncode([for (final o in ops) o.toCbor()]),
          cborEncode([for (final _ in ops) record.at]),
        ],
      );
      pruneOwnRecords();
    }
    if (mine.isNotEmpty) {
      // Another numbering of the same seq (restored database): ours are
      // not in the channel yet; send them again under new numbers.
      _renumberPendingFrom(seq);
      return;
    }
    // No pending record with this seq. A restored database may still hold
    // these very operations unnumbered: they are confirmed, not resent. The
    // settling may have dropped some of them just now (SYNC-4.5-i, item 6).
    final settled = _settleHeadGroups();
    final queued = _sql.select(
      'SELECT local_id, op, queued_at, grp FROM pending_ops '
      'WHERE seq IS NULL '
      'ORDER BY local_id LIMIT ?',
      [ops.length + settled.length],
    );
    _findCollectedOf(queued);
    final live = {for (final r in queued) r['local_id']! as int};
    final entries = [
      ...queued,
      for (final r in settled)
        if (!live.contains(r['local_id'])) r,
    ]..sort((x, y) => (x['local_id']! as int).compareTo(y['local_id']! as int));
    // The sent ones were settled by their nodes (SYNC-4.3-g, item 5): an
    // object counts as the same as any of its family.
    var families = _families();
    Uint8List plain(KnownOp op) => cborEncode(
      _mapReferences(op, (id) => families[hexOf(id)]?.first ?? id),
    );
    final sent = <int>[];
    var i = 0;
    for (final r in entries) {
      if (i == ops.length) break;
      final id = r['local_id']! as int;
      final op = Op.fromCbor(cborDecode(r['op']! as Uint8List)) as KnownOp;
      if (_sentUnderLive(op, ops[i])) families = _families();
      final same = bytesEqual(plain(op), plain(ops[i]));
      if (live.contains(id)) {
        // Queued after the record was sealed: the same edit made again.
        if (!same || (r['queued_at']! as int) > record.at) break;
        sent.add(id);
      }
      if (same) i++;
    }
    // What else the record holds was queued after the copy was taken.
    for (final id in sent) {
      _sql.exec('DELETE FROM pending_ops WHERE local_id = ?', [id]);
    }
  }

  /// SYNC-4.5-i, item 6: whether [sent], of an own record, is [op] of the
  /// queue with a live object in place of the collected one: then what is
  /// queued on the collected one means that object. Inside a transaction.
  bool _sentUnderLive(KnownOp op, KnownOp sent) {
    if (op.type != sent.type ||
        op.type != 'node.create' && op.type != 'node.version' ||
        !op.has('object_id') ||
        !sent.has('object_id') ||
        !bytesEqual(op.id('node_id'), sent.id('node_id'))) {
      return false;
    }
    final from = op.id('object_id'), to = sent.id('object_id');
    if (!_sql.exists(
      'SELECT 1 FROM objects f JOIN objects g ON g.cid = f.cid '
      'WHERE f.object_id = ? AND f.state = 3 AND g.object_id = ? AND '
      'g.object_id <> f.object_id',
      [from, to],
    )) {
      return false;
    }
    _setMoved(from, to);
    return true;
  }

  /// SYNC-5.5-o: pending records from [seq] on get fresh numbers above
  /// every own seq seen, in the same order, and are sent again.
  void _renumberPendingFrom(int seq) {
    final recs = [
      for (final r in _sql.select(
        'SELECT seq FROM pending_records WHERE seq >= ? ORDER BY seq',
        [seq],
      ))
        r['seq']! as int,
    ];
    _renumber(recs);
  }

  /// Gives pending records [recs] (ascending) new numbers above every seq
  /// this device used or saw; they are sent again.
  void _renumber(List<int> recs) {
    if (recs.isEmpty) return;
    var next = _nextSeq();
    final top = recs.last;
    if (next <= top) next = top + 1;
    // Two passes through negative numbers keep the primary key unique.
    for (final s in recs) {
      _sql.exec('UPDATE pending_records SET seq = ? WHERE seq = ?', [-s, s]);
      _sql.exec('UPDATE pending_ops SET seq = ? WHERE seq = ?', [-s, s]);
    }
    for (final s in recs) {
      _sql.exec(
        'UPDATE pending_records SET seq = ?, state = ?, sent_msg_id = NULL '
        'WHERE seq = ?',
        [next, _Rec.retry, -s],
      );
      _sql.exec('UPDATE pending_ops SET seq = ? WHERE seq = ?', [next, -s]);
      _sql.setLocal('last_seq', next);
      next++;
    }
  }

  bool get _keepOwnRecords =>
      _sql.exists('SELECT 1 FROM mirrors WHERE enabled = 1');

  /// SYNC-12.6-e: own confirmed records are kept only above the smallest
  /// `seen_upto_msg` of the enabled mirrors (none without mirrors; all
  /// while a mirror has not reported yet).
  void pruneOwnRecords() {
    final enabled = _sql.select(
      'SELECT seen_upto_msg FROM mirrors WHERE enabled = 1',
    );
    if (enabled.isEmpty) {
      _sql.exec('DELETE FROM own_records');
      return;
    }
    if (enabled.any((r) => r['seen_upto_msg'] == null)) return;
    final min = enabled
        .map((r) => r['seen_upto_msg']! as int)
        .reduce((a, b) => a < b ? a : b);
    _sql.exec('DELETE FROM own_records WHERE msg_id <= ?', [min]);
  }

  // ================================================================ epochs

  /// `meta.channel_epoch` of the state (12.6).
  int get channelEpoch => _sql.metaInt('channel_epoch', 0);

  /// The highest channel epoch this device knows (SYNC-12.6-a).
  int get knownEpoch {
    final k = (_sql.local('known_epoch') as int?) ?? 0;
    return k > channelEpoch ? k : channelEpoch;
  }

  /// SYNC-12.6-a: the bound channel belongs to an older epoch than one
  /// this device knows: nothing is written there.
  bool get behindEpoch => knownEpoch > channelEpoch;

  void noteKnownEpoch(int epoch) {
    if (epoch > ((_sql.local('known_epoch') as int?) ?? 0)) {
      _sql.setLocal('known_epoch', epoch);
    }
  }

  /// The channel the profile is bound to (`sync_state.channel_ref`).
  Object? get channelRef => _sql.local('channel_ref');
  set channelRef(Object? ref) => _sql.setLocal('channel_ref', ref);

  /// Own records go on after the highest own `seq` the state has seen, so
  /// a reused device id never repeats a number (restore, SYNC-12.6-e).
  void adoptSeqFromSeen() {
    final top = seenOps.maxSeq(_deviceId);
    if (top > _lastSeq) _sql.setLocal('last_seq', top);
  }

  /// SYNC-12.2-b: apply the journal of an emergency mirror map without
  /// checkpoints, from the start of the copies (duplicates of the loaded
  /// snapshot are skipped by `seen_ops`).
  void rewindForEmergency() => _tx(() {
    watchForGap();
    _skipped = SkippedPurges();
    _sql.setLocal('skip_checkpoints', 1);
    _sql.setMeta('applied_upto_msg', 0);
    _sql.setLocal('last_journal_msg', 0);
  });

  /// SYNC-12.2-c: from here on the journal of a mirror is applied to the
  /// state just loaded; see [historyGap] and [recordsMissing]. Without
  /// [compare] its checkpoints are skipped: a record is missing.
  void watchForGap({bool compare = true}) => _gap = JournalGap(
    channelEpoch,
    seenOps,
    compare: compare,
    gone: {
      for (final r in _sql.select('SELECT node_id FROM nodes WHERE purged = 2'))
        hexOf(r['node_id']! as Uint8List),
    },
  );

  /// SYNC-12.2-c: records are missing, maybe a restore from the bin: what the
  /// trash term deleted since [watchForGap] is in the bin again, and all that
  /// is there gets a full term from the switch of the channel.
  void keepInBin() => _tx(() {
    RulesV1(_sql, _crypto).keepInBin(
      _gap!.gone,
      // [restartBinTerm] gives the real date.
      ApplyContext(
        msgId: appliedUpto,
        date: 0,
        dev: deviceId,
        sealedKeyVersion: keyVersion,
      ),
    );
    _sql.setLocal('restart_bin', 1);
  });

  /// The term of everything in the bin starts at [date], if [keepInBin] was
  /// called.
  void restartBinTerm(int date) {
    if (_sql.local('restart_bin') != 1) return;
    _sql.exec(
      'UPDATE nodes SET bin_from = max(bin_from, ?) WHERE bin_from IS NOT NULL',
      [date],
    );
    _sql.setLocal('restart_bin', null);
  }

  /// SYNC-12.2-c: whether the journal applied since [watchForGap] lacks a
  /// record: a hole in `seq` the loaded state did not have, or one of
  /// [copies], the texts of its records in the mirror, that is damaged, or is
  /// of an older epoch and was never applied.
  bool recordsMissing(Iterable<String?> copies) {
    final gap = _gap!;
    final seen = seenOps;
    if (gap.last case (final dev, final seq)) seen.add(dev, seq);
    return seen.hasGapSince(gap.loadedOps) ||
        copies.any((text) => _damagedOrLeft(text, seen));
  }

  bool _damagedOrLeft(String? text, SeenOps seen) {
    try {
      if (text == null || !_keys.hasVersion(journalKeyVersionOf(text))) {
        return true;
      }
      final opened = EnvelopeCodec(_crypto, _keys).openJournalAnyEpoch(
        text,
        storageId: _storageId,
        maxEpoch: channelEpoch + maxEpochsAhead,
      );
      if (opened == null) return true;
      if (opened.$1 >= channelEpoch) return false;
      final r = decodeRecordPayload(unpadJournalPayload(opened.$2));
      return !seen.contains(r.dev, r.seq) &&
          !_sql.exists(
            'SELECT 1 FROM devices WHERE device_id = ? AND retired = 1',
            [r.dev],
          );
    } on MnemosCryptoException {
      return true;
    } on RecordFormatException {
      return true;
    }
  }

  /// SYNC-12.2-d: whether journal record [text], whose date is not known,
  /// could still change the state just loaded.
  bool mayApply(String? text) {
    try {
      if (text == null) return false;
      final kv = journalKeyVersionOf(text);
      if (kv < keyVersion || !_keys.hasVersion(kv)) return false;
      final opened = EnvelopeCodec(_crypto, _keys).openJournalAnyEpoch(
        text,
        storageId: _storageId,
        maxEpoch: channelEpoch + maxEpochsAhead,
      );
      if (opened == null || opened.$1 < channelEpoch) return false;
      final r = decodeRecordPayload(unpadJournalPayload(opened.$2));
      return !seenOps.contains(r.dev, r.seq) &&
          !_sql.exists(
            'SELECT 1 FROM devices WHERE device_id = ? AND retired = 1',
            [r.dev],
          );
    } on MnemosCryptoException {
      return false;
    } on RecordFormatException {
      return true;
    }
  }

  /// SYNC-12.2-c: whether the journal applied since [watchForGap] does not
  /// reach back to the snapshot it was applied to: [loaded] (null:
  /// none), which holds the records up to [upto]. Also true if an authentic
  /// record was skipped because it is of a later key version or epoch than
  /// the state got to in the end.
  bool historyGap(Uint8List? loaded, int upto) {
    final gap = _gap;
    if (gap == null) return false;
    final held = loaded == null ? '' : hexOf(loaded);
    bool missing(String? snapshot, (int, int)? from) =>
        snapshot != held &&
        (from == null || from.$1 != gap.loadedEpoch || from.$2 > upto);
    return gap.startsFrom.entries.any((e) => missing(e.key, e.value)) ||
        gap.unappliedStarts.any(
          (s) => (s.$1 ?? keyVersion) >= keyVersion && missing(s.$2, s.$3),
        ) ||
        gap.unapplied.any(
          (r) =>
              r.$1 >= keyVersion &&
              r.$2 >= channelEpoch &&
              r != (keyVersion, channelEpoch),
        );
  }

  /// SYNC-12.2-c: the messages read since [watchForGap] hold some of a later
  /// key version whose key is not held: they could not be checked, so the
  /// state may not be the last one.
  bool get newerKeyMissing => _gap?.newerKeyMissing ?? false;

  void stopSkippingCheckpoints() => _sql.setLocal('skip_checkpoints', null);

  /// SYNC-12.6-e: forgets every local fact that holds message ids of the
  /// channel the profile was bound to (a new epoch numbers anew).
  void forgetChannelPositions() => _tx(() {
    _gap = null;
    for (final t in channelPositionTables) {
      _sql.exec('DELETE FROM $t');
    }
    for (final k in const [
      'high_water',
      'hw_record',
      'last_own_msg',
      'rollback_detected',
      'block_stop_msg',
      'skip_block_msg',
      'mismatch_open',
      'mismatch_at',
      'rebuilt_for',
      'reencrypt_progress_msg',
      _versionSeenKey,
      'compact_snapshot',
      'history_start_known',
      'compact_from_s',
      'compaction_done',
      'loaded_snapshot',
      'bad_snapshots',
      'own_snapshots',
      'integrity_cursor',
      'last_checkpoint_ok',
      'skip_checkpoints',
      // SYNC-7.3-c: a repack job carries the check of SYNC-7.3-e made on a
      // document of the old channel (and the id of that document's object);
      // recorded after the move it would let «Освободить место» delete an
      // original whose copy in the new channel nobody read (rule 17).
      'container_repack_jobs',
      'container_rotation_tries',
      'container_holds',
      'compact_containers_left',
    ]) {
      _sql.setLocal(k, null);
    }
  });

  // ============================================================ optimistic

  /// Runs [read] on the confirmed state with own pending operations applied
  /// on top (section 5.1, "optimistic"), then discards them. [nowSeconds]
  /// stands in for message dates (display only; never stored).
  T optimistic<T>(T Function(Sql sql) read, {required int nowSeconds}) {
    _db.execute('SAVEPOINT optimistic');
    try {
      var msg = appliedUpto;
      final rules = rulesFor(rulesVersion, _sql, _crypto);
      // Own pending operations are shown as if in one record (a pending
      // `container.repack` follows the `object.add` of its new container).
      final added = <String>{}, repeated = <String>{};
      final families = _families(queued: true);
      for (final r in _sql.select(
        'SELECT op, node FROM pending_ops ORDER BY local_id',
      )) {
        final op = Op.fromCbor(cborDecode(r['op']! as Uint8List)) as KnownOp;
        try {
          rules.apply(
            _resolved(op, r['node'] as Uint8List?, families, const {}),
            ApplyContext(
              msgId: ++msg,
              date: nowSeconds,
              dev: _deviceId,
              sealedKeyVersion: keyVersion,
              addedInRecord: added,
              repeatedInRecord: repeated,
            ),
          );
        } on StopApply {
          // An own op this rules version cannot show: ignored in the view.
        }
      }
      return read(_sql);
    } finally {
      _db.execute('ROLLBACK TO optimistic');
      _db.execute('RELEASE optimistic');
    }
  }

  /// [optimistic] for a question about nodes asked once per upload: the
  /// queue is replayed only when an operation on a node waits in it
  /// ([folders]: other than new files and links). A long run queues
  /// thousands of operations that say nothing about it.
  T optimisticNodes<T>(
    T Function(Sql sql) read, {
    required int nowSeconds,
    bool folders = false,
  }) {
    String has(String s) => "instr(op, CAST('$s' AS BLOB)) > 0";
    // A name may hold any text, so a new file or link is told by how its
    // operation begins: a map of 7 fields (a new folder has 6), `t` first.
    final waits = _sql.exists(
      'SELECT 1 FROM pending_ops WHERE (${has('node.')} OR '
      '${has('conflict.')})'
      "${folders ? " AND substr(op, 1, 15) <> X'A761746B6E6F64652E637265617465'" : ''}",
    );
    return waits ? optimistic(read, nowSeconds: nowSeconds) : read(_sql);
  }

  // ====================================================== sender decisions

  /// SYNC-6.6-a: an own checkpoint when 1000 operations passed without one.
  KnownOp? checkpointIfDue() {
    final n = (_sql.local('ops_since_checkpoint') as int?) ?? 0;
    if (n < checkpointEvery) return null;
    return makeCheckpoint();
  }

  KnownOp makeCheckpoint() => KnownOp('checkpoint', {
    'upto_msg': appliedUpto,
    'rules_version': rulesVersion,
    'state_hash': stateHash(),
  });

  /// Section 5.8: `rules.upgrade` once every active device knows a newer
  /// version this code supports.
  KnownOp? rulesUpgradeIfDue() {
    final current = rulesVersion;
    final active = _sql.select(
      'SELECT rules_max FROM devices WHERE retired = 0',
    );
    if (active.isEmpty) return null;
    var common = maxRulesVersion;
    for (final r in active) {
      final m = (r['rules_max'] as int?) ?? 1;
      if (m < common) common = m;
    }
    if (common <= current || !supportedRulesVersions.contains(common)) {
      return null;
    }
    return KnownOp('rules.upgrade', {'rules_version': common});
  }

  // ================================================================ utils

  /// Runs [body] atomically (a savepoint; nests).
  void transaction(void Function() body) => _tx(body);

  void _tx(void Function() body) {
    _db.execute('SAVEPOINT tx');
    try {
      body();
      _db.execute('RELEASE tx');
    } catch (_) {
      _db.execute('ROLLBACK TO tx');
      _db.execute('RELEASE tx');
      rethrow;
    }
  }

  void dispose() => _sql.dispose();
}

/// SYNC-10-e: what marks the registration groups queued by an adoption or a
/// recovery by captions. They are not the writer's: at sealing the
/// `node.create` of a file that is known by then is dropped, and for an
/// orphan ([msgId]) the decision about its files is made again.
final class Adoption {
  Adoption({
    this.msgId,
    required this.date,
    this.paths = const {},
    this.twins = const {},
    this.truncated = const {},
    this.hidden = const {},
  });

  /// Message of the orphan container; null for a recovery by captions and
  /// for stand-alone files.
  final int? msgId;

  /// Date of the message of the container.
  final int date;

  /// Path of each entry (hex of the object), as in the directory.
  final Map<String, String?> paths;

  /// Entries of the directory (hex) with the content of another one.
  final Set<String> twins;

  /// SYNC-10-f: the files (hex) whose path was cut (`pt`), and those with
  /// `hd`.
  final Set<String> truncated, hidden;

  /// For the group [record].
  Uint8List toCbor(List<KnownOp> record) => cborEncode([
    msgId,
    date,
    [
      for (final op in record)
        if (op.type == 'node.create')
          if (op.id('object_id') case final id)
            [
              id,
              paths[hexOf(id)],
              truncated.contains(hexOf(id)),
              hidden.contains(hexOf(id)),
            ],
    ],
    [for (final t in twins) hexDecode(t)],
  ]);

  static Adoption? fromCbor(Uint8List? b) {
    if (b == null) return null;
    final [msgId, date, paths, twins] = cborDecode(b)! as List;
    Set<String> marked(int i) => {
      for (final p in (paths as List).cast<List<Object?>>())
        if (p.elementAtOrNull(i) == true) hexOf(p[0]! as Uint8List),
    };
    return Adoption(
      msgId: msgId as int?,
      date: date! as int,
      paths: {
        for (final p in paths as List)
          hexOf((p as List)[0] as Uint8List): p[1] as String?,
      },
      twins: {for (final t in twins as List) hexOf(t as Uint8List)},
      truncated: marked(2),
      hidden: marked(3),
    );
  }

  /// Whether the file [object] must not come back any more. [cids]: the
  /// content of the files of the group.
  bool staysOut(
    SyncEngine engine,
    Uint8List object,
    Map<String, Uint8List?> cids,
  ) =>
      msgId != null &&
      entryStaysOut(
            engine,
            cid: cids[hexOf(object)],
            path: paths[hexOf(object)],
            msgId: msgId!,
            date: date,
            twins: twins,
          ) ==
          true;
}

/// Running size of a record being filled ([SyncEngine.fitsOneRecord]).
final class RecordCost {
  int ops = 0, items = 0, bytes = 0;

  void add(KnownOp op) {
    final c = op.toCbor();
    ops++;
    items += cborItemCount(c);
    bytes += cborEncode(c).length;
  }

  void addAll(Iterable<KnownOp> ops) => ops.forEach(add);

  RecordCost copy() => RecordCost()
    ..ops = ops
    ..items = items
    ..bytes = bytes;

  bool get fits =>
      ops <= maxOpsPerRecord &&
      items <= maxItemsPerRecord &&
      bytes <= maxOpBytesPerRecord;
}
