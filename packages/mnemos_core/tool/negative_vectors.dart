/// Negative test vectors (CRYPTO_SPEC.md section 13, remark V4 of the
/// independent reader): input → expected refusal. The core
/// (`test/negative_vectors_test.dart`) and the web page (vitest) run the
/// same file, so a difference in what is refused breaks CI of both.
///
/// Outcomes:
/// - `reject`: a format violation;
/// - `needs_newer`: a newer format (other versions of a format or of a
///   container directory);
/// - `wrong_key`: `key_commit` does not match (CRYPTO-5.3-a);
/// - `unauthentic`: a journal record is skipped (CRYPTO-6, SYNC-4.2);
/// - `not_understood`: apply stops, read-only (SYNC-4.2-u);
/// - `accepted`: a control (ids `ok-…`), the unchanged input of a kind, so
///   that a refusal is known to come from the change, not from the setup.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart' show Deflate, getCrc32;

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart';

String _hex(List<int> b) => hexOf(b);

Uint8List _cat(List<List<int>> parts) =>
    Uint8List.fromList([for (final p in parts) ...p]);

Uint8List _u32(int v) => (ByteData(4)..setUint32(0, v)).buffer.asUint8List();

Uint8List _pattern(int length, int seed) => Uint8List.fromList([
  for (var i = 0; i < length; i++) (i * 7 + seed) & 0xff,
]);

/// Builds `negative.json`.
Future<Map<String, Object?>> negativeVectors(SodiumSumo sodium) async {
  final c = CryptoPrimitives(sodium, random: DeterministicRandom(42));
  final out = <Map<String, Object?>>[];
  void add(
    String id,
    String rule,
    String kind,
    Object? input,
    String expect, [
    String? note,
  ]) => out.add({
    'id': id,
    'rule': rule,
    'kind': kind,
    'input': input,
    'expect': expect,
    'note': ?note,
  });

  final mk = c.randomKey();
  final ring = KeyRing(c, currentVersion: 1)..addMaster(1, mk);
  final storageId = c.randomBytes(16);
  final objectId = _pattern(16, 31);
  const partIndex = 0;
  final fk = c.randomBytes(32);
  final mfk = c.randomBytes(32);
  try {
    add('ok-base64url', 'CRYPTO-6-b', 'base64url', 'TQ', 'accepted', 'control');
    add(
      'ok-cbor-depth-16',
      'CRYPTO-7-a',
      'cbor',
      '${'81' * 16}00',
      'accepted',
      'control',
    );
    _base64(add);
    _cbor(add);
    _captionCbor(add, objectId);
    _captionText(add, c, ring, objectId, partIndex);
    await _headersAndObjects(add, c, fk);
    _journal(add, c, ring, storageId);
    _ops(add);
    _keysBin(add, c);
    await _manifest(add, c, mfk);
    _links(add);
    // Added after every older vector, with its own random source, so that
    // the older vectors stay byte for byte the same.
    await _containers(
      add,
      CryptoPrimitives(sodium, random: DeterministicRandom(43)),
    );
    return {
      'description':
          'Negative vectors: input -> expected refusal (CRYPTO_SPEC.md 13, '
          'remark V4 of docs/reviews/TS_READER.md). Kinds: base64url (strict '
          'decode, CRYPTO-6-b), cbor (CRYPTO-7-a), caption_cbor (Caption '
          'decode, CRYPTO-7-f), caption_text (open with CapK of mk_v1 for '
          'object_id/part_index, then decode), part_header (96 bytes), '
          'layout (part_count, last_part_length: CRYPTO-5.1-a, 5.2-a), '
          'object (one part, fk, data_length, optional part_hash checked '
          'first), journal_text (a fresh reader in channel epoch 0 of '
          'storage_id with JK of mk_v1 reads one message), op (one '
          'operation CBOR, SYNC-4.4-a), keys_bin (parse, checks before '
          'Argon2id), manifest_cbor and manifest_object (SHARE-4-a, object '
          'with mfk), link_fragment (SHARE-5.1-a), container_dir (directory '
          'of a container: dir, plaintext_length; CRYPTO-5.7-b, 5.7-c), '
          'nested_object (a nested object cut out of a container: part, '
          'object_id, fk, size; CRYPTO-5.7-d). Snapshot files: '
          'test-corpus/snapshot-v1-schema1-negative.json.',
      'context': {
        'mk_v1': _hex(mk.extractBytes()),
        'storage_id': _hex(storageId),
        'object_id': _hex(objectId),
        'part_index': partIndex,
        'fk': _hex(fk),
        'mfk': _hex(mfk),
      },
      'vectors': out,
    };
  } finally {
    ring.dispose();
  }
}

typedef _Add = void Function(
  String id,
  String rule,
  String kind,
  Object? input,
  String expect, [
  String? note,
]);

// ------------------------------------------------------------- base64url

void _base64(_Add add) {
  for (final (id, s, note) in [
    ('b64-unused-bits', 'TR', 'TQ is the canonical form of 0x4d'),
    ('b64-unused-bits-2', 'AAB', 'AAA is canonical; B sets an unused bit'),
    ('b64-padding', 'TQ==', '= is never written'),
    ('b64-length-mod-4-is-1', 'TQABC', null),
    ('b64-plus', 'ab+c', 'standard alphabet, not base64url'),
    ('b64-slash', 'ab/c', null),
    ('b64-space', 'TQ AB', null),
  ]) {
    add(id, 'CRYPTO-6-b', 'base64url', s, 'reject', note);
  }
}

// ------------------------------------------------------------------ CBOR

void _cbor(_Add add) {
  for (final (id, hex, note) in [
    ('cbor-undefined', 'f7', 'only false, true, null (Q2)'),
    ('cbor-simple-0', 'e0', null),
    ('cbor-simple-255', 'f8ff', null),
    ('cbor-float16', 'f93c00', null),
    ('cbor-float64', 'fb3ff0000000000000', null),
    ('cbor-tag', 'c11a514b67b0', null),
    ('cbor-trailing-byte', '0000', null),
    ('cbor-non-shortest-int', '1817', '23 in two bytes'),
    ('cbor-non-shortest-len', '780161', 'text of 1 in two-byte head'),
    ('cbor-indefinite-array', '9f00ff', null),
    ('cbor-indefinite-text', '7f6161ff', null),
    ('cbor-int-2^53', '1b0020000000000000', 'beyond 2^53 - 1'),
    ('cbor-negint-2^53', '3b001fffffffffffff', '-2^53'),
    ('cbor-unsorted-keys', 'a2616201616101', '{"b":1,"a":1}'),
    ('cbor-duplicate-key', 'a2616101616101', null),
    ('cbor-bytes-key', 'a1410101', 'map key must be int or text (Q20)'),
    ('cbor-array-key', 'a1810101', null),
    ('cbor-bool-key', 'a1f501', null),
    ('cbor-bom', '64efbbbf61', 'text starting with U+FEFF'),
    ('cbor-bad-utf8', '62c328', null),
    ('cbor-length-beyond-input', '5a00010000', null),
  ]) {
    add(id, 'CRYPTO-7-a', 'cbor', hex, 'reject', note);
  }
  // Depth: 16 nested arrays around 0 are fine, 17 are refused (Q3).
  add(
    'cbor-depth-17',
    'CRYPTO-7-a',
    'cbor',
    '${'81' * 17}00',
    'reject',
    'the innermost value has depth 17 (top level is 0)',
  );
}

// --------------------------------------------------------------- captions

Map<Object, Object?> _captionMap(Uint8List objectId) =>
    (cborDecode(
              Caption(
                objectId: objectId,
                type: ObjectType.file,
                partIndex: 0,
                partCount: 1,
                size: 10,
                mtime: 1765700000000,
                mime: 'text/plain',
                fk: _pattern(32, 1),
                partHash: _pattern(32, 2),
                cid: _pattern(32, 3),
                path: 'a/b.txt',
              ).encode(),
            )!
            as Map<Object, Object?>)
        .cast<Object, Object?>();

