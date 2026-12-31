/// Records of dates in a mirror (INDEX_SYNC_SPEC.md 12.2, SYNC-12.2-d): the
/// original ids and dates of the copied messages, kept apart from the map, so
/// a restore without the map need not guess them. A `μd1:` text sealed with
/// IK (CRYPTO-9-c), written before the block it tells about.
library;

import 'dart:convert';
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
({int keyVersion, int epoch, List<DatesRow> rows})? openMirrorDates({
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
        v['mirror'] is! Uint8List) {
      return null;
    }
    final epoch = v['epoch'], e = v['e'];
    if (epoch is! int || epoch < 0 || e is! List) return null;
    final rows = <DatesRow>[];
    for (final r in e) {
      if (r is! List || r.length != 4) return null;
      final [id, date, code, mark] = r;
      final kind = code is int ? MirrorKind.of(code) : null;
      if (id is! int || id < 1 || date is! int || date < 0 || kind == null) {
        return null;
      }
      if (mark is! Uint8List || mark.length != 8) return null;
      rows.add((id: id, date: date, kind: kind, mark: hexOf(mark)));
    }
    return (keyVersion: h.keyVersion, epoch: epoch, rows: rows);
  } on MnemosCryptoException {
    return null;
  }
}

/// The rows of every readable record of a mirror that count.
final class MirrorDates {
  MirrorDates._(this.epoch, this._rows);

  final int epoch;

  /// By kind and mark: the key version of the records, and the rows by id.
  final Map<(MirrorKind, String), (int, Map<int, DatesRow>)> _rows;

  /// Null when [texts] hold no readable record.
  static MirrorDates? read(
    CryptoPrimitives crypto,
    KeyRing keys,
    Iterable<String> texts,
  ) {
    final records = [
      for (final t in texts)
        ?openMirrorDates(crypto: crypto, keys: keys, text: t),
    ];
    if (records.isEmpty) return null;
    // The newest key first: whoever holds only an old one cannot put an
    // epoch of their own in place of the real one.
    final epoch = records
        .reduce(
          (a, b) =>
              (b.keyVersion, b.epoch).beats((a.keyVersion, a.epoch)) ? b : a,
        )
        .epoch;
    final rows = <(MirrorKind, String), (int, Map<int, DatesRow>)>{};
    for (final r in records) {
      if (r.epoch != epoch) continue;
      for (final row in r.rows) {
        final key = (row.kind, row.mark);
        final had = rows[key];
        if (had == null || had.$1 < r.keyVersion) {
          rows[key] = (r.keyVersion, {row.id: row});
        } else if (had.$1 == r.keyVersion) {
          had.$2[row.id] = row;
        }
      }
    }
    return MirrorDates._(epoch, rows);
  }

  /// Rows of the message whose copies are known by [mark], ascending by id;
  /// none if they were sealed with a key older than [minKeyVersion].
  List<DatesRow> of(MirrorKind kind, String mark, {int minKeyVersion = 1}) {
    final r = _rows[(kind, mark)];
    if (r == null || r.$1 < minKeyVersion) return const [];
    return r.$2.values.toList()..sort((a, b) => a.id.compareTo(b.id));
  }

  /// Original ids of the journal records listed under none of [marks].
  List<int> journalWithout(Set<String> marks) => [
    for (final MapEntry(:key, :value) in _rows.entries)
      if (key.$1 == MirrorKind.journal && !marks.contains(key.$2))
        ...value.$2.keys,
  ];
}

extension on (int, int) {
  bool beats((int, int) o) => $1 > o.$1 || $1 == o.$1 && $2 > o.$2;
}
