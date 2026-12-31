/// Reading a mirror back (INDEX_SYNC_SPEC.md 12.2, 12.6 step 1): the map
/// batches are opened with the master key, and the copies are shown as a
/// read-only [StorageChannel] with the ORIGINAL message ids and dates, so
/// the ordinary connection of a new device (6.4) — snapshots, journal,
/// checkpoints — works on it unchanged.
library;

import 'dart:typed_data';

import '../backend/channel_errors.dart' show ChannelNotFound;
import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../crypto/envelope.dart' show EnvelopeFormat;
import '../crypto/key_hierarchy.dart';
import '../crypto/keys_selection.dart';
import '../crypto/primitives.dart';
import '../crypto/errors.dart';
import '../crypto/keys_file.dart';
import '../crypto/recovery_key.dart';
import '../host/storage_setup.dart' show OpenedStorage, keysFileName;
import 'mirror_map.dart';
import 'mirror_store.dart';

/// One message of the mirror as the view shows it.
final class MirrorViewEntry {
  MirrorViewEntry({
    required this.id,
    required this.date,
    required this.kind,
    required this.loc,
    this.copy,
  });

  /// Original message id (or its stand-in on the emergency path).
  final int id;
  final int date;
  final MirrorKind kind;
  final Object loc;

  /// Null when the mirror does not hold it: removed by the mirror itself,
  /// or lost (SYNC-12.2-c).
  final MirrorCopy? copy;
}

/// What was read from a mirror.
final class MirrorContents {
  MirrorContents(this.entries, {required this.emergency, this.batches = 0});

  /// Ascending by id, only messages that were copied.
  final List<MirrorViewEntry> entries;

  /// The map was damaged: rebuilt from the copies (SYNC-12.2-b).
  final bool emergency;
  final int batches;
}

/// Copies of `keys.bin` in the mirror (to open it before any map).
Future<List<KeysCandidate>> mirrorKeysCandidates(MirrorStore store) async {
  final out = <KeysCandidate>[];
  var n = 0;
  for (final c in await store.enumerate()) {
    if (c.fileName != keysFileName) continue;
    out.add(
      KeysCandidate(
        bytes: await store.bytes(c.loc),
        messageId: c.origMsg ?? c.date ?? ++n,
        pinned: false,
      ),
    );
  }
  return out;
}

/// Opens the storage kept in [store] with the [password] or the
/// [recoveryKey] (12.6 step 1): the main `keys.bin` among the copies
/// (CRYPTO-4.3-c). Returns the storage and the bytes of that `keys.bin`
/// (published again in the new channel). Throws [StateError] when the
/// mirror holds no readable `keys.bin`, [WrongPasswordException] for a
/// wrong password.
Future<(OpenedStorage, Uint8List)> openMirrorStorage({
  required CryptoPrimitives crypto,
  required MirrorStore store,
  Uint8List? password,
  RecoveryKey? recoveryKey,
  KeysService? keysService,
}) async {
  if ((password == null) == (recoveryKey == null)) {
    throw ArgumentError('either a password or a recovery key');
  }
  final candidates = await mirrorKeysCandidates(store);
  Uint8List? storageId;
  for (final c in candidates.reversed) {
    try {
      storageId = KeysFile.parse(c.bytes).storageId;
      break;
    } on MnemosCryptoException {
      continue;
    }
  }
  if (storageId == null) throw StateError('no readable keys.bin in the mirror');
  final main = chooseMainKeys(candidates, storageId)!;
  final ks = keysService ?? KeysService(crypto);
  final ring = password != null
      ? ks.openWithPassword(main.$2, password)
      : ks.openWithRecoveryKey(main.$2, recoveryKey!);
  return (
    OpenedStorage(storageId, ring, keysFileHash(crypto, main.$1.bytes)),
    main.$1.bytes,
  );
}

