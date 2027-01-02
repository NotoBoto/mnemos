/// Reading a mirror back (INDEX_SYNC_SPEC.md 12.2, 12.6 step 1): the map
/// batches are opened with the master key, and the copies are shown as a
/// read-only [StorageChannel] with the ORIGINAL message ids and dates, so
/// the ordinary connection of a new device (6.4) — snapshots, journal,
/// checkpoints — works on it unchanged.
library;

import 'dart:math';
import 'dart:typed_data';

import '../backend/channel_errors.dart' show ChannelNotFound;
import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../crypto/envelope.dart' show journalKeyVersionOf;
import '../crypto/key_hierarchy.dart';
import '../crypto/keys_selection.dart';
import '../crypto/primitives.dart';
import '../crypto/errors.dart';
import '../crypto/keys_file.dart';
import '../crypto/recovery_key.dart';
import '../host/storage_setup.dart' show OpenedStorage, keysFileName;
import '../sync/object_io.dart' show openPartCaption;
import 'mirror_dates.dart';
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
  MirrorContents(
    this.entries, {
    required this.emergency,
    required this.parts,
    this.doubtful = const {},
    this.batches = 0,
    this.lost = const [],
    this.shorter,
    this.undated,
    this.withoutDates,
  });

  /// Ascending by id, only messages that were copied.
  final List<MirrorViewEntry> entries;

  /// The map was damaged: rebuilt from the copies (SYNC-12.2-b).
  final bool emergency;

  /// The copy of each part, by object (hex) and number.
  final Map<String, MirrorCopy> parts;
  final int batches;

  /// Locations of copies chosen among several although none has the hash of
  /// its caption (SYNC-12.1-h).
  final Set<Object> doubtful;

  /// Epoch and original id of the journal records that the readable batches
  /// of the map list and the mirror does not hold (SYNC-12.2-c).
  final List<(int epoch, int id)> lost;

  /// The intact map, when the emergency one was built only because that map
  /// is shorter than the mirror (SYNC-12.2-c).
  final MirrorContents? shorter;

  /// SYNC-12.2-d: the texts of the journal copies whose original id and date
  /// are not known; all the others have the real ones. Null if [emergency]
  /// and no date is known.
  final List<String?>? undated;

  /// The emergency map with stand-in dates only, for when one of [undated]
  /// turns out to matter.
  final MirrorContents? withoutDates;

  /// The ids and dates are stand-ins (SYNC-12.2-b).
  bool get approximate => emergency && undated == null;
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
  final doubtful = <Object>{};
  // Read once, after the map: from here on a copy is known to be there or
  // not, and one that cannot be reached is an error (SYNC-12.2-c).
  final listed = await store.enumerate();
  final parts = await _partsOf(crypto, keys, store, listed, doubtful);
  MirrorCopy chosen(MirrorCopy c) => parts[_partKey(c)] ?? c;
  final copies = [
    for (final c in listed)
      if (identical(chosen(c), c)) c,
  ];
  final complete =
      batches.isNotEmpty &&
      List.generate(batches.length, (i) => i).every(batches.containsKey);
  final all = [for (final l in batches.values) ...l];
  final sameMirror = all.every(
    (b) => bytesEqual(b.mirrorId, all.first.mirrorId),
  );
  final byLoc = {for (final c in listed) c.loc: chosen(c)};
  final merged = <int, MirrorEntry>{};
  final journal = <(int, int), Object>{};
  for (final n in batches.keys.toList()..sort()) {
    final same = batches[n]!
      ..sort((a, b) => a.entries.length.compareTo(b.entries.length));
    for (final b in same) {
      for (final e in b.entries) {
        merged[e.origMsg] = e;
        if (e.loc case final loc? when e.kind == MirrorKind.journal) {
          journal[(b.epoch, e.origMsg)] = loc;
        }
      }
    }
  }
  final lost = [
    for (final MapEntry(:key, :value) in journal.entries)
      if (!byLoc.containsKey(value)) key,
  ];
  MirrorContents emergency([MirrorContents? shorter]) => _emergency(
    crypto,
    copies,
    keys,
    lastKnownDate,
    parts: parts,
    doubtful: doubtful,
    lost: lost,
    shorter: shorter,
  );
  if (!complete || !sameMirror) return emergency();
  final ids = merged.keys.toList()..sort();
  // SYNC-12.2-d: the last batch is lost with all it lists.
  final dates = MirrorDates.read(crypto, keys, _dated(crypto, copies));
  final unlisted = [
    if (dates != null && dates.epoch == batches[batches.length - 1]!.last.epoch)
      for (final id in dates.journalIds)
        if (!merged.containsKey(id)) (dates.epoch, id),
  ];
  var lastLoc = 0;
  for (final e in merged.values) {
    if (e.loc case final int loc when loc > lastLoc) lastLoc = loc;
  }
  final intact = MirrorContents(
    [
      for (final id in ids)
        if (merged[id]!.loc case final Object loc)
          MirrorViewEntry(
            id: id,
            date: merged[id]!.origDate,
            kind: merged[id]!.kind,
            loc: byLoc[loc]?.loc ?? loc,
            copy: byLoc[loc],
          ),
    ],
    emergency: false,
    parts: parts,
    doubtful: doubtful,
    batches: batches.length,
    lost: [...lost, ...unlisted],
  );
  // The last batch is lost, or was never written (SYNC-12.2-c).
  final longer = copies.any(
    (c) =>
        c.isJournal &&
        switch ((c.origMsg, c.loc)) {
          (final int id, _) => ids.isEmpty || id > ids.last,
          (_, final int loc) => loc > lastLoc,
          _ => false, // a number no message has
        },
  );
  return longer ? emergency(intact) : intact;
}