void _captionCbor(_Add add, Uint8List objectId) {
  void mut(
    String id,
    void Function(Map<Object, Object?>) f, {
    String expect = 'reject',
    String? note,
    String rule = 'CRYPTO-7-f',
  }) {
    final m = _captionMap(objectId);
    f(m);
    add(id, rule, 'caption_cbor', _hex(cborEncode(m)), expect, note);
  }

  mut('cap-k-on-snapshot', (m) => m['t'] = 2, note: 'type 2 needs kw');
  mut('cap-kw-on-file', (m) {
    m.remove('k');
    m['kw'] = _pattern(76, 4);
  });
  mut('cap-k-and-kw', (m) => m['kw'] = _pattern(76, 4));
  mut('cap-no-key', (m) => m.remove('k'));
  mut('cap-pt-false', (m) => m['pt'] = false);
  mut('cap-pt-without-p', (m) {
    m.remove('p');
    m['pt'] = true;
  });
  mut('cap-pi-ge-pc', (m) => m['pi'] = 1);
  mut('cap-pc-0', (m) => m['pc'] = 0);
  mut('cap-pc-530', (m) => m['pc'] = 530, note: 'at most 529 parts');
  mut('cap-type-9', (m) => m['t'] = 9);
  mut('cap-type-0', (m) => m['t'] = 0);
  mut('cap-type-7', (m) => m['t'] = 7, note: 'a container has no p and c');
  mut(
    'cap-type-7-without-object-id',
    (m) => m
      ..['t'] = 7
      ..remove('o'),
    note: 'type 7 is v1 since 18.12.2026: an ordinary refusal',
  );
  mut('cap-cid-on-thumb-pack', (m) => m['t'] = 3, note: 'cid only at type 1');
  mut('cap-size-negative', (m) => m['s'] = -1);
  mut('cap-size-2^40+1', (m) => m['s'] = (1 << 40) + 1);
  mut('cap-mtime-beyond', (m) => m['m'] = maxUserDateMs + 1);
  mut('cap-unknown-key', (m) => m['x'] = 1);
  mut('cap-int-key', (m) => m[1] = 1);
  mut('cap-object-id-15', (m) => m['o'] = _pattern(15, 5));
  mut('cap-hash-31', (m) => m['h'] = _pattern(31, 5));
  mut('cap-cid-31', (m) => m['c'] = _pattern(31, 5));
  mut('cap-mime-missing', (m) => m.remove('mi'));
  mut('cap-mime-bytes', (m) => m['mi'] = _pattern(3, 5));
  mut('cap-path-int', (m) => m['p'] = 5);
  void hd(
    String id,
    void Function(Map<Object, Object?>) f, {
    String expect = 'reject',
    String? note,
  }) => mut(id, f, expect: expect, note: note, rule: 'CRYPTO-7-g');
  hd(
    'ok-caption-hidden',
    (m) => m['hd'] = true,
    expect: 'accepted',
    note: 'control: a hidden file',
  );
  hd(
    'ok-caption-hidden-without-p',
    (m) => m
      ..['hd'] = true
      ..remove('p'),
    expect: 'accepted',
    note: 'control: hd does not need a path',
  );
  hd('cap-hd-false', (m) => m['hd'] = false, note: 'hd is only true');
  hd('cap-hd-null', (m) => m['hd'] = null);
  hd('cap-hd-int', (m) => m['hd'] = 1);
  hd('cap-hd-text', (m) => m['hd'] = 'true');
  hd(
    'cap-hd-on-thumb-pack',
    (m) => m
      ..['t'] = 3
      ..['hd'] = true
      ..remove('c'),
    note: 'hd only at type 1',
  );
  hd(
    'cap-hd-on-snapshot',
    (m) => m
      ..['t'] = 2
      ..['kw'] = _pattern(76, 4)
      ..['hd'] = true
      ..remove('k')
      ..remove('c'),
    note: 'hd only at type 1',
  );
  hd(
    'cap-hd-on-container',
    (m) => m
      ..['t'] = 7
      ..['hd'] = true
      ..remove('p')
      ..remove('c'),
    note: 'a container has hd in the entries of its directory',
  );
  add(
    'ok-caption-cbor',
    'CRYPTO-7-f',
    'caption_cbor',
    _hex(cborEncode(_captionMap(objectId))),
    'accepted',
    'control: the unchanged caption',
  );
  add(
    'cap-not-a-map',
    'CRYPTO-7-f',
    'caption_cbor',
    _hex(cborEncode([1, 2])),
    'reject',
  );
}

void _captionText(
  _Add add,
  CryptoPrimitives c,
  KeyRing ring,
  Uint8List objectId,
  int partIndex,
) {
  final cbor = cborEncode(_captionMap(objectId));
  String seal(Uint8List plain, {Uint8List? oid, int? pi}) => envelopeToText(
    EnvelopeFormat.captionPrefix,
    sealEnvelope(
      crypto: c,
      key: ring.captionKey(1),
      keyVersion: 1,
      plaintext: plain,
      ad: EnvelopeCodec.captionAd(1, oid ?? objectId, pi ?? partIndex),
    ),
  );
  Uint8List padded(Uint8List body, {int size = 700, int? length}) =>
      Uint8List(size)
        ..setRange(0, 4, _u32(length ?? body.length))
        ..setRange(4, 4 + body.length, body);

  add(
    'capt-other-object',
    'CRYPTO-6-a',
    'caption_text',
    seal(padded(cbor), oid: _pattern(16, 99)),
    'reject',
    'a caption of another object (AD)',
  );
  add(
    'capt-other-part',
    'CRYPTO-6-a',
    'caption_text',
    seal(padded(cbor), pi: 1),
    'reject',
  );
  add(
    'capt-plaintext-699',
    'CRYPTO-7-d',
    'caption_text',
    seal(padded(cbor, size: 699)),
    'reject',
  );
  add(
    'capt-plaintext-701',
    'CRYPTO-7-d',
    'caption_text',
    seal(padded(cbor, size: 701)),
    'reject',
  );
  add(
    'capt-length-697',
    'CRYPTO-7-d',
    'caption_text',
    seal(padded(cbor, length: 697)),
    'reject',
  );
  add(
    'capt-nonzero-padding',
    'CRYPTO-7-d',
    'caption_text',
    seal(padded(cbor)..[699] = 1),
    'reject',
  );
  final ok = seal(padded(cbor));
  add(
    'ok-caption-text',
    'CRYPTO-6-a',
    'caption_text',
    ok,
    'accepted',
    'control',
  );
  add(
    'capt-wrong-prefix',
    'CRYPTO-6-b',
    'caption_text',
    'μj1:${ok.substring(3)}',
    'reject',
  );
  add(
    'capt-too-long',
    'CRYPTO-6-b',
    'caption_text',
    '$ok${'A' * (1025 - ok.length)}',
    'reject',
    'more than 1024 UTF-16 units',
  );
  final env = envelopeFromText(EnvelopeFormat.captionPrefix, ok);
  add(
    'capt-key-version-swapped',
    'CRYPTO-6-a',
    'caption_text',
    envelopeToText(
      EnvelopeFormat.captionPrefix,
      Uint8List.fromList(env)..[4] = 2,
    ),
    'reject',
    'key_version 2 is unknown to the reader',
  );
  add(
    'capt-envelope-version-2',
    'CRYPTO-6-a',
    'caption_text',
    envelopeToText(
      EnvelopeFormat.captionPrefix,
      Uint8List.fromList(env)..[0] = 2,
    ),
    'needs_newer',
  );
}

// ------------------------------------------------- part headers, objects

