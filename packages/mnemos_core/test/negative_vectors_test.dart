/// Negative vectors (CRYPTO_SPEC.md section 13, `negative.json`): every
/// input is refused with the expected outcome. The web page runs the same
/// file (web/test/format/negative.test.ts).
///
/// Rules covered: CRYPTO-4.3-b, CRYPTO-5.1-a, CRYPTO-5.3-b, CRYPTO-5.6-e,
/// CRYPTO-5.7-b, CRYPTO-5.7-c, CRYPTO-5.7-d,
/// CRYPTO-6-a, CRYPTO-6-b, CRYPTO-6-c, CRYPTO-6-d, CRYPTO-7-a, CRYPTO-7-f,
/// SYNC-4.2-u, SYNC-4.4-a, SHARE-4-a, SHARE-4-b, SHARE-5.1-a.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'support/crypto_env.dart';

Uint8List _h(Object? s) => hexDecode(s! as String);

/// Maps an exception to the outcome names of `negative.json`.
String _outcomeOf(Object e) => switch (e) {
  NeedsNewerVersionException() => 'needs_newer',
  WrongKeyException() => 'wrong_key',
  MnemosCryptoException() || RecordFormatException() => 'reject',
  _ => 'unexpected ${e.runtimeType}: $e',
};

Future<String> _outcome(Future<void> Function() f) async {
  try {
    await f();
    return 'accepted';
  } on Object catch (e) {
    return _outcomeOf(e);
  }
}

void main() {
  setUpAll(initCrypto);

  final file = jsonDecode(
    File('test/vectors/negative.json').readAsStringSync(),
  ) as Map<String, Object?>;
  final ctx = (file['context']! as Map).cast<String, Object?>();
  final vectors = (file['vectors']! as List).cast<Map<String, Object?>>();

  test('negative vectors have unique ids and known kinds', () {
    final ids = {for (final v in vectors) v['id']};
    expect(ids.length, vectors.length);
    expect(vectors.length, greaterThan(150));
  });

  for (final v in vectors) {
    final id = v['id']! as String;
    test('${v['rule']} $id → ${v['expect']}', () async {
      final got = await _run(v['kind']! as String, v['input'], ctx);
      expect(got, v['expect'], reason: v['note'] as String?);
    });
  }
}

Future<String> _run(
  String kind,
  Object? input,
  Map<String, Object?> ctx,
) async {
  switch (kind) {
    case 'base64url':
      return _outcome(() async => decodeBase64UrlStrict(input! as String));
    case 'cbor':
      return _outcome(() async => cborDecode(_h(input)));
    case 'caption_cbor':
      return _outcome(() async => Caption.decode(_h(input)));
    case 'caption_text':
      final ring = _ring(ctx);
      try {
        return await _outcome(() async {
          final plain = EnvelopeCodec(crypto, ring).openCaption(
            input! as String,
            objectId: _h(ctx['object_id']),
            partIndex: ctx['part_index']! as int,
            minKeyVersion: 1,
          );
          Caption.decode(plain);
        });
      } finally {
        ring.dispose();
      }
    case 'part_header':
      return _outcome(() async => PartHeader.decode(_h(input)));
    case 'layout':
      final m = (input! as Map).cast<String, Object?>();
      return _outcome(
        () async => ObjectLayout.fromParts(
          m['part_count']! as int,
          m['last_part_length']! as int,
        ),
      );
    case 'object':
      final m = (input! as Map).cast<String, Object?>();
      final part = _h(m['part']);
      final fk = crypto.secureCopy(_h(m['fk']));
      try {
        return await _outcome(() async {
          final want = m['part_hash'];
          if (want != null && hexOf(crypto.blake2b(part)) != want) {
            throw const IntegrityException('part_hash differs');
          }
          final r = await ObjectReader.open(
            crypto: crypto,
            fk: fk,
            source: MemoryPartSource([part]),
            dataLength: m['data_length']! as int,
            partCount: 1,
          );
          try {
            await r.readAll().drain<void>();
          } finally {
            r.close();
          }
        });
      } finally {
        fk.dispose();
      }
    case 'journal_text':
      return _journal(input! as String, ctx);
    case 'op':
      return _outcome(() async {
        final op = Op.fromCbor(cborDecode(_h(input)));
        if (op is UnknownOp) throw const MalformedDataException('unknown op');
      }).then((o) => o == 'reject' ? 'not_understood' : o);
    case 'keys_bin':
      return _outcome(() async => KeysFile.parse(_h(input)));
    case 'manifest_cbor':
      return _outcome(() async => ShareManifest.decodeCbor(_h(input)));
    case 'manifest_object':
      final m = (input! as Map).cast<String, Object?>();
      final mfk = crypto.secureCopy(_h(m['mfk']));
      try {
        return await _outcome(
          () =>
              openManifestObject(crypto: crypto, mfk: mfk, part: _h(m['part'])),
        );
      } finally {
        mfk.dispose();
      }
    case 'link_fragment':
      return _outcome(() async => ShareLinkFragment.parse(input! as String));
    case 'container_dir':
      final m = (input! as Map).cast<String, Object?>();
      return _outcome(
        () async => ContainerDirectory.decode(
          _h(m['dir']),
          plaintextLength: m['plaintext_length']! as int,
        ),
      );
    case 'nested_object':
      final m = (input! as Map).cast<String, Object?>();
      return _outcome(
        () => openNestedObject(
          crypto,
          bytes: _h(m['part']),
          objectId: _h(m['object_id']),
          fk: _h(m['fk']),
          size: m['size']! as int,
        ),
      );
  }
  return 'unknown kind $kind';
}

KeyRing _ring(Map<String, Object?> ctx) =>
    KeyRing(crypto, currentVersion: 1)
      ..addMaster(1, crypto.secureCopy(_h(ctx['mk_v1'])));

/// A fresh reader in channel epoch 0 reads one journal message: a skipped
/// record is `unauthentic`, a stop is `not_understood` (SYNC-4.2-u).
Future<String> _journal(String text, Map<String, Object?> ctx) async {
  final ring = _ring(ctx);
  final db = sqlite3.openInMemory();
  final engine = SyncEngine(
    db: db,
    crypto: crypto,
    keys: ring,
    storageId: _h(ctx['storage_id']),
    deviceId: Uint8List(16)..[0] = 0xee,
    blockLoader: (ref) async => throw StateError('no blocks'),
  );
  try {
    final r = await engine.ingest(
      ChannelMessage(id: 10, date: 1765700000, text: text),
    );
    return switch (r) {
      Skipped() => 'unauthentic',
      Stopped(reason: StopReason.readOnly) => 'not_understood',
      Stopped(:final reason, :final detail) => 'stopped ${reason.name} $detail',
      Ingested() => 'accepted',
    };
  } finally {
    engine.dispose();
    db.close();
    ring.dispose();
  }
}