/// SYNC-12.2-d: of several copies with the name of one part the first whose
/// caption opens and whose bytes have the hash in it; else the first whose
/// caption opens; the first of all if none does.
Future<Map<String, MirrorCopy>> _partsOf(
  CryptoPrimitives crypto,
  KeyRing keys,
  MirrorStore store,
  List<MirrorCopy> copies,
  Set<Object> doubtful,
) async {
  final named = <String, List<MirrorCopy>>{};
  for (final c in copies) {
    if (_partKey(c) case final key?) (named[key] ??= []).add(c);
  }
  final out = <String, MirrorCopy>{};
  for (final MapEntry(key: name, value: same) in named.entries) {
    if (same.length == 1) {
      out[name] = same.single;
      continue;
    }
    MirrorCopy? opens, good;
    for (final c in same) {
      final caption = openPartCaption(
        crypto: crypto,
        keys: keys,
        entry: ChannelEntry(
          id: 0,
          date: 0,
          fileName: c.fileName,
          caption: c.caption,
        ),
      )?.caption;
      if (caption == null) continue;
      opens ??= c;
      if (await partHasHash(crypto, store.stream(c.loc), caption.partHash)) {
        good = c;
        break;
      }
    }
    out[name] = good ?? opens ?? same.first;
    if (good == null) doubtful.add(out[name]!.loc);
  }
  return out;
}

/// Object (hex) and number of the part [c] is a copy of; null for the rest.
String? _partKey(MirrorCopy c) => c.text != null
    ? null
    : switch (parsePartFileName(c.fileName)) {
        (final hex, final index) => '$hex.$index',
        null => null,
      };

MirrorKind _kindOf(MirrorCopy c) => c.isJournal
    ? MirrorKind.journal
    : _partKey(c) != null
    ? MirrorKind.part
    : MirrorKind.service;

/// SYNC-12.2-b, SYNC-12.2-d: every copy, with the original id and date that
/// [dates] tell; the same with stand-ins only beside it.
MirrorContents _emergency(
  CryptoPrimitives crypto,
  List<MirrorCopy> all,
  KeyRing keys,
  int lastKnownDate, {
  required Map<String, MirrorCopy> parts,
  required Set<Object> doubtful,
  required List<(int, int)> lost,
  MirrorContents? shorter,
}) {
  final copies = [
    for (final c in all)
      if (!c.isDates) c,
  ];
  // Its keys.bin was read a moment ago: the disk went away.
  if (copies.isEmpty) throw StateError('nothing in the mirror');
  final dated = _dated(crypto, all);
  final dates = MirrorDates.read(crypto, keys, dated);
  if (dates == null) {
    final out = _standIns(copies, const {}, lastKnownDate);
    return MirrorContents(
      out,
      emergency: true,
      parts: parts,
      doubtful: doubtful,
      lost: lost,
      shorter: shorter,
    );
  }
  final out = <MirrorViewEntry>[];
  final rest = <MirrorCopy>[];
  final undated = <String, int>{};
  for (final (i, c) in all.indexed) {
    final d = dated[i];
    if (d.dates != null || d.repeated) continue;
    if (dates.of(c.loc) case final row?) {
      out.add(
        MirrorViewEntry(
          id: row.id,
          date: row.date,
          kind: d.kind,
          loc: c.loc,
          copy: c,
        ),
      );
    } else {
      rest.add(c);
      if (c.isJournal) undated.update(d.mark, (n) => n + 1, ifAbsent: () => 1);
    }
  }
  final lostToo = {
    ...lost,
    for (final id in dates.journalWithout(undated)) (dates.epoch, id),
  }.toList();
  out.addAll(
    _standIns(rest, {for (final e in out) e.id: e.date}, lastKnownDate),
  );
  out.sort((a, b) => a.id.compareTo(b.id));
  return MirrorContents(
    out,
    emergency: true,
    parts: parts,
    doubtful: doubtful,
    lost: lostToo,
    shorter: shorter,
    undated: [
      for (final c in rest)
        if (c.isJournal) c.text,
    ],
    withoutDates: MirrorContents(
      _standIns(copies, const {}, lastKnownDate),
      emergency: true,
      parts: parts,
      doubtful: doubtful,
      lost: lostToo,
      shorter: shorter,
    ),
  );
}

