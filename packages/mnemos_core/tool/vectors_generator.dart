/// Test-vector generator (CRYPTO_SPEC.md section 13). Every "random" value
/// comes from [DeterministicRandom], so the output is byte-for-byte stable.
///
/// Used by `tools/gen_vectors.sh` (writes `test/vectors/*.json`) and by
/// `test/vectors_test.dart` (regenerates and compares). The TypeScript page
/// will check the same files (INVARIANTS.md rule 21).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_core/src/text/unicode_tables.g.dart';
import 'package:sodium/sodium_sumo.dart';

import 'negative_vectors.dart';

/// Plaintext pattern of object vectors: byte i = (i × 7 + seed) mod 256.
Uint8List vectorPattern(int length, int seed) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = (i * 7 + seed) & 0xff;
  }
  return out;
}

String _hex(List<int> b) => hexOf(b);

const _encoder = JsonEncoder.withIndent('  ');

/// Generates every vector file: name → JSON text.
Future<Map<String, String>> generateVectors(SodiumSumo sodium) async {
  final out = <String, Object?>{
    'kdf': _kdf(sodium),
    'padme': _padme(),
    'keys_bin': _keysBin(sodium),
    'objects': await _objects(sodium),
    'envelopes': _envelopes(sodium),
    'fk_wrapped': _fkWrapped(sodium),
    'captions': _captions(),
    'cid': await _cid(sodium),
    'link_wrap': _link(sodium),
    'recovery_key': _recovery(sodium),
    'layouts': _layouts(sodium),
    'manifest': await _manifest(sodium),
    'negative': await negativeVectors(sodium),
    'nfkc': _nfkc(),
  };
  return {for (final e in out.entries) e.key: '${_encoder.convert(e.value)}\n'};
}

CryptoPrimitives _det(SodiumSumo sodium, int seed) =>
    CryptoPrimitives(sodium, random: DeterministicRandom(seed));

Map<String, Object?> _kdf(SodiumSumo sodium) {
  final c = _det(sodium, 1);
  final parent = c.randomKey();
  try {
    return {
      'description':
          'crypto_kdf_derive_from_key(32, 1, ctx, parent) (CRYPTO-3-a)',
      'parent': _hex(parent.extractBytes()),
      'subkeys': {
        for (final ctx in [
          KdfContext.recovery,
          KdfContext.index,
          KdfContext.journal,
          KdfContext.caption,
          KdfContext.dedup,
          KdfContext.content,
          KdfContext.commit,
        ])
          ctx: () {
            final k = c.deriveKey(parent, ctx);
            try {
              return _hex(k.extractBytes());
            } finally {
              k.dispose();
            }
          }(),
      },
    };
  } finally {
    parent.dispose();
  }
}

Map<String, Object?> _padme() => {
  'description': 'padme(n) and padded total length padme(L + 8) (CRYPTO-5.6-a)',
  'padme': {
    for (final n in [
      0,
      1,
      2,
      3,
      8,
      9,
      100,
      1000,
      65537,
      1048576,
      1048577,
      123456789,
    ])
      '$n': padme(n),
  },
  'padded_total': {
    for (final l in [0, 1, 100, 1048568, 1048569, 5000000])
      '$l': paddedTotalLength(l),
  },
};

Map<String, Object?> _keysBin(SodiumSumo sodium) {
  final c = _det(sodium, 2);
  final svc = KeysService(c, opsLimit: 2, memLimitKiB: 65536);
  const password = 'тихий кот луна берег осень';
  final pwBytes = Uint8List.fromList(utf8.encode(password));
  final s = svc.create(pwBytes);
  try {
    final v1 = s.keysFile.encode();
    final mk1 = _hex(s.keyRing.master(1).extractBytes());
    final entropy1 = _hex(s.recoveryKey.entropy.extractBytes());
    const pw2 = 'new password for rotation';
    final rot = svc.rotate(
      s.keysFile,
      s.keyRing,
      Uint8List.fromList(utf8.encode(pw2)),
    );
    try {
      return {
        'description':
            'keys.bin (CRYPTO-4.3-a). Argon2id 64 MiB / 2 to keep tests fast; '
            'password_utf8 is the password as typed; the reader normalises it '
            '(NFKC, then UTF-8) before Argon2id (CRYPTO-4.1-a). The passwords '
            'of v1 and v2_rotated are already NFKC; v1_nfkc is not.',
        'v1': {
          'password_utf8': _hex(pwBytes),
          'recovery_entropy': entropy1,
          'mk': mk1,
          'keys_bin': _hex(v1),
        },
        'v2_rotated': {
          'password_utf8': _hex(utf8.encode(pw2)),
          'recovery_entropy': _hex(rot.recoveryKey.entropy.extractBytes()),
          'mk_v2': _hex(rot.newMasterKey!.extractBytes()),
          'old_keys': {'1': mk1},
          'keys_bin': _hex(rot.keysFile.encode()),
        },
        ..._keysBinNoPassword(sodium),
        ..._keysBinNfkc(sodium),
        ..._keysBinBom(sodium),
      };
    } finally {
      rot.recoveryKey.dispose();
      rot.newMasterKey!.dispose();
    }
  } finally {
    s.keyRing.dispose();
    s.recoveryKey.dispose();
  }
}

