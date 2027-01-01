/// Records of dates in a mirror (INDEX_SYNC_SPEC.md 12.2, SYNC-12.2-d): the
/// original ids and dates of the copied messages, kept apart from the map, so
/// a restore without the map need not guess them. A `μd1:` text sealed with
/// IK (CRYPTO-9-c), written before the block it tells about.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../crypto/envelope.dart';
import '../crypto/errors.dart';
import '../crypto/key_hierarchy.dart';
import '../crypto/primitives.dart';
import '../format/cbor.dart';
import 'mirror_map.dart';

const mirrorDatesPrefix = 'μd1:';

/// One copied message: its original id and date, and how its copy is known.
typedef DatesRow = ({int id, int date, MirrorKind kind, String mark});

typedef MirrorDatesRecord = ({int keyVersion, int epoch, List<DatesRow> rows});

/// What a row and the copy of its message have in common: the text, or the
/// name of a document (hex).
String mirrorMark(CryptoPrimitives crypto, String? text, String? fileName) =>
    hexOf(
      Uint8List.sublistView(
        crypto.blake2b(utf8.encode(text ?? fileName ?? '')),
        0,
        8,
      ),
    );

/// Where a disk keeps the record [text] (SYNC-12.3-a).
String mirrorDatesPath(CryptoPrimitives crypto, String text) {
  final hash = crypto.blake2b(utf8.encode(text));
  return 'meta/dates/${hexOf(hash.sublist(0, 16))}.txt';
}

Uint8List _ad(int keyVersion) => concatBytes([label('mdat'), u32(keyVersion)]);

/// Seals the record for a block of up to [StorageChannel.batch] messages.
String sealMirrorDates({
  required CryptoPrimitives crypto,
  required KeyRing keys,
  required Uint8List mirrorId,
  required int epoch,
  required List<DatesRow> rows,
  Uint8List? nonce,
}) {
  final kv = keys.currentVersion;
  return envelopeToText(
    mirrorDatesPrefix,
    sealEnvelope(
      crypto: crypto,
      key: keys.indexKey(kv),
      keyVersion: kv,
      plaintext: padJournalPayload(
        cborEncode({
          'v': 1,
          'mirror': mirrorId,
          'epoch': epoch,
          'e': [
            for (final r in rows)
              [r.id, r.date, r.kind.code, hexDecode(r.mark)],
          ],
        }),
      ),
      ad: _ad(kv),
      nonce: nonce,
    ),
  );
}

/// Opens a record; null for anything damaged, foreign or not understood: it
/// counts as absent.
MirrorDatesRecord? openMirrorDates({
  required CryptoPrimitives crypto,
  required KeyRing keys,
  required String text,
}) {
  if (text.length > EnvelopeFormat.textMaxChars) return null;
  try {
    final h = EnvelopeHeader.parse(envelopeFromText(mirrorDatesPrefix, text));
    if (!keys.hasVersion(h.keyVersion)) return null;
    final v = cborDecode(
      unpadJournalPayload(
        crypto.aeadDecrypt(
          key: keys.indexKey(h.keyVersion),
          nonce: h.nonce,
          ciphertext: h.ciphertext,
          ad: _ad(h.keyVersion),
        ),
      ),
    );
    if (v is! Map ||
        v.length != 4 ||
        v['v'] != 1 ||
        v['mirror'] is! Uint8List ||
        (v['mirror'] as Uint8List).length != 16) {
      return null;
    }
    final epoch = v['epoch'], e = v['e'];
    if (epoch is! int || epoch < 0 || e is! List) return null;
    if (e.isEmpty || e.length > StorageChannel.batch) return null;
    final rows = <DatesRow>[];
    for (final r in e) {
      if (r is! List || r.length != 4) return null;
      final [id, date, code, mark] = r;
      final kind = code is int ? MirrorKind.of(code) : null;
      if (id is! int || id < 1 || date is! int || date < 0 || kind == null) {
        return null;
      }
      if (mark is! Uint8List || mark.length != 8) return null;
      if (rows.isNotEmpty && id <= rows.last.id) return null;
      rows.add((id: id, date: date, kind: kind, mark: hexOf(mark)));
    }
    return (keyVersion: h.keyVersion, epoch: epoch, rows: rows);
  } on MnemosCryptoException {
    return null;
  }
}