Future<void> _headersAndObjects(
  _Add add,
  CryptoPrimitives c,
  Uint8List fkBytes,
) async {
  final fk = c.secureCopy(fkBytes);
  try {
    final enc = ObjectEncryptor(c);
    final header = enc.newHeader(fk: fk, type: ObjectType.file, padded: true);
    final data = _pattern(100, 7);
    final part = BytesBuilder(copy: false);
    await for (final p in enc.encrypt(
      fk: fk,
      header: header,
      dataLength: data.length,
      data: Stream.value(data),
    )) {
      part.add(p.bytes);
    }
    final good = part.takeBytes();
    final head = Uint8List.sublistView(good, 0, 96);
    String h(void Function(Uint8List) f) {
      final b = Uint8List.fromList(head);
      f(b);
      return _hex(b);
    }

    for (final (id, f, expect, note)
        in <(String, void Function(Uint8List), String, String?)>[
          ('hdr-magic', (b) => b[0] ^= 1, 'reject', null),
          ('hdr-version-2', (b) => b[9] = 2, 'needs_newer', null),
          ('hdr-type-0', (b) => b[10] = 0, 'reject', null),
          ('hdr-type-9', (b) => b[10] = 9, 'reject', null),
          (
            'ok-hdr-type-7',
            (b) => b[10] = 7,
            'accepted',
            'control: a padded container header (CRYPTO-5.7-b)',
          ),
          (
            'hdr-snapshot-not-padded',
            (b) {
              b[10] = 2;
              b[11] = 0;
            },
            'reject',
            'types 2-8 are always padded (Q5)',
          ),
          (
            'hdr-manifest-not-padded',
            (b) {
              b[10] = 5;
              b[11] = 0;
            },
            'reject',
            null,
          ),
          ('hdr-flag-bit-1', (b) => b[11] |= 2, 'reject', null),
          ('hdr-chunk-size', (b) => b[14] = 0x11, 'reject', null),
          (
            'hdr-part-count-0',
            (b) => b.setRange(84, 88, _u32(0)),
            'reject',
            null,
          ),
          (
            'hdr-part-count-530',
            (b) => b.setRange(84, 88, _u32(530)),
            'reject',
            null,
          ),
          (
            'hdr-index-ge-count',
            (b) => b.setRange(80, 84, _u32(1)),
            'reject',
            null,
          ),
          ('hdr-first-chunk', (b) => b[95] = 1, 'reject', null),
        ]) {
      add(id, 'CRYPTO-5.3-b', 'part_header', h(f), expect, note);
    }
    add(
      'ok-part-header',
      'CRYPTO-5.3-b',
      'part_header',
      _hex(head),
      'accepted',
      'control',
    );
    add(
      'ok-layout',
      'CRYPTO-5.1-a',
      'layout',
      {'part_count': 1, 'last_part_length': good.length},
      'accepted',
      'control',
    );

    // Layouts a writer never makes (Q4, CRYPTO-5.1-a).
    const seg = 1048576 + 16;
    for (final (id, count, last, note) in [
      ('layout-empty-final-segment', 1, 96 + seg + 16, 'non-empty object'),
      ('layout-short-segment', 1, 96 + 15, 'less than the AEAD tag'),
      ('layout-broken-last-segment', 1, 96 + seg + 10, null),
      ('layout-no-segment', 1, 96, null),
      ('layout-empty-last-part', 2, 96 + 16, 'a second part with nothing'),
      ('layout-part-too-long', 1, 96 + 1985 * seg, '1985 segments in a part'),
    ]) {
      add(
        id,
        'CRYPTO-5.1-a',
        'layout',
        {'part_count': count, 'last_part_length': last},
        'reject',
        note,
      );
    }

    Map<String, Object?> obj(Uint8List p, {int len = 100, Uint8List? key}) => {
      'fk': _hex(key ?? fkBytes),
      'data_length': len,
      'part': _hex(p),
    };
    add(
      'ok-object',
      'CRYPTO-5.1-a',
      'object',
      {...obj(good), 'part_hash': _hex(c.blake2b(good))},
      'accepted',
      'control',
    );
    add(
      'obj-wrong-key',
      'CRYPTO-5.3-a',
      'object',
      obj(good, key: _pattern(32, 77)),
      'wrong_key',
    );
    add(
      'obj-flipped-segment',
      'CRYPTO-5.1-b',
      'object',
      obj(Uint8List.fromList(good)..[100] ^= 1),
      'reject',
    );
    add(
      'obj-truncated',
      'CRYPTO-5.1-c',
      'object',
      obj(Uint8List.sublistView(good, 0, good.length - 1)),
      'reject',
    );
    add(
      'obj-padded-flag-removed',
      'CRYPTO-5.6-d',
      'object',
      obj(Uint8List.fromList(good)..[11] = 0),
      'reject',
    );
    add(
      'obj-size-differs',
      'CRYPTO-5.6-c',
      'object',
      obj(good, len: 99),
      'reject',
    );
    add(
      'obj-part-hash-differs',
      'CRYPTO-5.3-c',
      'object',
      {...obj(good), 'part_hash': _hex(_pattern(32, 9))},
      'reject',
      'a twin object: part_hash is checked first',
    );
  } finally {
    fk.dispose();
  }
}

// -------------------------------------------------------- journal records