/// CRYPTO-4.1-a: a storage created from a password typed in a form that is
/// not NFKC (decomposed «й» and «ё», full-width Latin, the «ﬁ» ligature, «½»).
/// The same password in another form (NFC, as another keyboard gives it) and
/// its NFKC form open it too; the readers must normalise before Argon2id.
Map<String, Object?> _keysBinNfkc(SodiumSumo sodium) {
  final c = _det(sodium, 103);
  final svc = KeysService(c, opsLimit: 2, memLimitKiB: 65536);
  const typed = 'Ｍｎｅｍｏｓ тихи\u0438\u0306 е\u0308ж ﬁ ½';
  const otherForm = 'Ｍｎｅｍｏｓ тихий ёж ﬁ ½';
  final s = svc.create(Uint8List.fromList(utf8.encode(typed)));
  try {
    return {
      'v1_nfkc': {
        'note':
            'created from password_utf8 (not NFKC); '
            'password_other_form_utf8 (NFC) and nfkc_utf8 (its NFKC form) open it',
        'password_utf8': _hex(utf8.encode(typed)),
        'password_other_form_utf8': _hex(utf8.encode(otherForm)),
        'nfkc_utf8': _hex(passwordBytes(typed)),
        'recovery_entropy': _hex(s.recoveryKey.entropy.extractBytes()),
        'mk': _hex(s.keyRing.master(1).extractBytes()),
        'keys_bin': _hex(s.keysFile.encode()),
      },
    };
  } finally {
    s.keyRing.dispose();
    s.recoveryKey.dispose();
  }
}

/// CRYPTO-4.1-a: a password that starts with U+FEFF (BOM), once and twice
/// (pasted from a file). The BOM is part of the password: both readers keep
/// it, and the same password without it is wrong (review of #100).
Map<String, Object?> _keysBinBom(SodiumSumo sodium) {
  Map<String, Object?> one(int seed, String typed, String withoutBom) {
    final svc = KeysService(
      _det(sodium, seed),
      opsLimit: 2,
      memLimitKiB: 65536,
    );
    final s = svc.create(Uint8List.fromList(utf8.encode(typed)));
    try {
      return {
        'note':
            'password_utf8 starts with U+FEFF; '
            'without_bom_utf8 must not open it',
        'password_utf8': _hex(utf8.encode(typed)),
        'nfkc_utf8': _hex(passwordBytes(typed)),
        'without_bom_utf8': _hex(utf8.encode(withoutBom)),
        'recovery_entropy': _hex(s.recoveryKey.entropy.extractBytes()),
        'mk': _hex(s.keyRing.master(1).extractBytes()),
        'keys_bin': _hex(s.keysFile.encode()),
      };
    } finally {
      s.keyRing.dispose();
      s.recoveryKey.dispose();
    }
  }

  return {
    'v1_bom': one(104, '\ufeffтихий вечер ﬁ', 'тихий вечер ﬁ'),
    'v1_bom2': one(105, '\ufeff\ufeffquiet evening', '\ufeffquiet evening'),
  };
}

/// CRYPTO-4.1-f, CRYPTO-4.2-e, CRYPTO-4.3-g: a storage created without a
/// password (flags pw_unset | rk_unseen), then the same storage after its
/// first password (pw_unset cleared, rk_unseen kept). The recovery entropy
/// is written only for the vectors; the app never shows or keeps it.
Map<String, Object?> _keysBinNoPassword(SodiumSumo sodium) {
  final c = _det(sodium, 102);
  final svc = KeysService(c, opsLimit: 2, memLimitKiB: 65536);
  final s = svc.create();
  try {
    const pw = 'first password set later';
    final pwBytes = Uint8List.fromList(utf8.encode(pw));
    final withPw = svc.changePassword(s.keysFile, s.keyRing, pwBytes);
    final mk = s.keyRing.master(1);
    final entropy = _hex(s.recoveryKey.entropy.extractBytes());
    // Review of PR 64, minor 9: pw_unset without rk_unseen (no app makes
    // it, every reader takes it as it is), sealed by hand per CRYPTO-4.3-e:
    // keys_mac = BLAKE2b-256(mac input, key = KDF(MK, "mnms_kbf")).
    final unsetSeen = _withFlags(s.keysFile, KeysFormat.flagPwUnset);
    final kbk = c.deriveKey(mk, KdfContext.keysMac);
    final Uint8List unsetSeenMac;
    try {
      unsetSeenMac = c.blake2b(unsetSeen.macInput(), key: kbk);
    } finally {
      kbk.dispose();
    }
    // The flags byte changed, keys_mac left as it was: the file parses,
    // MK opens, keys_mac fails (CRYPTO-4.3-e, CRYPTO-4.3-g).
    Uint8List flipped(KeysFile f, int flags) =>
        _withFlags(f, flags).withMac(f.keysMac).encode();
    return {
      'v1_no_password': {
        'flags': s.keysFile.flags,
        'recovery_entropy': entropy,
        'mk': _hex(mk.extractBytes()),
        'keys_bin': _hex(s.keysFile.encode()),
      },
      'v1_password_set': {
        'flags': withPw.flags,
        'password_utf8': _hex(pwBytes),
        'mk': _hex(mk.extractBytes()),
        'keys_bin': _hex(withPw.encode()),
      },
      'v1_pw_unset_rk_seen': {
        'flags': KeysFormat.flagPwUnset,
        'recovery_entropy': entropy,
        'mk': _hex(mk.extractBytes()),
        'keys_bin': _hex(unsetSeen.withMac(unsetSeenMac).encode()),
      },
      'flag_flipped': [
        {
          'note': 'v1_password_set with rk_unseen cleared (2 -> 0)',
          'flags': 0,
          'password_utf8': _hex(pwBytes),
          'keys_bin': _hex(flipped(withPw, 0)),
          'expect': 'keys_mac',
        },
        {
          'note': 'v1_no_password with pw_unset cleared (3 -> 2)',
          'flags': KeysFormat.flagRkUnseen,
          'recovery_entropy': entropy,
          'keys_bin': _hex(flipped(s.keysFile, KeysFormat.flagRkUnseen)),
          'expect': 'keys_mac',
        },
      ],
    };
  } finally {
    s.keyRing.dispose();
    s.recoveryKey.dispose();
  }
}