/// Opens the map of [store] (SYNC-12.2-a); falls back to the emergency map
/// (SYNC-12.2-b) when no batch opens, a batch number is missing, or the
/// mirror holds a journal record later than the map (SYNC-12.2-c).
/// [mirrorId] picks one mirror if the store holds batches of several.
/// [lastKnownDate] (seconds) is the floor of dates the emergency map gives
/// copies without one (files on disk): the restore time, as the user's
/// device knows it.
Future<MirrorContents> readMirror({
  required CryptoPrimitives crypto,
  required KeyRing keys,
  required MirrorStore store,
  Uint8List? mirrorId,
  int lastKnownDate = 0,
}) async {
  final byObject =
      <String, List<(String, String, Future<Uint8List> Function())>>{};
  for (final p in await store.mapParts()) {
    final name = parsePartFileName(p.$1);
    if (name == null) continue;
    byObject.putIfAbsent(name.$1, () => []).add(p);
  }
  // A crash between writing a batch and moving the position leaves two
  // batches with the same number (the second covers more): all are kept
  // and merged, the longer last.
  final batches = <int, List<MirrorMapBatch>>{};
  for (final parts in byObject.values) {
    final b = await openMapObject(crypto: crypto, keys: keys, parts: parts);
    if (b == null) continue;
    if (mirrorId != null && !bytesEqual(b.mirrorId, mirrorId)) continue;
    batches.putIfAbsent(b.n, () => []).add(b);
  }
  // Read once, after the map: from here on a copy is known to be there or
  // not, and one that cannot be reached is an error (SYNC-12.2-c).
  final copies = await store.enumerate();
  final complete =
      batches.isNotEmpty &&
      List.generate(batches.length, (i) => i).every(batches.containsKey);
  final all = [for (final l in batches.values) ...l];
  final sameMirror = all.every(
    (b) => bytesEqual(b.mirrorId, all.first.mirrorId),
  );
  if (!complete || !sameMirror) return _emergency(copies, lastKnownDate);

  final merged = <int, MirrorEntry>{};
  for (var n = 0; n < batches.length; n++) {
    final same = batches[n]!
      ..sort((a, b) => a.entries.length.compareTo(b.entries.length));
    for (final b in same) {
      for (final e in b.entries) {
        merged[e.origMsg] = e;
      }
    }
  }
  final ids = merged.keys.toList()..sort();
  var lastLoc = 0;
  for (final e in merged.values) {
    if (e.loc case final int loc when loc > lastLoc) lastLoc = loc;
  }
  // The last batch is lost, or was never written (SYNC-12.2-c).
  if (copies.any(
    (c) =>
        (c.text?.startsWith(EnvelopeFormat.journalPrefix) ?? false) &&
        (c.origMsg == null
            ? (c.loc as int) > lastLoc
            : ids.isEmpty || c.origMsg! > ids.last),
  )) {
    return _emergency(copies, lastKnownDate);
  }
  final byLoc = {for (final c in copies) c.loc: c};
  return MirrorContents(
    [
      for (final id in ids)
        if (merged[id]!.loc case final Object loc)
          MirrorViewEntry(
            id: id,
            date: merged[id]!.origDate,
            kind: merged[id]!.kind,
            loc: loc,
            copy: byLoc[loc],
          ),
    ],
    emergency: false,
    batches: batches.length,
  );
}

/// SYNC-12.2-b: every copy in copy order; original ids where the store
/// keeps them (disk journal and service files), else the copy's own id;
/// dates of the copies, never decreasing and not below [lastKnownDate].
MirrorContents _emergency(List<MirrorCopy> copies, int lastKnownDate) {
  // Its keys.bin was read a moment ago: the disk went away.
  if (copies.isEmpty) throw StateError('nothing in the mirror');
  final out = <MirrorViewEntry>[];
  final used = <int>{};
  var maxId = 0;
  for (final c in copies) {
    final id = c.origMsg ?? (c.loc is int ? c.loc as int : null);
    if (id != null && id > maxId) maxId = id;
  }
  var nextFree = maxId;
  var lastDate = lastKnownDate;
  for (final c in copies) {
    var id = c.origMsg ?? (c.loc is int ? c.loc as int : null);
    if (id == null || used.contains(id)) id = ++nextFree;
    used.add(id);
    final d = c.date ?? lastDate;
    final date = d < lastDate ? lastDate : d;
    lastDate = date;
    final text = c.text;
    out.add(
      MirrorViewEntry(
        id: id,
        date: date,
        kind: text != null
            ? (text.startsWith(EnvelopeFormat.journalPrefix)
                  ? MirrorKind.journal
                  : MirrorKind.service)
            : (parsePartFileName(c.fileName) != null
                  ? MirrorKind.part
                  : MirrorKind.service),
        loc: c.loc,
        copy: c,
      ),
    );
  }
  out.sort((a, b) => a.id.compareTo(b.id));
  return MirrorContents(out, emergency: true);
}