void _journal(_Add add, CryptoPrimitives c, KeyRing ring, Uint8List storageId) {
  var seq = 0;
  final dev = _pattern(16, 50);
  Map<String, Object?> record(List<Object?> ops) => {
    'v': 1,
    'dev': dev,
    'seq': ++seq,
    'at': 0,
    'ops': ops,
  };
  final folder = {
    't': 'node.create',
    'node_id': _pattern(16, 60),
    'parent_id': null,
    'kind': 1,
    'name': 'Фото',
    'modified_at': 0,
  };
  String seal(
    Uint8List plain, {
    int epoch = 0,
    Uint8List? storage,
    int kv = 1,
  }) => envelopeToText(
    EnvelopeFormat.journalPrefix,
    sealEnvelope(
      crypto: c,
      key: ring.journalKey(1),
      keyVersion: kv,
      plaintext: plain,
      ad: EnvelopeCodec.journalAd(kv, storage ?? storageId, epoch),
    ),
  );
  Uint8List payload(Object? rec) =>
      padJournalPayload(portableGzip(cborEncode(rec)));

  void j(String id, String rule, String text, String expect, [String? note]) =>
      add(id, rule, 'journal_text', text, expect, note);

  j(
    'ok-journal',
    'CRYPTO-6-a',
    seal(payload(record([folder]))),
    'accepted',
    'control',
  );
  j(
    'jrn-other-storage',
    'CRYPTO-6-a',
    seal(payload(record([folder])), storage: _pattern(16, 1)),
    'unauthentic',
  );
  j(
    'jrn-epoch-2',
    'CRYPTO-6-d',
    seal(payload(record([folder])), epoch: 2),
    'unauthentic',
    'only E and E + 1 are tried',
  );
  j(
    'jrn-epoch-1-without-switch',
    'CRYPTO-6-d',
    seal(payload(record([folder])), epoch: 1),
    'unauthentic',
  );
  final sw = {
    't': 'channel.switch',
    'epoch': 1,
    'storage_id': storageId,
    'from_upto_msg': 1,
    'snapshot_object': _pattern(16, 61),
    'state_hash': _pattern(32, 62),
  };
  j(
    'jrn-epoch-1-switch-in-block',
    'CRYPTO-6-d',
    seal(
      payload({
        'v': 1,
        'dev': dev,
        'seq': ++seq,
        'at': 0,
        'blk': {
          'o': _pattern(16, 63),
          'k': _pattern(32, 64),
          'p': [5],
          'h': [_pattern(32, 65)],
          's': 100,
        },
      }),
      epoch: 1,
    ),
    'unauthentic',
    'channel.switch must be in ops, not in a block (Q9)',
  );
  j(
    'jrn-epoch-1-switch-epoch-2',
    'CRYPTO-6-d',
    seal(
      payload(
        record([
          {...sw, 'epoch': 2},
        ]),
      ),
      epoch: 1,
    ),
    'unauthentic',
    'channel.switch to another epoch',
  );
  j(
    'jrn-epoch-1-bad-padding',
    'CRYPTO-6-d',
    seal(Uint8List.fromList(payload(record([sw])))..[255] = 1, epoch: 1),
    'not_understood',
    'authentic in E + 1, contents unreadable (Q9)',
  );
  j(
    'jrn-key-version-9',
    'CRYPTO-6-a',
    seal(payload(record([folder])), kv: 9),
    'unauthentic',
    'a key version the reader has no rotation to',
  );
  j(
    'jrn-nonzero-padding',
    'CRYPTO-6-c',
    seal(Uint8List.fromList(payload(record([folder])))..[255] = 1),
    'not_understood',
    'bad padding in an authentic envelope (Q8)',
  );
  final p = payload(record([folder]));
  j(
    'jrn-not-multiple-of-256',
    'CRYPTO-6-c',
    seal(Uint8List.sublistView(p, 0, p.length - 1)),
    'not_understood',
    'Q8, strict variant',
  );
  j(
    'jrn-length-beyond',
    'CRYPTO-6-c',
    seal(Uint8List.fromList(p)..setRange(0, 4, _u32(p.length))),
    'not_understood',
  );
  final gz = portableGzip(cborEncode(record([folder])));
  j(
    'jrn-two-gzip-members',
    'SYNC-4.4-z',
    seal(padJournalPayload(_cat([gz, gz]))),
    'not_understood',
  );
  j(
    'jrn-gzip-tail',
    'SYNC-4.4-z',
    seal(
      padJournalPayload(
        _cat([
          gz,
          [0],
        ]),
      ),
    ),
    'not_understood',
  );
  j(
    'jrn-not-gzip',
    'SYNC-4.4-a',
    seal(padJournalPayload(cborEncode(record([folder])))),
    'not_understood',
  );
  j(
    'jrn-version-2',
    'SYNC-4.4-a',
    seal(
      payload({
        ...record([folder]),
        'v': 2,
      }),
    ),
    'not_understood',
  );
  j(
    'jrn-ops-and-blk',
    'SYNC-4.4-a',
    seal(
      payload({
        ...record([folder]),
        'blk': {
          'o': _pattern(16, 63),
          'k': _pattern(32, 64),
          'p': [5],
          'h': [_pattern(32, 65)],
          's': 100,
        },
      }),
    ),
    'not_understood',
  );
  j('jrn-empty-ops', 'SYNC-4.4-a', seal(payload(record([]))), 'not_understood');
  j(
    'jrn-seq-0',
    'SYNC-4.4-a',
    seal(
      payload({
        ...record([folder]),
        'seq': 0,
      }),
    ),
    'not_understood',
  );
  j(
    'jrn-unknown-key',
    'SYNC-4.4-a',
    seal(
      payload({
        ...record([folder]),
        'x': 1,
      }),
    ),
    'not_understood',
  );
  j(
    'jrn-unknown-op',
    'SYNC-4.2-u',
    seal(
      payload(
        record([
          folder,
          {'t': 'album.share_with_friends'},
        ]),
      ),
    ),
    'not_understood',
  );
  j(
    'jrn-date-beyond',
    'SYNC-4.4-t',
    seal(
      payload(
        record([
          {...folder, 'modified_at': maxUserDateMs + 1},
        ]),
      ),
    ),
    'not_understood',
  );
  // A container without padding (CRYPTO-5.7-b, INDEX_SYNC_SPEC.md 4.4):
  // the whole record is not understood. Replaces `jrn-object-type-7` of
  // the format session (type 7 is understood since the index branch).
  j(
    'jrn-container-unpadded',
    'SYNC-4.2-u',
    seal(
      payload(
        record([
          folder,
          {
            't': 'object.add',
            'object_id': _pattern(16, 66),
            'type': 7,
            'fk': _pattern(32, 67),
            'size': 1,
            'mime': 'application/octet-stream',
            'padded': false,
            'parts': [
              {'msg_id': 3, 'part_hash': _pattern(32, 68)},
            ],
          },
        ]),
      ),
    ),
    'not_understood',
  );
  j(
    'jrn-bad-base64',
    'CRYPTO-6-b',
    '${seal(payload(record([folder])))}=',
    'unauthentic',
  );
}

// ------------------------------------------------------------ operations