/// [f] with other flags (keys_mac as it was).
KeysFile _withFlags(KeysFile f, int flags) => KeysFile(
  storageId: f.storageId,
  currentKeyVersion: f.currentKeyVersion,
  opsLimit: f.opsLimit,
  memLimitKiB: f.memLimitKiB,
  salt: f.salt,
  wrapPw: f.wrapPw,
  wrapRk: f.wrapRk,
  oldKeys: f.oldKeys,
  keysMac: f.keysMac,
  flags: flags,
);

Future<List<Object?>> _objects(SodiumSumo sodium) async {
  const mib = 1048576;
  final cases = <(String, ObjectType, bool, int, int?)>[
    ('empty file', ObjectType.file, false, 0, null),
    ('small file', ObjectType.file, false, 100, null),
    ('small padded file', ObjectType.file, true, 100, null),
    ('exactly 1 MiB', ObjectType.file, false, mib, null),
    ('two segments, padded', ObjectType.file, true, mib + 5, null),
    ('snapshot (always padded)', ObjectType.indexSnapshot, false, 3000, null),
    // CRYPTO-5.6-b: final segment of 3 bytes, tail split 5 + 3.
    ('split padding tail', ObjectType.file, true, mib - 20, mib + 3),
    // CRYPTO-9-b: a mirror map batch, always padded like every non-file.
    ('mirror map (type 8)', ObjectType.mirrorMap, false, 500, null),
    ('journal block (type 4)', ObjectType.journalBlock, false, 700, null),
  ];
  final out = <Object?>[];
  var seed = 100;
  for (final (name, type, padded, length, override) in cases) {
    final c = _det(sodium, seed++);
    final fk = c.randomKey();
    try {
      final v = await _objectVector(
        c,
        fk,
        name: name,
        type: type,
        padded: padded,
        data: vectorPattern(length, seed),
        seed: seed,
        totalLengthOverride: override,
      );
      out.add(v.json);
    } finally {
      fk.dispose();
    }
  }
  out.addAll(await _container(sodium));
  return out;
}

/// One encrypted object as a vector (CRYPTO_SPEC.md 13): header, last
/// segment and hash of the whole part; the part itself when small.
Future<({Map<String, Object?> json, Uint8List part, ObjectHeader header})>
_objectVector(
  CryptoPrimitives c,
  SecureKey fk, {
  required String name,
  required ObjectType type,
  required bool padded,
  required Uint8List data,
  int? seed,
  int? totalLengthOverride,
}) async {
  final enc = ObjectEncryptor(c);
  final header = enc.newHeader(fk: fk, type: type, padded: padded);
  final parts = <BytesBuilder>[];
  await for (final p in enc.encrypt(
    fk: fk,
    header: header,
    dataLength: data.length,
    data: Stream.value(data),
    totalLengthOverride: totalLengthOverride,
  )) {
    while (parts.length <= p.partIndex) {
      parts.add(BytesBuilder());
    }
    parts[p.partIndex].add(p.bytes);
  }
  final part = parts.single.takeBytes();
  final layout = ObjectLayout(
    totalLengthOverride ??
        ObjectEncryptor.totalLengthFor(data.length, padded: header.padded),
  );
  final lastSeg = Uint8List.sublistView(
    part,
    layout.chunkOffsetInPart(layout.lastChunk),
  );
  return (
    json: <String, Object?>{
      'name': name,
      'fk': _hex(fk.extractBytes()),
      'type': type.code,
      'padded': header.padded,
      'data_length': data.length,
      'data_pattern_seed': ?seed,
      'total_length': layout.totalLength,
      'part_header': _hex(part.sublist(0, 96)),
      'commitment': _hex(header.keyCommit),
      'part_length': part.length,
      'part_blake2b': _hex(c.blake2b(part)),
      'last_segment': _hex(lastSeg),
      if (part.length <= 4096) 'part': _hex(part),
    },
    part: part,
    header: header,
  );
}