List<DatedCopy> _dated(CryptoPrimitives crypto, List<MirrorCopy> all) => [
  for (final c in all)
    DatedCopy(
      loc: c.loc,
      kind: _kindOf(c),
      mark: mirrorMark(crypto, c.text, c.fileName),
      dates: c.isDates ? c.text : null,
      origMsg: c.origMsg,
      keyVersion: c.isJournal ? _keyVersionOf(c.text!) : 1,
    ),
];

/// The version a journal text names; 1 if it names none.
int _keyVersionOf(String text) {
  try {
    return journalKeyVersionOf(text);
  } on MnemosCryptoException {
    return 1;
  }
}

/// [copies] in copy order; original ids where the store keeps them (disk
/// journal and service files), else the copy's own id, else, or if [taken]
/// (id: date), one after all; dates of the copies, never decreasing and not
/// below [lastKnownDate].
List<MirrorViewEntry> _standIns(
  List<MirrorCopy> copies,
  Map<int, int> taken,
  int lastKnownDate,
) {
  final out = <MirrorViewEntry>[];
  final used = {...taken.keys};
  int? own(MirrorCopy c) => switch ((c.origMsg, c.loc)) {
    (final int id, _) => id,
    // Beside original ids that of a copy means nothing.
    (_, final int loc) when taken.isEmpty => loc,
    _ => null,
  };
  var nextFree = used.fold(0, max);
  for (final c in copies) {
    nextFree = max(nextFree, own(c) ?? 0);
  }
  var lastDate = lastKnownDate;
  for (final c in copies) {
    var id = own(c);
    if (id == null || !used.add(id)) used.add(id = ++nextFree);
    lastDate = max(lastDate, c.date ?? 0);
    out.add(
      MirrorViewEntry(
        id: id,
        date: lastDate,
        kind: _kindOf(c),
        loc: c.loc,
        copy: c,
      ),
    );
  }
  out.sort((a, b) => a.id.compareTo(b.id));
  return out;
}

/// The mirror as a read-only channel with original ids and dates.
final class MirrorView implements StorageChannel {
  MirrorView(this.store, this._contents);

  final MirrorStore store;
  MirrorContents _contents;
  MirrorContents get contents => _contents;

  late Map<int, int> _index = _indexOf(entries);
  static Map<int, int> _indexOf(List<MirrorViewEntry> entries) => {
    for (var i = 0; i < entries.length; i++) entries[i].id: i,
  };

  /// SYNC-12.2-c: shows the intact map instead of the emergency one built
  /// because the mirror goes on after it; false if there is none.
  bool useShorterMap() => _use(contents.shorter);

  /// SYNC-12.2-d: a date that matters is not known, so all are stand-ins.
  void useStandInDates() => _use(contents.withoutDates!);

  bool _use(MirrorContents? other) {
    if (other == null) return false;
    _contents = other;
    _index = _indexOf(entries);
    return true;
  }

  List<MirrorViewEntry> get entries => contents.entries;

  /// Whether the map lists a journal record of [epoch] after [afterId] that
  /// the mirror does not hold, or it holds none at all (SYNC-12.2-c).
  bool lostJournal(int epoch, int afterId) =>
      contents.lost.any(
        (e) => e.$2 > afterId && (!contents.emergency || e.$1 == epoch),
      ) ||
      !entries.any((e) => e.kind == MirrorKind.journal);

  /// Texts of the journal copies after [afterId]; all of them where the
  /// original ids are not known.
  Iterable<String?> journalAfter(int afterId) => entries
      .where(
        (e) =>
            e.kind == MirrorKind.journal &&
            e.copy != null &&
            (e.id > afterId || contents.emergency && e.loc is int),
      )
      .map((e) => e.copy!.text);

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

  /// Where the copy of message [id] lies.
  Object? locOf(int id) => switch (_index[id]) {
    final i? => entries[i].loc,
    null => null,
  };

  /// The copy of part [index] of object [objectHex] (the pair is what the
  /// restore translates, SYNC-12.6-b).
  MirrorCopy? partCopy(String objectHex, int index) =>
      contents.parts['$objectHex.$index'];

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