void _ops(_Add add) {
  final id = _pattern(16, 70);
  final key = _pattern(32, 71);
  void op(String name, Map<Object, Object?> m, [String? note]) => add(
    name,
    'SYNC-4.4-a',
    'op',
    _hex(cborEncode(m)),
    'not_understood',
    note,
  );

  final register = {
    't': 'device.register',
    'device_id': id,
    'name': 'Pixel',
    'platform': 'android',
    'rules_max': 1,
  };
  add(
    'ok-op',
    'SYNC-4.4-a',
    'op',
    _hex(cborEncode(register)),
    'accepted',
    'control',
  );
  op('op-register-no-rules-max', {...register}..remove('rules_max'), 'Q11');
  op('op-register-rules-max-0', {...register, 'rules_max': 0});
  op('op-unknown-field', {...register, 'x': 1});
  op('op-int-key', <Object, Object?>{...register, 1: 1});
  op('op-type-not-text', {...register, 't': 1});
  op('op-album-delete-name', {
    't': 'album.delete',
    'album_id': id,
    'name': 'a',
  }, 'Q11');
  op('op-album-sort-negative', {
    't': 'album.create',
    'album_id': id,
    'name': 'a',
    'sort': -1,
  });
  op('op-thumb-size-class-3', {
    't': 'thumbs.add',
    'pack_id': id,
    'entries': [
      {'object_id': id, 'size_class': 3, 'idx': 0},
    ],
  });
  op('op-setting-scope', {'t': 'setting.set', 'scope': 'device', 'key': 'k'});
  final share = {
    't': 'share.create',
    'share_id': id,
    'kind': 'file',
    'live': false,
    'mfk': key,
    'password': false,
    'share_msg_ids': [5],
    'node_ids': [id],
    'title': 'a',
    'allow_save': false,
  };
  op('op-share-kind', {...share, 'kind': 'photos'});
  op('op-share-live-int', {...share, 'live': 0}, 'flags are CBOR booleans');
  op('op-node-set-color-negative', {
    't': 'node.set',
    'node_id': id,
    'color': -1,
  });
  op('op-node-set-color-2^32', {
    't': 'node.set',
    'node_id': id,
    'color': 4294967296,
  });
  op('op-node-set-starred-null', {
    't': 'node.set',
    'node_id': id,
    'starred': null,
  });
  final add0 = {
    't': 'object.add',
    'object_id': id,
    'type': 1,
    'fk': key,
    'size': 1,
    'mime': 'x/y',
    'padded': false,
    'parts': [
      {'msg_id': 3, 'part_hash': key},
    ],
  };
  op('op-object-add-msg-id-0', {
    ...add0,
    'parts': [
      {'msg_id': 0, 'part_hash': key},
    ],
  });
  op('op-object-add-no-parts', {...add0, 'parts': <Object?>[]});
  // Containers (INDEX_SYNC_SPEC.md 4.4, 4.5; SYNC-4.5-b, SYNC-4.5-c,
  // SYNC-7.3-d).
  final box = {...add0, 'type': 7, 'padded': true};
  final inside = {'o': _pattern(16, 72), 'off': 104, 'len': 112};
  final fileIn = {...add0, 'parts': <Object?>[], 'in': inside};
  add(
    'ok-op-container',
    'SYNC-4.5-b',
    'op',
    _hex(cborEncode(box)),
    'accepted',
    'control: one part, padded, no cid, media, in',
  );
  add(
    'ok-op-file-in',
    'SYNC-4.5-b',
    'op',
    _hex(cborEncode(fileIn)),
    'accepted',
    'control: a file inside a container',
  );
  op('op-container-two-parts', {
    ...box,
    'parts': [
      {'msg_id': 3, 'part_hash': key},
      {'msg_id': 4, 'part_hash': key},
    ],
  });
  op('op-container-cid', {...box, 'cid': key});
  op('op-container-too-large', {
    ...box,
    'size': 128 * 1024 * 1024 + 1,
  }, 'more than 128 MiB of plaintext (CRYPTO-5.7-b)');
  op('op-container-media', {
    ...box,
    'media': {'width': 1},
  });
  op('op-container-in', {...box, 'parts': <Object?>[], 'in': inside});
  op('op-file-in-and-parts', {...fileIn, 'parts': add0['parts']});
  op('op-pack-in', {...fileIn, 'type': 3}, 'in is for files only');
  op('op-file-in-len-111', {
    ...fileIn,
    'in': {...inside, 'len': 111},
  });
  op('op-file-in-no-off', {
    ...fileIn,
    'in': {...inside}..remove('off'),
  });
  op('op-file-in-extra', {
    ...fileIn,
    'in': {...inside, 'x': 1},
  });
  final reenc = {
    't': 'object.reencrypt',
    'old_object_id': id,
    'new_object_id': _pattern(16, 73),
    'fk': key,
    'parts': <Object?>[],
    'in': inside,
  };
  add(
    'ok-op-reencrypt-in',
    'SYNC-4.5-c',
    'op',
    _hex(cborEncode(reenc)),
    'accepted',
    'control',
  );
  op('op-reencrypt-in-and-parts', {...reenc, 'parts': add0['parts']});
  op('op-reencrypt-neither', {...reenc}..remove('in'));
  Map<String, Object?> entry(int b, [int off = 104]) => {
    'object_id': _pattern(16, b),
    'off': off,
    'len': 112,
  };
  final repack = {
    't': 'container.repack',
    'old_object_id': id,
    'new_object_id': _pattern(16, 73),
    'entries': [entry(74), entry(75, 216)],
  };
  add(
    'ok-op-container-repack',
    'SYNC-7.3-d',
    'op',
    _hex(cborEncode(repack)),
    'accepted',
    'control',
  );
  op('op-repack-no-entries', {...repack, 'entries': <Object?>[]});
  op('op-repack-same-entry', {
    ...repack,
    'entries': [entry(74), entry(74)],
  });
  op('op-repack-same-container', {...repack, 'new_object_id': id});
  op('op-repack-overlap', {
    ...repack,
    'entries': [entry(74), entry(75, 215)],
  }, 'places in the new container overlap');
  op('op-object-add-lat-beyond', {
    ...add0,
    'media': {'lat_e7': 900000001},
  });
  op('op-object-add-media-unknown', {
    ...add0,
    'media': {'iso': 100},
  });
  op('op-object-add-orientation-9', {
    ...add0,
    'media': {'orientation': 9},
  });
  op('op-object-add-short-id', {...add0, 'object_id': _pattern(15, 1)});
  op('op-object-add-cid-null', {...add0, 'cid': null}, 'absent, never null');
  op('op-reencrypt-same-id', {
    't': 'object.reencrypt',
    'old_object_id': id,
    'new_object_id': id,
    'fk': key,
    'parts': [
      {'msg_id': 3, 'part_hash': key},
    ],
  });
  final node = {
    't': 'node.create',
    'node_id': id,
    'parent_id': null,
    'kind': 2,
    'name': 'a',
    'modified_at': 0,
  };
  op('op-node-file-without-object', node);
  op('op-node-folder-with-object', {...node, 'kind': 1, 'object_id': id});
  op('op-node-kind-4', {...node, 'kind': 4, 'object_id': id});
  op('op-node-no-parent', {...node, 'object_id': id}..remove('parent_id'));
  op('op-conflict-keep-and-split', {
    't': 'conflict.resolve',
    'node_id': id,
    'keep': id,
    'split': [
      {'object_id': id, 'new_node_id': id},
    ],
  });
  op('op-conflict-neither', {'t': 'conflict.resolve', 'node_id': id});
  op('op-send-file-with-text', {
    't': 'device.send',
    'send_id': id,
    'to_device': id,
    'kind': 0,
    'object_id': id,
    'text': 'x',
  });
  op('op-send-kind-3', {
    't': 'device.send',
    'send_id': id,
    'to_device': id,
    'kind': 3,
    'text': 'x',
  });
  op('op-rotate-version-1', {
    't': 'keys.rotate',
    'new_version': 1,
    'keys_hash': key,
  });
  op('op-switch-epoch-0', {
    't': 'channel.switch',
    'epoch': 0,
    'storage_id': id,
    'from_upto_msg': 1,
    'snapshot_object': id,
    'state_hash': key,
  });
  op('op-media-edit-date-beyond', {
    't': 'media.edit',
    'object_id': id,
    'taken_at': -maxUserDateMs - 1,
  });
  op('op-mirror-kind-2', {
    't': 'mirror.set',
    'mirror_id': id,
    'kind': 2,
    'enabled': true,
  });
  op('op-share-update-revision-0', {
    't': 'share.update',
    'share_id': id,
    'revision': 0,
  });
  // SYNC-5.3-s: share changes (added 16.12.2026).
  op('op-share-create-no-title', {...share}..remove('title'));
  op('op-share-create-expires-beyond', {
    ...share,
    'expires_at': maxUserDateSeconds + 1,
  }, 'share expiry: signed Unix seconds');
  final set = {
    't': 'share.set',
    'share_id': id,
    'revision': 1,
    'manifest_object': id,
  };
  op('op-share-set-expires-beyond', {
    ...set,
    'expires_at': -maxUserDateSeconds - 1,
  });
  op('op-share-set-no-revision', {...set}..remove('revision'));
  op('op-share-set-title-null', {...set, 'title': null}, 'title: not nullable');
  op('op-share-set-allow-save-null', {...set, 'allow_save': null});
  op('op-share-rekey-msg-0', {
    't': 'share.rekey',
    'share_id': id,
    'revision': 1,
    'mfk': key,
    'password': false,
    'manifest_object': id,
    'manifest_msg_id': 0,
    'share_msg_ids': <Object?>[],
  });
  op('op-share-publish-no-result', {
    't': 'share.publish',
    'share_id': id,
    'revision': 1,
  });
  op('op-rules-upgrade-1', {'t': 'rules.upgrade', 'rules_version': 1});
}

// --------------------------------------------------------------- keys.bin

void _keysBin(_Add add, CryptoPrimitives c) {
  final svc = KeysService(c, opsLimit: 2, memLimitKiB: 65536);
  final s = svc.create(Uint8List.fromList(utf8.encode('пароль для отказов')));
  try {
    final good = s.keysFile.encode();
    String m(void Function(Uint8List) f) {
      final b = Uint8List.fromList(good);
      f(b);
      return _hex(b);
    }

    void k(String id, String hex, String expect, [String? note]) =>
        add(id, 'CRYPTO-4.3-b', 'keys_bin', hex, expect, note);

    k('ok-keys-bin', _hex(good), 'accepted', 'control');
    k('keys-magic', m((b) => b[7] = 0x4c), 'reject');
    k('keys-version-2', m((b) => b[9] = 2), 'needs_newer');
    k(
      'keys-current-version-0',
      m((b) => b.setRange(26, 30, _u32(0))),
      'reject',
      'Q12',
    );
    k('keys-kdf-alg-2', m((b) => b[30] = 2), 'reject');
    k('keys-opslimit-1', m((b) => b.setRange(31, 35, _u32(1))), 'reject');
    k('keys-opslimit-11', m((b) => b.setRange(31, 35, _u32(11))), 'reject');
    k('keys-memlimit-low', m((b) => b.setRange(35, 39, _u32(65535))), 'reject');
    k(
      'keys-memlimit-high',
      m((b) => b.setRange(35, 39, _u32(1048577))),
      'reject',
    );
    k('keys-old-count-1', m((b) => b[200] = 1), 'reject', 'length differs');
    k(
      'keys-long',
      _hex(
        _cat([
          good,
          [0],
        ]),
      ),
      'reject',
    );
    k(
      'keys-short',
      _hex(Uint8List.sublistView(good, 0, 233)),
      'reject',
      'the length before the flags byte (CRYPTO-4.3-g)',
    );
    // CRYPTO-4.3-g: the flags byte sits right before keys_mac (offset 201
    // with no old keys); an unknown bit rejects the file before Argon2id.
    add(
      'keys-flag-unknown',
      'CRYPTO-4.3-g',
      'keys_bin',
      m((b) => b[201] = 0x04),
      'reject',
      'unknown flag bit',
    );
    // Review of PR 64, minor 9: the top bit too (no sign games), and an
    // unknown bit next to known ones.
    add(
      'keys-flag-unknown-0x80',
      'CRYPTO-4.3-g',
      'keys_bin',
      m((b) => b[201] = 0x80),
      'reject',
      'unknown flag bit (the top one)',
    );
    add(
      'keys-flag-unknown-with-known',
      'CRYPTO-4.3-g',
      'keys_bin',
      m((b) => b[201] = 0x07),
      'reject',
      'pw_unset | rk_unseen | an unknown bit',
    );
  } finally {
    s.keyRing.dispose();
    s.recoveryKey.dispose();
  }
}