/// A container of three files (CRYPTO-5.7-b…d): unpadded, padded, and one
/// over 1 MiB that crosses the boundary of the container's segment 0. The
/// nested objects are ordinary file vectors (a file of a container shared
/// on its own is read like any file, CRYPTO-11-c); the container vector
/// gives its directory and the names of its nested objects instead of a
/// data pattern: plaintext = `dir_len(u32) || dir || nested parts`.
Future<List<Object?>> _container(SodiumSumo sodium) async {
  const mib = 1048576;
  final out = <Object?>[];
  final items = <(ContainerItem, Uint8List)>[];
  final names = <String>[];
  // The second one is a hidden file (`hd`, CRYPTO-7-g).
  final files = <(String, bool, int, String?, Uint8List?, bool)>[
    ('container file: small', false, 700, 'Фото/IMG_0001.jpg', null, false),
    (
      'container file: padded',
      true,
      3000,
      'b.txt',
      vectorPattern(32, 41),
      true,
    ),
    ('container file: over 1 MiB', false, mib + 777, null, null, false),
  ];
  var seed = 140;
  for (final (name, padded, length, path, cid, hidden) in files) {
    final c = _det(sodium, seed++);
    final fk = c.randomKey();
    try {
      final v = await _objectVector(
        c,
        fk,
        name: name,
        type: ObjectType.file,
        padded: padded,
        data: vectorPattern(length, seed),
        seed: seed,
      );
      out.add(v.json);
      names.add(name);
      items.add((
        ContainerItem(
          objectId: v.header.objectId,
          fk: fk.extractBytes(),
          len: v.part.length,
          size: length,
          mtime: 1765700000000 + items.length,
          mime: 'application/octet-stream',
          path: path,
          cid: cid,
          hidden: hidden,
        ),
        v.part,
      ));
    } finally {
      fk.dispose();
    }
  }
  final c = _det(sodium, seed);
  final plain = ContainerPlaintext.assemble(c, items);
  final fk = c.randomKey();
  try {
    final v = await _objectVector(
      c,
      fk,
      name: 'container (type 7)',
      type: ObjectType.container,
      padded: true,
      data: plain.bytes,
    );
    out.add({
      ...v.json,
      'container': {
        'dir': _hex(plain.directory.bytes),
        'nested': names,
        'entries': [
          for (final e in plain.entries)
            {'off': e.off, 'len': e.len, 'size': e.size, 'hidden': e.hidden},
        ],
      },
    });
  } finally {
    fk.dispose();
  }
  return out;
}

Map<String, Object?> _envelopes(SodiumSumo sodium) {
  final c = _det(sodium, 3);
  final ring = KeyRing(c, currentVersion: 2)
    ..addMaster(1, c.randomKey())
    ..addMaster(2, c.randomKey());
  try {
    final codec = EnvelopeCodec(c, ring);
    final objectId = c.randomBytes(16);
    final storageId = c.randomBytes(16);
    final capPlain = vectorPattern(40, 1);
    final jrnPayload = vectorPattern(300, 2);
    return {
      'description': 'Envelopes (CRYPTO-6-a, 6-b, 6-c); current key_version 2',
      'mk': {
        '1': _hex(ring.master(1).extractBytes()),
        '2': _hex(ring.master(2).extractBytes()),
      },
      'caption': {
        'object_id': _hex(objectId),
        'part_index': 3,
        'payload': _hex(capPlain),
        'text': codec.sealCaption(
          objectId: objectId,
          partIndex: 3,
          plaintext: capPlain,
        ),
      },
      'journal': {
        'storage_id': _hex(storageId),
        'payload': _hex(jrnPayload),
        'text': codec.sealJournal(
          storageId: storageId,
          channelEpoch: 0,
          payload: jrnPayload,
        ),
      },
      // CRYPTO-6-d: the channel epoch is in the AD.
      'journal_epoch_3': {
        'storage_id': _hex(storageId),
        'channel_epoch': 3,
        'payload': _hex(jrnPayload),
        'text': codec.sealJournal(
          storageId: storageId,
          channelEpoch: 3,
          payload: jrnPayload,
        ),
      },
    };
  } finally {
    ring.dispose();
  }
}

Map<String, Object?> _fkWrapped(SodiumSumo sodium) {
  final c = _det(sodium, 4);
  final ring = KeyRing(c, currentVersion: 1)..addMaster(1, c.randomKey());
  final fk = c.randomKey();
  try {
    final objectId = c.randomBytes(16);
    return {
      'description': 'fk_wrapped (CRYPTO-9-a "snap", CRYPTO-9-b "mmap")',
      'mk': _hex(ring.master(1).extractBytes()),
      'fk': _hex(fk.extractBytes()),
      'object_id': _hex(objectId),
      for (final t in [ObjectType.indexSnapshot, ObjectType.mirrorMap])
        t == ObjectType.indexSnapshot ? 'snap' : 'mmap': _hex(
          wrapObjectKey(
            crypto: c,
            keys: ring,
            type: t,
            objectId: objectId,
            fk: fk,
          ),
        ),
    };
  } finally {
    fk.dispose();
    ring.dispose();
  }
}