/// The rows of the readable records of a mirror that count, and the copies
/// they belong to (SYNC-12.2-d, «Чтение»).
final class MirrorDates {
  MirrorDates._(this.epoch, this._rows, this._byCopy);

  final int epoch;

  /// The texts every original id of a journal record was given.
  final Map<int, Set<String>> _rows;
  final Map<Object, DatesRow> _byCopy;

  /// Matches the rows to [copies], given in copy order with the records of
  /// dates among them. Null without a readable record.
  static MirrorDates? read(
    CryptoPrimitives crypto,
    KeyRing keys,
    List<DatedCopy> copies,
  ) {
    final opened = <Object, MirrorDatesRecord>{
      for (final c in copies)
        if (c.dates case final text?)
          c.loc: ?openMirrorDates(crypto: crypto, keys: keys, text: text),
    };
    if (opened.isEmpty) return null;
    // The newest key first: whoever holds only an old one cannot put an
    // epoch of their own in place of the real one.
    final epoch = opened.values
        .reduce(
          (a, b) =>
              (b.keyVersion, b.epoch).beats((a.keyVersion, a.epoch)) ? b : a,
        )
        .epoch;
    opened.removeWhere((_, r) => r.epoch != epoch);
    // In a channel the order is the server's: an older key after a newer one
    // is not the mirror writing.
    var newest = 0;
    opened.removeWhere((loc, r) {
      if (loc is! int) return false;
      if (r.keyVersion < newest) return true;
      newest = r.keyVersion;
      return false;
    });

    return MirrorDates._(
      epoch,
      _journalOf(opened.values),
      copies.any((c) => c.loc is int)
          ? _inChannel(copies, opened)
          : _onDisk(copies, opened.values),
    );
  }

  static Map<int, Set<String>> _journalOf(Iterable<MirrorDatesRecord> opened) {
    final out = <int, Set<String>>{};
    for (final r in opened) {
      for (final row in r.rows) {
        if (row.kind == MirrorKind.journal) (out[row.id] ??= {}).add(row.mark);
      }
    }
    return out;
  }

  /// The original id is in the name; a part has one copy per name.
  static Map<Object, DatesRow> _onDisk(
    List<DatedCopy> copies,
    Iterable<MirrorDatesRecord> opened,
  ) {
    // One row per id, of the newest key; null where such rows differ.
    final rows = <int, (int, DatesRow?)>{};
    for (final r in opened) {
      for (final row in r.rows) {
        final had = rows[row.id];
        if (had == null || had.$1 < r.keyVersion) {
          rows[row.id] = (r.keyVersion, row);
        } else if (had.$1 == r.keyVersion && had.$2 != row) {
          rows[row.id] = (r.keyVersion, null);
        }
      }
    }
    final parts = <String, DatesRow>{};
    for (final (_, row) in rows.values) {
      if (row == null || row.kind != MirrorKind.part) continue;
      final had = parts[row.mark];
      if (had == null || row.id < had.id) parts[row.mark] = row;
    }
    final out = <Object, DatesRow>{};
    for (final c in copies) {
      if (c.dates != null) continue;
      final (kv, row) = c.kind == MirrorKind.part
          ? (c.keyVersion, parts[c.mark])
          : rows[c.origMsg] ?? (0, null);
      if (row != null &&
          row.kind == c.kind &&
          row.mark == c.mark &&
          kv >= c.keyVersion) {
        out[c.loc] = row;
      }
    }
    return out;
  }