// --------------------------------------------------------------- manifest

ShareManifest negativeBaseManifest() => ShareManifest(
  kind: 'folder',
  title: 'Отпуск',
  created: 1765700000000,
  live: false,
  allowSave: true,
  entries: [
    ManifestEntry(
      path: 'Пляж/IMG_1.jpg',
      size: 10,
      mime: 'image/jpeg',
      mtime: 1765700000000,
      fk: _pattern(32, 80),
      objectId: _pattern(16, 81),
      msgs: [501],
      hashes: [_pattern(32, 82)],
      thumb: 0,
      media: const ManifestMedia(width: 4, height: 3),
    ),
  ],
  thumbs: [_pattern(10, 83)],
);

Future<void> _manifest(_Add add, CryptoPrimitives c, Uint8List mfk) async {
  void mut(
    String id,
    void Function(Map<String, Object?> m, Map<Object, Object?> e) f, {
    String expect = 'reject',
    String? note,
  }) {
    final m = negativeBaseManifest().toCbor();
    final entries = [
      for (final e in m['entries']! as List)
        Map<Object, Object?>.from(e as Map),
    ];
    m['entries'] = entries;
    f(m, entries.first);
    add(id, 'SHARE-4-a', 'manifest_cbor', _hex(cborEncode(m)), expect, note);
  }

  add(
    'ok-manifest-cbor',
    'SHARE-4-a',
    'manifest_cbor',
    _hex(negativeBaseManifest().encodeCbor()),
    'accepted',
    'control',
  );
  mut('mf-version-2', (m, e) => m['v'] = 2, expect: 'needs_newer');
  mut(
    'mf-version-2-new-field',
    (m, e) => m
      ..['v'] = 2
      ..['new_field'] = 1,
    expect: 'needs_newer',
    note: 'v is read before the key set: a newer manifest has other fields',
  );
  mut('mf-unknown-key', (m, e) => m['x'] = 1);
  mut('mf-kind', (m, e) => m['kind'] = 'photos');
  mut('mf-file-two-entries', (m, e) {
    m['kind'] = 'file';
    (m['entries']! as List).add({...e, 'path': 'b.jpg'});
  });
  mut('mf-created-beyond', (m, e) => m['created'] = maxUserDateMs + 1);
  mut('mf-expires-null', (m, e) => m['expires'] = null, note: 'never null');
  mut(
    'mf-expires-beyond',
    (m, e) => m['expires'] = maxUserDateSeconds + 1,
    note: 'expiry is in Unix seconds within ±8.64e12 (16.12.2026)',
  );
  mut('mf-no-live', (m, e) => m.remove('live'));
  mut('mf-allow-save-int', (m, e) => m['allow_save'] = 1);
  mut('mf-thumbs-and-packs', (m, e) => m['thumb_packs'] = <Object?>[]);
  mut('mf-thumb-out-of-range', (m, e) => e['thumb'] = 1);
  mut('mf-thumb-pack-with-thumbs', (m, e) => e['thumb_pack'] = 0);
  mut('mf-thumb-without-previews', (m, e) => m.remove('thumbs'));
  mut('mf-path-dotdot', (m, e) => e['path'] = '../a.jpg');
  mut('mf-path-dot', (m, e) => e['path'] = 'a/./b.jpg');
  mut('mf-path-empty-segment', (m, e) => e['path'] = 'a//b.jpg');
  mut('mf-path-leading-slash', (m, e) => e['path'] = '/a.jpg');
  mut('mf-path-nul', (m, e) => e['path'] = 'a\u0000.jpg');
  mut('mf-duplicate-path', (m, e) {
    m['kind'] = 'files';
    (m['entries']! as List).add({...e});
  });
  mut('mf-msgs-empty', (m, e) {
    e['msgs'] = <Object?>[];
    e['hashes'] = <Object?>[];
  });
  mut('mf-msg-0', (m, e) => e['msgs'] = [0]);
  mut('mf-hashes-count', (m, e) => e['hashes'] = <Object?>[]);
  mut('mf-fk-31', (m, e) => e['fk'] = _pattern(31, 1));
  mut('mf-size-2^40+1', (m, e) => e['size'] = (1 << 40) + 1);
  mut('mf-media-coordinates', (m, e) {
    e['media'] = {'lat_e7': 1, 'w': 4};
  }, note: 'never coordinates (INVARIANTS.md rule 29)');
  mut('mf-entry-unknown-key', (m, e) => e['cid'] = _pattern(32, 1));
  mut('mf-int-key', (m, e) => e[1] = 1);

  // The object: type 5, one part, MfK.
  final key = c.secureCopy(mfk);
  try {
    final part = await sealManifestObject(
      gzip: portableGzip,
      crypto: c,
      mfk: key,
      manifest: negativeBaseManifest(),
    );
    add(
      'ok-manifest-object',
      'SHARE-4-a',
      'manifest_object',
      {'mfk': _hex(mfk), 'part': _hex(part)},
      'accepted',
      'control',
    );
    // SHARE-4-b: exactly the element limit opens, one more is refused. The
    // manifest is filled with empty previews (one element each); gzip makes
    // the part a few kilobytes.
    for (final (id, extra, expect) in [
      ('ok-manifest-items-at-limit', 0, 'accepted'),
      ('mfo-items-over-limit', 1, 'reject'),
    ]) {
      final base = negativeBaseManifest();
      final baseItems = cborItemCount(base.toCbor());
      final filler = CborLimits.maxManifestItems - baseItems + extra;
      final big = ShareManifest(
        kind: base.kind,
        title: base.title,
        created: base.created,
        live: base.live,
        allowSave: base.allowSave,
        entries: base.entries,
        thumbs: [
          ...base.thumbs!,
          for (var i = 0; i < filler; i++) Uint8List(0),
        ],
      );
      if (cborItemCount(big.toCbor()) != CborLimits.maxManifestItems + extra) {
        throw StateError('element count of $id');
      }
      add(
        id,
        'SHARE-4-b',
        'manifest_object',
        {
          'mfk': _hex(mfk),
          'part': _hex(
            await sealManifestObject(
              gzip: portableGzip,
              crypto: c,
              mfk: key,
              manifest: big,
            ),
          ),
        },
        expect,
        '${CborLimits.maxManifestItems + extra} CBOR elements',
      );
    }
    add('mfo-wrong-key', 'SHARE-4-a', 'manifest_object', {
      'mfk': _hex(_pattern(32, 90)),
      'part': _hex(part),
    }, 'wrong_key');
    add('mfo-two-parts', 'SHARE-4-a', 'manifest_object', {
      'mfk': _hex(mfk),
      'part': _hex(Uint8List.fromList(part)..setRange(84, 88, _u32(2))),
    }, 'reject');
    add('mfo-flipped', 'SHARE-4-a', 'manifest_object', {
      'mfk': _hex(mfk),
      'part': _hex(Uint8List.fromList(part)..[part.length - 1] ^= 1),
    }, 'reject');
    // A type-1 object with the same key is not a manifest.
    final enc = ObjectEncryptor(c);
    final h = enc.newHeader(fk: key, type: ObjectType.file, padded: true);
    final gz = portableGzip(negativeBaseManifest().encodeCbor());
    final b = BytesBuilder(copy: false);
    await for (final p in enc.encrypt(
      fk: key,
      header: h,
      dataLength: gz.length,
      data: Stream.value(gz),
    )) {
      b.add(p.bytes);
    }
    add('mfo-type-1', 'SHARE-4-a', 'manifest_object', {
      'mfk': _hex(mfk),
      'part': _hex(b.takeBytes()),
    }, 'reject');
  } finally {
    key.dispose();
  }
}