Map<String, Object?> _captions() {
  final objectId = vectorPattern(16, 9);
  Caption cap(String? path, {Uint8List? cid, bool hidden = false}) => Caption(
    partHash: Uint8List.fromList(List.filled(32, 0xab)),
    objectId: objectId,
    type: ObjectType.file,
    partIndex: 1,
    partCount: 2,
    size: 3000000000,
    mtime: 1765700000123,
    mime: 'video/mp4',
    fk: vectorPattern(32, 3),
    cid: cid,
    path: path,
    hidden: hidden,
  );
  final longPath = '${'Папка с длинным именем/' * 30}видео.mp4';
  return {
    'description': 'Caption CBOR (CRYPTO-7-a, 7-b, 7-c, 7-e, 7-f, 7-g)',
    // CRYPTO-7-e: mtime at both limits (±8.64e15 ms); one more is refused.
    'mtime_limits': {
      'max_ms': maxUserDateMs,
      'at_max': _hex(
        Caption(
          partHash: Uint8List.fromList(List.filled(32, 0xab)),
          objectId: objectId,
          type: ObjectType.file,
          partIndex: 0,
          partCount: 1,
          size: 1,
          mtime: maxUserDateMs,
          mime: 'text/plain',
          fk: vectorPattern(32, 3),
        ).encode(),
      ),
      'at_min': _hex(
        Caption(
          partHash: Uint8List.fromList(List.filled(32, 0xab)),
          objectId: objectId,
          type: ObjectType.file,
          partIndex: 0,
          partCount: 1,
          size: 1,
          mtime: -maxUserDateMs,
          mime: 'text/plain',
          fk: vectorPattern(32, 3),
        ).encode(),
      ),
    },
    'with_cid': _hex(
      cap('Видео/2026/отпуск.mp4', cid: vectorPattern(32, 4)).encode(),
    ),
    'without_cid': _hex(cap('a.mp4').encode()),
    'truncated_path': {
      'full_path': longPath,
      'cbor': _hex(cap(longPath, cid: vectorPattern(32, 4)).encode()),
    },
    // CRYPTO-7-g: `hd`, with a path, without one and with a cut one.
    'hidden': _hex(
      cap(
        'Личное/2026/скан.mp4',
        cid: vectorPattern(32, 4),
        hidden: true,
      ).encode(),
    ),
    'hidden_without_path': _hex(cap(null, hidden: true).encode()),
    'hidden_truncated_path': _hex(
      cap(longPath, cid: vectorPattern(32, 4), hidden: true).encode(),
    ),
    // CRYPTO-7-f: a container caption has k, one part, no p, pt and c.
    'container': _hex(
      Caption(
        partHash: Uint8List.fromList(List.filled(32, 0xab)),
        objectId: objectId,
        type: ObjectType.container,
        partIndex: 0,
        partCount: 1,
        size: 1052000,
        mtime: 1765700000000,
        mime: ContainerFormat.captionMime,
        fk: vectorPattern(32, 6),
      ).encode(),
    ),
    'snapshot': _hex(
      Caption(
        partHash: Uint8List.fromList(List.filled(32, 0xab)),
        objectId: objectId,
        type: ObjectType.indexSnapshot,
        partIndex: 0,
        partCount: 1,
        size: 4096,
        // SYNC-6.1-a: m = created_at × 1000, mi = application/octet-stream.
        mtime: 1765700000000,
        mime: 'application/octet-stream',
        fkWrapped: vectorPattern(76, 5),
      ).encode(),
    ),
  };
}

Future<Map<String, Object?>> _cid(SodiumSumo sodium) async {
  final c = _det(sodium, 5);
  final ring = KeyRing(c, currentVersion: 1)..addMaster(1, c.randomKey());
  try {
    final data = vectorPattern(5000, 6);
    return {
      'description': 'cid = BLAKE2b-256(key = DupK, data) (CRYPTO-8-a)',
      'mk_v1': _hex(ring.master(1).extractBytes()),
      'data_length': 5000,
      'data_pattern_seed': 6,
      'cid': _hex(await contentId(c, ring, Stream.value(data))),
    };
  } finally {
    ring.dispose();
  }
}

Map<String, Object?> _link(SodiumSumo sodium) {
  final c = _det(sodium, 6);
  final mfk = c.randomKey();
  try {
    final params = LinkKdfParams(
      salt: c.randomBytes(16),
      opsLimit: 2,
      memLimitKiB: 65536,
    );
    const password = 'пароль ссылки 2026';
    final wrapped = wrapLinkKey(
      crypto: c,
      password: Uint8List.fromList(utf8.encode(password)),
      params: params,
      invite: 'invite-hash-example',
      msgId: 504,
      manifestKey: mfk,
    );
    // CRYPTO-11-b: a link password typed in a form that is not NFKC; the
    // KDF input normalises it (review of #100), so every form opens it.
    const typed = '\ufeffＳｈａｒｅ тихи\u0438\u0306 ﬁ';
    const otherForm = '\ufeffＳｈａｒｅ тихий ﬁ';
    final wrappedTyped = wrapLinkKey(
      crypto: c,
      password: Uint8List.fromList(utf8.encode(typed)),
      params: params,
      invite: 'invite-hash-example',
      msgId: 504,
      manifestKey: mfk,
    );
    return {
      'description':
          'Password link wrap (CRYPTO-11-b) and link fragments (SHARE-5.1-a)',
      'nfkc': {
        'note':
            'wrapped from password_utf8 (not NFKC, leading U+FEFF); '
            'password_other_form_utf8 and nfkc_utf8 open it, '
            'without_bom_utf8 does not',
        'password_utf8': _hex(utf8.encode(typed)),
        'password_other_form_utf8': _hex(utf8.encode(otherForm)),
        'nfkc_utf8': _hex(passwordBytes(typed)),
        'without_bom_utf8': _hex(utf8.encode(typed.substring(1))),
        'wrapped': _hex(wrappedTyped),
      },
      'password_utf8': _hex(utf8.encode(password)),
      'salt': _hex(params.salt),
      'opslimit': 2,
      'memlimit_kib': 65536,
      'invite': 'invite-hash-example',
      'msg_id': 504,
      'mfk': _hex(mfk.extractBytes()),
      'wrapped': _hex(wrapped),
      // SHARE-5.1-a: the ready fragments (after `#`) of both link kinds.
      'fragment_k': ShareLinkFragment.plain(
        invite: 'invite-hash-example',
        msgId: 504,
        manifestKey: mfk.extractBytes(),
      ).encode(),
      'fragment_p': ShareLinkFragment.password(
        invite: 'invite-hash-example',
        msgId: 504,
        password: PasswordLinkPart(params, wrapped),
      ).encode(),
    };
  } finally {
    mfk.dispose();
  }
}