/// The mirror as a read-only channel with original ids and dates.
final class MirrorView implements StorageChannel {
  MirrorView(this.store, this.contents) {
    for (var i = 0; i < contents.entries.length; i++) {
      _index[contents.entries[i].id] = i;
    }
  }

  final MirrorStore store;
  final MirrorContents contents;
  final Map<int, int> _index = {};

  /// The copies of parts by object and number.
  late final Map<String, MirrorCopy> _parts = {
    for (final e in entries)
      if (e.kind == MirrorKind.part)
        if (e.copy case final c?)
          if (parsePartFileName(c.fileName) case final name?)
            '${name.$1}.${name.$2}': c,
  };

  List<MirrorViewEntry> get entries => contents.entries;

  /// Journal records after [afterId] that the map lists and the mirror no
  /// longer holds (SYNC-12.2-c).
  bool lostJournal(int afterId) => entries.any(
    (e) => e.kind == MirrorKind.journal && e.copy == null && e.id > afterId,
  );

  ChannelEntry? _entry(MirrorViewEntry e) {
    final c = e.copy;
    if (c == null) return null;
    return ChannelEntry(
      id: e.id,
      date: e.date,
      text: c.text,
      fileName: c.fileName,
      caption: c.caption,
    );
  }

  /// The copy of part [index] of object [objectHex] (the pair is what the
  /// restore translates, SYNC-12.6-b).
  MirrorCopy? partCopy(String objectHex, int index) =>
      _parts['$objectHex.$index'];

  @override
  Future<List<ChannelEntry>> history({
    int afterId = 0,
    int limit = StorageChannel.batch,
  }) async {
    final out = <ChannelEntry>[];
    for (final e in entries) {
      if (e.id <= afterId) continue;
      final c = _entry(e);
      if (c != null) out.add(c);
      if (out.length >= limit) break;
    }
    return out;
  }

  @override
  Future<List<ChannelEntry?>> getMessages(List<int> ids) async => [
    for (final id in ids)
      if (_index[id] case final int i) _entry(entries[i]) else null,
  ];

  @override
  /// A mirror is not the server of the channel: a check that must read
  /// from the server (SYNC-7.3-e) never passes through it.
  Future<void> forgetLocalCopy(int msgId) =>
      throw UnsupportedError('the mirror is read-only');

  @override
  Future<Uint8List> downloadDocument(int msgId) {
    final i = _index[msgId];
    if (i == null) throw StateError('no such message in the mirror');
    return store.bytes(entries[i].loc);
  }

  /// Bytes of part [index] of object [objectHex], wherever its copy lies
  /// (journal blocks on the emergency path, where ids are stand-ins).
  Future<Uint8List> partBytes(String objectHex, int index) async {
    final loc = partCopy(objectHex, index)?.loc;
    // Like a part gone from the channel: the journal stops on it
    // (SYNC-4.4-b) instead of failing the restore.
    if (loc == null) throw const ChannelNotFound('part not in the mirror');
    return store.bytes(loc);
  }

  /// Nothing is pinned in a mirror.
  @override
  Future<List<int>> pinnedMessages() async => const [];

  @override
  Future<int> sendDocument(String n, Uint8List b, {String? caption}) =>
      throw UnsupportedError('a mirror view is read-only');
  @override
  Future<void> editCaption(int msgId, String caption) =>
      throw UnsupportedError('a mirror view is read-only');
  @override
  Future<void> setPinned(int msgId, {required bool pinned}) =>
      throw UnsupportedError('a mirror view is read-only');
  @override
  Future<void> deleteMessages(List<int> ids) =>
      throw UnsupportedError('a mirror view is read-only');
}