// ------------------------------------------------------- link fragments

void _links(_Add add) {
  final key = 'A' * 42 + 'A'; // 32 zero bytes
  final salt = 'A' * 22;
  final wrapped = 'A' * 96;
  add(
    'ok-link-k',
    'SHARE-5.1-a',
    'link_fragment',
    'inv.504.k.$key',
    'accepted',
    'control',
  );
  add(
    'ok-link-p',
    'SHARE-5.1-a',
    'link_fragment',
    'inv.504.p.$salt.3.65536.$wrapped',
    'accepted',
    'control',
  );
  for (final (id, f, note) in [
    ('lnk-leading-zero-msg', 'inv.0504.k.$key', null),
    ('lnk-msg-0', 'inv.0.k.$key', null),
    ('lnk-msg-plus', 'inv.+504.k.$key', null),
    ('lnk-msg-2^53', 'inv.9007199254740992.k.$key', null),
    ('lnk-invite-empty', '.504.k.$key', null),
    ('lnk-invite-65', '${'a' * 65}.504.k.$key', null),
    ('lnk-invite-percent', 'in%41v.504.k.$key', null),
    ('lnk-key-short', 'inv.504.k.${'A' * 42}', null),
    ('lnk-key-padding', 'inv.504.k.$key=', null),
    ('lnk-key-unused-bits', 'inv.504.k.${'A' * 42}B', null),
    ('lnk-extra-field', 'inv.504.k.$key.x', null),
    ('lnk-kind-x', 'inv.504.x.$key', null),
    ('lnk-p-opslimit-1', 'inv.504.p.$salt.1.65536.$wrapped', 'before Argon2id'),
    ('lnk-p-opslimit-11', 'inv.504.p.$salt.11.65536.$wrapped', null),
    ('lnk-p-memlimit-low', 'inv.504.p.$salt.3.65535.$wrapped', null),
    ('lnk-p-memlimit-high', 'inv.504.p.$salt.3.262145.$wrapped', null),
    ('lnk-p-leading-zero', 'inv.504.p.$salt.03.65536.$wrapped', null),
    ('lnk-p-salt-short', 'inv.504.p.${'A' * 21}.3.65536.$wrapped', null),
    ('lnk-p-wrapped-short', 'inv.504.p.$salt.3.65536.${'A' * 95}', null),
    ('lnk-p-missing-field', 'inv.504.p.$salt.3.$wrapped', null),
  ]) {
    add(id, 'SHARE-5.1-a', 'link_fragment', f, 'reject', note);
  }
}

/// gzip with the same bytes on every platform: one member, pure-Dart
/// deflate, `mtime` 0, OS 255. The `archive` encoder uses the system zlib on
/// native, whose output differs between Windows and Linux, and vectors are
/// compared byte for byte in CI.
Uint8List portableGzip(Uint8List data) {
  final crc = getCrc32(data);
  final n = data.length;
  return Uint8List.fromList([
    0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 2, 0xff, //
    ...Deflate(data, level: 9).getBytes(),
    for (final x in [crc, n]) ...[
      x & 0xff,
      (x >> 8) & 0xff,
      (x >> 16) & 0xff,
      (x >> 24) & 0xff,
    ],
  ]);
}

// ------------------------------------------------------------ containers