/// NFKC with the pinned Unicode 15.1 tables (CRYPTO-4.1-a, CRYPTO-11-b):
/// every code point with a decomposition or a combining class, in runs of
/// 32, then mixed strings of starters, marks, Hangul and compatibility
/// characters from a fixed pseudo-random sequence. The web page compares
/// its own NFKC (web/src/format/nfkc.ts) with these outputs.
Map<String, Object?> _nfkc() {
  final cps = <int>{};
  final tables = [cccTable, canonicalTable, compatTable];
  for (final t in tables) {
    for (final e in t.split(';')) {
      if (e.isNotEmpty) cps.add(int.parse(e.split(':').first, radix: 16));
    }
  }
  final sorted = cps.toList()..sort();
  final cases = <Map<String, String>>[];
  void add(String s) => cases.add({'in': s, 'out': nfkc(s)});
  for (var i = 0; i < sorted.length; i += 32) {
    add(
      String.fromCharCodes(
        sorted.sublist(i, i + 32 < sorted.length ? i + 32 : sorted.length),
      ),
    );
  }
  // Fixed linear congruential sequence: the same strings every run.
  var x = 12345;
  int next(int n) {
    x = (x * 1103515245 + 12345) & 0x7fffffff;
    return x % n;
  }

  final pool = [
    ...sorted,
    for (var c = 0x41; c <= 0x5a; c++) c,
    for (var c = 0x430; c <= 0x44f; c++) c,
    0x1100, 0x1161, 0x11a8, 0xac00, 0xd7a3, 0x20, 0x1f600, //
  ];
  for (var i = 0; i < 300; i++) {
    add(
      String.fromCharCodes([
        for (var j = 0; j < 1 + next(8); j++) pool[next(pool.length)],
      ]),
    );
  }
  for (final s in [
    '',
    'пароль ссылки 2026',
    'ﬁ ① ㎏ Ⅻ ｶﾞ ﾊﾟ',
    'e\u0301\u0323 \u1e0b\u0323 q\u0307\u0323',
    '\u1100\u1161\u11a8 \uac00\u11a8',
    'Å Å Å',
    '\u0344 \u0f73 \u2126',
  ]) {
    add(s);
  }
  return {
    'description':
        'NFKC with the pinned Unicode $unicodeTablesVersion tables '
        '(CRYPTO-4.1-a, CRYPTO-11-b): in -> out',
    'unicode_version': unicodeTablesVersion,
    'cases': cases,
  };
}

/// The share manifest (SHARE-4-a): CBOR of a manifest with every optional
/// field and the type-5 object sealed with `FK = MfK`.
Future<Map<String, Object?>> _manifest(SodiumSumo sodium) async {
  final c = _det(sodium, 8);
  final mfk = c.randomKey();
  try {
    final full = ShareManifest(
      kind: 'folder',
      title: 'Отпуск 2026',
      created: 1765700000000,
      updated: 1765700500000,
      expires: 1768300000, // Unix seconds (SHARING_SPEC.md 4.1)
      live: true,
      owner: 'Анна',
      note: 'Фото с моря',
      allowSave: true,
      entries: [
        ManifestEntry(
          path: 'Пляж/IMG_0001.jpg',
          size: 3000000,
          mime: 'image/jpeg',
          mtime: 1765600000000,
          fk: vectorPattern(32, 40),
          objectId: vectorPattern(16, 41),
          msgs: [501],
          hashes: [vectorPattern(32, 42)],
          thumb: 17,
          thumbPack: 0,
          media: const ManifestMedia(
            width: 4000,
            height: 3000,
            takenAt: -86400000,
          ),
        ),
        ManifestEntry(
          path: 'Пляж/VID_0002.mp4',
          size: 2200000000,
          mime: 'video/mp4',
          mtime: 1765600100000,
          fk: vectorPattern(32, 43),
          objectId: vectorPattern(16, 44),
          msgs: [502, 503, 504],
          hashes: [
            vectorPattern(32, 45),
            vectorPattern(32, 46),
            vectorPattern(32, 47),
          ],
          media: const ManifestMedia(durationMs: 61500),
        ),
      ],
      thumbPacks: [
        ManifestPack(
          objectId: vectorPattern(16, 48),
          fk: vectorPattern(32, 49),
          size: 12000,
          msgs: [505],
          hashes: [vectorPattern(32, 50)],
        ),
      ],
    );
    final minimal = ShareManifest(
      kind: 'file',
      title: 'a.txt',
      created: 0,
      live: false,
      allowSave: false,
      entries: [
        ManifestEntry(
          path: 'a.txt',
          size: 0,
          mime: 'text/plain',
          mtime: 0,
          fk: vectorPattern(32, 51),
          objectId: vectorPattern(16, 52),
          msgs: [7],
          hashes: [vectorPattern(32, 53)],
        ),
      ],
    );
    final part = await sealManifestObject(
      gzip: portableGzip,
      crypto: c,
      mfk: mfk,
      manifest: full,
    );
    return {
      'description':
          'Share manifest (SHARE-4-a): deterministic CBOR (before gzip) and '
          'the type-5 object of one part sealed with FK = MfK. gzip output '
          'is not compared: a reader opens the part, gunzips one member and '
          'compares the CBOR.',
      'full_cbor': _hex(full.encodeCbor()),
      'minimal_cbor': _hex(minimal.encodeCbor()),
      'mfk': _hex(mfk.extractBytes()),
      'object_part': _hex(part),
    };
  } finally {
    mfk.dispose();
  }
}