  /// A record lies before its copies: the nearest one that names the copy.
  static Map<Object, DatesRow> _inChannel(
    List<DatedCopy> copies,
    Map<Object, MirrorDatesRecord> opened,
  ) {
    final nearest = <(MirrorKind, String), _Named>{};
    final all = <_Named>[];
    final of = <DatedCopy, (_Named, int)>{};
    for (final c in copies) {
      if (c.dates == null) {
        final n = nearest[(c.kind, c.mark)];
        if (n == null || n.keyVersion < c.keyVersion) continue;
        of[c] = (n, n.copies.length);
        n.copies.add(c);
        continue;
      }
      final r = opened[c.loc];
      if (r == null) continue;
      final here = <(MirrorKind, String), _Named>{};
      for (final row in r.rows) {
        final key = (row.kind, row.mark);
        (here[key] ??= _Named(r.keyVersion, nearest[key])).rows.add(row);
      }
      nearest.addAll(here);
      all.addAll(here.values);
    }

    final owner = <int, (DatedCopy, int)>{};
    for (final n in all) {
      if (n.before case final before?) {
        n.earlier.addAll(before.earlier);
        if (!before.clear) n.earlier.addAll(before.ids);
        n.earlier.removeAll(n.ids);
      }
      if (!n.clear) continue;
      for (final (i, c) in n.copies.indexed) {
        final id = n.rowOf(i).id;
        final had = owner[id];
        if (had == null || had.$2 < n.keyVersion && !had.$1.sameAs(c)) {
          owner[id] = (c, n.keyVersion);
        }
      }
    }
    final out = <Object, DatesRow>{};
    final last = <(MirrorKind, String), int>{};
    for (final c in copies) {
      final (n, i) = of[c] ?? (null, 0);
      if (n == null || !n.clear) continue;
      final row = n.rowOf(i);
      // Copies of one text go in the order of their ids.
      final key = (c.kind, c.mark);
      if (!identical(owner[row.id]!.$1, c) || row.id < (last[key] ?? 0)) {
        continue;
      }
      last[key] = row.id;
      out[c.loc] = row;
    }
    // The same message once more: every id it may have is taken.
    final taken = {for (final r in out.values) (r.kind, r.mark, r.id)};
    for (final MapEntry(key: c, value: (n, i)) in of.entries) {
      c.repeated =
          !out.containsKey(c.loc) &&
          {
            ...n.clear ? {n.rowOf(i).id} : n.ids,
            ...n.earlier,
          }.every((id) => taken.contains((c.kind, c.mark, id)));
    }
    return out;
  }

  /// The row of the copy at [loc]; null if its date is not known.
  DatesRow? of(Object loc) => _byCopy[loc];

  /// Original ids of the journal records no copy got. [undated]: how many
  /// copies of each text have no row: they take its latest ids, for the
  /// mirror itself removes only the earliest ones (SYNC-12.1-b).
  List<int> journalWithout(Map<String, int> undated) {
    final got = {for (final r in _byCopy.values) r.id};
    final left = <String, List<int>>{};
    for (final MapEntry(key: id, value: marks) in _rows.entries) {
      if (!got.contains(id)) (left[marks.first] ??= []).add(id);
    }
    return [
      for (final MapEntry(:key, :value) in left.entries)
        ...(value..sort()).take(max(0, value.length - (undated[key] ?? 0))),
    ];
  }

  /// Original ids of all journal records named.
  Iterable<int> get journalIds => _rows.keys;
}

/// A copy as [MirrorDates.read] sees it.
final class DatedCopy {
  DatedCopy({
    required this.loc,
    required this.kind,
    required this.mark,
    this.dates,
    this.origMsg,
    this.keyVersion = 1,
  });

  final Object loc;
  final MirrorKind kind;
  final String mark;

  /// The text, if it is a record of dates.
  final String? dates;

  /// Original id, where the name tells it (a disk).
  final int? origMsg;

  /// Of a journal record: no older key may date it.
  final int keyVersion;

  /// An earlier copy is the same message.
  bool repeated = false;

  bool sameAs(DatedCopy o) => kind == o.kind && mark == o.mark;
}

/// The rows of one record that name one text, and the copies after it.
final class _Named {
  _Named(this.keyVersion, this.before);
  final int keyVersion;

  /// The record before it that names the text.
  final _Named? before;
  final List<DatesRow> rows = [];
  final List<DatedCopy> copies = [];

  /// Ids that records before it gave the text and no copy took.
  final Set<int> earlier = {};

  Set<int> get ids => {for (final row in rows) row.id};

  /// Whether the copies go to the rows one by one. Not when some are missing
  /// (which?), or when two devices led the mirror at once.
  bool get clear => earlier.isEmpty && copies.length >= rows.length;

  DatesRow rowOf(int copy) => rows[min(copy, rows.length - 1)];
}

extension on (int, int) {
  bool beats((int, int) o) => $1 > o.$1 || $1 == o.$1 && $2 > o.$2;
}