/// Containers of small files (CRYPTO-5.7-b…d, CRYPTO-7-f; CRYPTO_SPEC.md 13:
/// directory with a gap, an overlap, a repeated `o`, no entries, a tail;
/// nested object of another type, of several parts, with a foreign
/// `object_id` or `key_commit`; a container caption with `p`, `c` or
/// `pc > 1`). 4097 entries are left to the unit tests (the vector would
/// take ~700 KB).
Future<void> _containers(_Add add, CryptoPrimitives c) async {
  Future<(Uint8List, Uint8List, ObjectHeader)> seal(
    Uint8List data, {
    ObjectType type = ObjectType.file,
    bool padded = false,
  }) async {
    final fk = c.randomKey();
    try {
      final enc = ObjectEncryptor(c);
      final header = enc.newHeader(fk: fk, type: type, padded: padded);
      final b = BytesBuilder(copy: false);
      await for (final p in enc.encrypt(
        fk: fk,
        header: header,
        dataLength: data.length,
        data: Stream.value(data),
      )) {
        b.add(p.bytes);
      }
      return (fk.extractBytes(), b.takeBytes(), header);
    } finally {
      fk.dispose();
    }
  }

  final files = [
    await seal(_pattern(50, 1)),
    await seal(_pattern(60, 2), padded: true),
    await seal(Uint8List(0)),
  ];
  final plain = ContainerPlaintext.assemble(c, [
    for (final (i, (fk, part, h)) in files.indexed)
      (
        ContainerItem(
          objectId: h.objectId,
          fk: fk,
          len: part.length,
          size: [50, 60, 0][i],
          mtime: 1765700000000 + i,
          mime: 'text/plain',
          path: i == 0 ? 'Папка/a.txt' : null,
          cid: i == 1 ? _pattern(32, 9) : null,
        ),
        part,
      ),
  ]);

  // ---- directory (CRYPTO-5.7-c)
  Map<Object, Object?> base() =>
      (cborDecode(plain.directory.bytes)! as Map<Object, Object?>)
          .cast<Object, Object?>();
  List<Map<Object, Object?>> es(Map<Object, Object?> d) =>
      (d['e']! as List<Object?>).cast<Map<Object, Object?>>();

  /// Puts the entries back to back after an edit that changed the length
  /// of the directory, so that only the edited rule is broken.
  ({Uint8List dir, int total}) settle(Map<Object, Object?> d) {
    while (true) {
      final enc = cborEncode(d);
      var off = 4 + enc.length;
      for (final e in es(d)) {
        if (e['off'] is int) e['off'] = off;
        final len = e['len'];
        off += len is int ? len : 0;
      }
      final again = cborEncode(d);
      if (again.length == enc.length) return (dir: again, total: off);
    }
  }

  void dir(
    String id,
    void Function(Map<Object, Object?>) f, {
    bool fix = true,
    String expect = 'reject',
    String? note,
  }) {
    final d = base();
    f(d);
    final Uint8List bytes;
    final int total;
    if (fix) {
      (dir: bytes, total: total) = settle(d);
    } else {
      bytes = cborEncode(d);
      total = plain.bytes.length;
    }
    add(
      id,
      'CRYPTO-5.7-c',
      'container_dir',
      {'dir': _hex(bytes), 'plaintext_length': total},
      expect,
      note,
    );
  }

  dir('ok-container-dir', (_) {}, expect: 'accepted', note: 'control');
  dir(
    'ctr-dir-v-2',
    (d) => d
      ..['v'] = 2
      ..['e'] = 'other'
      ..['z'] = 1,
    fix: false,
    expect: 'needs_newer',
    note: 'v is looked at before the other keys',
  );
  dir('ctr-dir-no-v', (d) => d.remove('v'));
  dir('ctr-dir-v-text', (d) => d['v'] = '1');
  dir('ctr-dir-extra-key', (d) => d['x'] = 1);
  dir('ctr-dir-no-entries', (d) => d['e'] = <Object?>[], fix: false);
  dir('ctr-dir-e-map', (d) => d['e'] = <Object, Object?>{}, fix: false);
  for (final (id, k, v) in <(String, String, Object?)>[
    ('ctr-entry-o-15', 'o', _pattern(15, 1)),
    ('ctr-entry-o-null', 'o', null),
    ('ctr-entry-k-31', 'k', _pattern(31, 1)),
    ('ctr-entry-k-text', 'k', 'key'),
    ('ctr-entry-len-111', 'len', 111),
    ('ctr-entry-s-negative', 's', -1),
    ('ctr-entry-s-2^40+1', 's', (1 << 40) + 1),
    ('ctr-entry-m-beyond', 'm', maxUserDateMs + 1),
    ('ctr-entry-mi-int', 'mi', 5),
    ('ctr-entry-p-null', 'p', null),
    ('ctr-entry-p-4097', 'p', 'a' * 4097),
    ('ctr-entry-c-31', 'c', _pattern(31, 1)),
    ('ctr-entry-off-text', 'off', '0'),
    ('ctr-entry-hd-false', 'hd', false),
    ('ctr-entry-hd-null', 'hd', null),
    ('ctr-entry-hd-int', 'hd', 1),
    ('ctr-entry-hd-text', 'hd', 'true'),
    ('ctr-entry-unknown-key', 'q', 1),
  ]) {
    dir(id, (d) => es(d)[0][k] = v);
  }
  dir(
    'ctr-entry-s-over-len',
    (d) => es(d)[0]['s'] = (es(d)[0]['len']! as int) - 111,
    note: 's is at most len - 112: header, one tag, the data',
  );
  dir(
    'ok-container-s-at-len',
    (d) => es(d)[0]['s'] = (es(d)[0]['len']! as int) - 112,
    expect: 'accepted',
    note: 'control: an unpadded file fills its nested object exactly',
  );
  dir(
    'ok-container-p-4096',
    (d) => es(d)[0]['p'] = 'a' * 4096,
    expect: 'accepted',
    note: 'control: a path is never truncated, 4096 bytes fit',
  );
  dir(
    'ok-container-hidden',
    (d) => es(d)[0]['hd'] = true,
    expect: 'accepted',
    note: 'control: a hidden file next to others (CRYPTO-7-g)',
  );
  dir('ctr-dir-hd-top', (d) => d['hd'] = true, note: 'hd is per entry');
  for (final k in ['o', 'k', 'off', 'len', 's', 'm', 'mi']) {
    dir('ctr-entry-no-$k', (d) => es(d)[1].remove(k));
  }
  void shift(Map<Object, Object?> d, int i, String k, int by) =>
      es(d)[i][k] = (es(d)[i][k]! as int) + by;
  dir('ctr-dir-gap', (d) => shift(d, 1, 'off', 1), fix: false);
  dir('ctr-dir-overlap', (d) => shift(d, 1, 'off', -1), fix: false);
  dir('ctr-dir-first-off', (d) => shift(d, 0, 'off', 1), fix: false);
  dir('ctr-dir-tail', (d) => shift(d, 2, 'len', -1), fix: false);
  dir('ctr-dir-past-end', (d) => shift(d, 2, 'len', 1), fix: false);
  dir('ctr-dir-repeated-o', (d) => es(d)[1]['o'] = es(d)[0]['o'], fix: false);
  dir('ctr-dir-unsorted', (d) {
    final l = d['e']! as List<Object?>;
    l.insert(0, l.removeAt(1));
  }, fix: false);
  final good = plain.directory.bytes;
  add(
    'ctr-dir-loose-cbor',
    'CRYPTO-5.7-c',
    'container_dir',
    {
      'dir': _hex([0xb8, 0x02, ...good.skip(1)]),
      'plaintext_length': plain.bytes.length + 1,
    },
    'reject',
    'a map length in a longer form than needed (CRYPTO-7-a)',
  );
  add('ctr-dir-len-0', 'CRYPTO-5.7-b', 'container_dir', {
    'dir': '',
    'plaintext_length': plain.bytes.length,
  }, 'reject');
  add(
    'ctr-dir-past-plaintext',
    'CRYPTO-5.7-b',
    'container_dir',
    {'dir': _hex(good), 'plaintext_length': 3 + good.length},
    'reject',
    '4 + dir_len is beyond the plaintext',
  );
  add('ctr-dir-over-128-mib', 'CRYPTO-5.7-b', 'container_dir', {
    'dir': _hex(good),
    'plaintext_length': 134217729,
  }, 'reject');

  // ---- nested objects (CRYPTO-5.7-d)
  void nested(
    String id,
    Uint8List part,
    Uint8List objectId,
    Uint8List fk,
    int size,
    String expect, [
    String? note,
  ]) => add(
    id,
    'CRYPTO-5.7-d',
    'nested_object',
    {
      'part': _hex(part),
      'object_id': _hex(objectId),
      'fk': _hex(fk),
      'size': size,
    },
    expect,
    note,
  );

  final (fk0, part0, h0) = files[0];
  final (fk1, part1, h1) = files[1];
  nested('ok-nested', part0, h0.objectId, fk0, 50, 'accepted', 'control');
  nested('ok-nested-padded', part1, h1.objectId, fk1, 60, 'accepted');
  final (fkS, partS, hS) = await seal(
    _pattern(10, 3),
    type: ObjectType.indexSnapshot,
  );
  nested('ctr-nested-type-2', partS, hS.objectId, fkS, 10, 'reject');
  final (fkC, partC, hC) = await seal(
    _pattern(10, 4),
    type: ObjectType.container,
  );
  nested(
    'ctr-nested-container',
    partC,
    hC.objectId,
    fkC,
    10,
    'reject',
    'a container inside a container',
  );
  nested(
    'ctr-nested-two-parts',
    Uint8List.fromList(part0)..setRange(84, 88, _u32(2)),
    h0.objectId,
    fk0,
    50,
    'reject',
    'part_count = 2 in a header that is otherwise valid',
  );
  nested(
    'ctr-nested-foreign-object-id',
    part1,
    h0.objectId,
    fk1,
    60,
    'reject',
    'the nested object of another entry under this o',
  );
  nested(
    'ctr-nested-foreign-key',
    part0,
    h0.objectId,
    fk1,
    50,
    'wrong_key',
    'FK of another entry: key_commit does not match',
  );
  nested(
    'ctr-nested-size-unpadded',
    part0,
    h0.objectId,
    fk0,
    51,
    'reject',
    's differs from the length of an unpadded object',
  );
  nested(
    'ctr-nested-size-padded',
    part1,
    h1.objectId,
    fk1,
    59,
    'reject',
    'the length tail differs from s (CRYPTO-5.6-c)',
  );
  nested(
    'ctr-nested-truncated',
    Uint8List.sublistView(part0, 0, part0.length - 1),
    h0.objectId,
    fk0,
    50,
    'reject',
  );
  final (fkE, partE, hE) = files[2];
  nested('ok-nested-empty', partE, hE.objectId, fkE, 0, 'accepted');
  nested(
    'ctr-nested-empty-damaged',
    Uint8List.fromList(partE)..[partE.length - 1] ^= 1,
    hE.objectId,
    fkE,
    0,
    'reject',
    'the only segment of an empty file is still authenticated',
  );

  // ---- container caption (CRYPTO-7-f)
  final capBase = <Object, Object?>{
    'o': _pattern(16, 11),
    'k': _pattern(32, 12),
    't': 7,
    'pi': 0,
    'pc': 1,
    's': plain.bytes.length,
    'm': 1765700000000,
    'mi': ContainerFormat.captionMime,
    'h': _pattern(32, 13),
  };
  void cap(String id, Map<Object, Object?> m, [String expect = 'reject']) =>
      add(id, 'CRYPTO-7-f', 'caption_cbor', _hex(cborEncode(m)), expect);
  cap('ok-cap-container', capBase, 'accepted');
  cap('cap-container-p', {...capBase, 'p': 'a.txt'});
  cap('cap-container-pt', {...capBase, 'p': 'a.txt', 'pt': true});
  cap('cap-container-c', {...capBase, 'c': _pattern(32, 14)});
  cap('cap-container-pc-2', {...capBase, 'pc': 2});
  cap('cap-container-kw', {...capBase, 'kw': _pattern(76, 15)}..remove('k'));
}