Map<String, Object?> _recovery(SodiumSumo sodium) {
  final c = _det(sodium, 7);
  final cases = <Uint8List>[
    Uint8List(32),
    Uint8List.fromList(List.filled(32, 0xff)),
    Uint8List.fromList(List.filled(32, 0x7f)),
    c.randomBytes(32),
  ];
  return {
    'description': 'Recovery key: 256-bit entropy <-> 24 BIP39 English words (CRYPTO-4.2-a)',
    'cases': [
      for (final e in cases)
        () {
          final rk = RecoveryKey.fromEntropyForVectors(c, e);
          try {
            return {'entropy': _hex(e), 'words': rk.toWords().join(' ')};
          } finally {
            rk.dispose();
          }
        }(),
    ],
  };
}

/// Plaintext layouts that are not encrypted objects by themselves: packs,
/// journal blocks, mirror map batches and the mirror folder layout. gzip
/// output is not compared (SYNC-4.4-z), so the uncompressed bytes are given;
/// readers gunzip a single member before them (6.1).
Map<String, Object?> _layouts(SodiumSumo sodium) {
  final id1 = vectorPattern(16, 21);
  final id2 = vectorPattern(16, 22);
  final thumb = BytesBuilder()
    ..add(id1)
    ..add(_u32(3))
    ..add([0xff, 0xd8, 0xff])
    ..add(id2)
    ..add(_u32(0));
  final block = [
    KnownOp('node.create', {
      'node_id': id1,
      'parent_id': null,
      'kind': 1,
      'name': 'Фото',
      'modified_at': -86400000,
    }),
    KnownOp('node.rename', {'node_id': id1, 'name': 'Фото 2026'}),
  ];
  final entries = [
    MirrorEntry(
      origMsg: 5,
      origDate: 1765700000,
      kind: MirrorKind.service,
      loc: 'meta/5-keys.bin',
    ),
    MirrorEntry(
      origMsg: 6,
      origDate: 1765700001,
      kind: MirrorKind.journal,
      loc: 'journal/6.mnj',
    ),
    MirrorEntry(
      origMsg: 7,
      origDate: 1765700002,
      kind: MirrorKind.part,
      loc: 'objects/${hexOf(id1)}/0.mnm',
    ),
    MirrorEntry(
      origMsg: 8,
      origDate: 1765700003,
      kind: MirrorKind.part,
      loc: 41,
    ),
    MirrorEntry(
      origMsg: 9,
      origDate: 1765700004,
      kind: MirrorKind.part,
      loc: null,
    ),
  ];
  final batch = MirrorMapBatch(mirrorId: id2, n: 0, epoch: 1, entries: entries);
  final docs = [
    ChannelEntry(id: 6, date: 0, text: '${EnvelopeFormat.journalPrefix}AAAA'),
    ChannelEntry(id: 10, date: 0, text: 'Mnemos storage'),
    ChannelEntry(id: 5, date: 0, fileName: 'keys.bin'),
    ChannelEntry(id: 7, date: 0, fileName: partFileName(id1, 0)),
    ChannelEntry(id: 11, date: 0, fileName: '../evil'),
  ];
  return {
    'description':
        'Uncompressed layouts: thumb pack (CRYPTO-5.5), text pack and journal '
        'block (SYNC-7.3-a, 4.4), mirror map batch (SYNC-12.2-a), mirror '
        'record of dates (SYNC-12.2-d, sealed: CRYPTO-9-c), mirror '
        'folder paths (SYNC-12.3-a) and part file names',
    'thumb_pack': {
      'entries': [
        {'thumb_id': _hex(id1), 'image': 'ffd8ff'},
        {'thumb_id': _hex(id2), 'image': ''},
      ],
      'plaintext': _hex(thumb.takeBytes()),
    },
    'text_pack': {
      'entries': [
        {'object_id': _hex(id1), 'text': 'заметка'},
        {'object_id': _hex(id2), 'text': ''},
      ],
      'cbor': _hex(
        cborEncode([
          [id1, 'заметка'],
          [id2, ''],
        ]),
      ),
    },
    'journal_block': {
      'cbor': _hex(cborEncode([for (final o in block) o.toCbor()])),
      'op_types': [for (final o in block) o.type],
    },
    'mirror_map_batch': {
      'mirror_id': _hex(id2),
      'n': 0,
      'epoch': 1,
      'cbor': _hex(batch.encode()),
    },
    'mirror_dates': _mirrorDates(sodium),
    'mirror_paths': [
      for (final e in docs)
        {
          'id': e.id,
          'text': e.text,
          'file_name': e.fileName,
          'path': DiskMirrorStore.pathFor(e),
        },
    ],
    'part_file_name': {
      'object_id': _hex(id1),
      'part_index': 12,
      'name': partFileName(id1, 12),
    },
  };
}

/// CRYPTO-9-c, SYNC-12.2-d: a record of dates of a mirror, and texts a reader
/// takes for absent.
Map<String, Object?> _mirrorDates(SodiumSumo sodium) {
  final c = _det(sodium, 16);
  final ring = KeyRing(c, currentVersion: 2)
    ..addMaster(1, c.randomKey())
    ..addMaster(2, c.randomKey());
  try {
    final mirrorId = c.randomBytes(16);
    final part = partFileName(vectorPattern(16, 21), 0);
    final sources = [
      (5, 1765700000, MirrorKind.service, null, 'keys.bin'),
      (6, 1765700001, MirrorKind.journal, 'μj1:AAAA', null),
      (7 << 20, 1765700002, MirrorKind.part, null, part),
    ];
    final rows = [
      for (final (id, date, kind, text, name) in sources)
        (id: id, date: date, kind: kind, mark: mirrorMark(c, text, name)),
    ];
    final text = sealMirrorDates(
      crypto: c,
      keys: ring,
      mirrorId: mirrorId,
      epoch: 3,
      rows: rows,
    );
    String seal(Object? content, {String ad = 'mdat'}) => envelopeToText(
      mirrorDatesPrefix,
      sealEnvelope(
        crypto: c,
        key: ring.indexKey(2),
        keyVersion: 2,
        plaintext: padJournalPayload(cborEncode(content)),
        ad: Uint8List.fromList([...utf8.encode(ad), ..._u32(2)]),
      ),
    );
    List<Object?> row([int id = 6, int date = 1, int kind = 2, int h = 8]) => [
      id,
      date,
      kind,
      Uint8List(h),
    ];
    Map<String, Object?> content([Map<String, Object?> other = const {}]) => {
      'v': 1,
      'mirror': mirrorId,
      'epoch': 3,
      'e': [row()],
      ...other,
    };
    final bad = <String, String>{
      'other AD label': seal(content(), ad: 'mmap'),
      'v is 2': seal(content({'v': 2})),
      'unknown key': seal(content({'zz': 1})),
      'mirror of 15 bytes': seal(content({'mirror': Uint8List(15)})),
      'negative epoch': seal(content({'epoch': -1})),
      'no rows': seal(content({'e': <Object?>[]})),
      '101 rows': seal(
        content({
          'e': [for (var i = 1; i <= 101; i++) row(i, 1, 2, 8)],
        }),
      ),
      'ids not ascending': seal(
        content({
          'e': [row(7), row()],
        }),
      ),
      'an id twice': seal(
        content({
          'e': [row(), row()],
        }),
      ),
      'id 0': seal(
        content({
          'e': [row(0)],
        }),
      ),
      'negative date': seal(
        content({
          'e': [row(6, -1)],
        }),
      ),
      'kind 4': seal(
        content({
          'e': [row(6, 1, 4)],
        }),
      ),
      'h of 7 bytes': seal(
        content({
          'e': [row(6, 1, 2, 7)],
        }),
      ),
      'row of 3': seal(
        content({
          'e': [row().sublist(0, 3)],
        }),
      ),
      'journal prefix': text.replaceFirst(
        mirrorDatesPrefix,
        EnvelopeFormat.journalPrefix,
      ),
      'cut short': text.substring(0, text.length - 4),
    };
    return {
      'mk': {
        for (final v in [1, 2]) '$v': _hex(ring.master(v).extractBytes()),
      },
      'mirror_id': _hex(mirrorId),
      'epoch': 3,
      'key_version': 2,
      'rows': [
        for (final (i, (id, date, kind, text, name)) in sources.indexed)
          {
            'id': id,
            'date': date,
            'kind': kind.code,
            'text': text,
            'file_name': name,
            'h': rows[i].mark,
          },
      ],
      'text': text,
      'path': mirrorDatesPath(c, text),
      'negative': [
        for (final MapEntry(:key, :value) in bad.entries)
          {'id': key, 'text': value},
      ],
    };
  } finally {
    ring.dispose();
  }
}

/// Big-endian u32, as in CRYPTO_SPEC.md.
Uint8List _u32(int v) => (ByteData(4)..setUint32(0, v)).buffer.asUint8List();
