import 'dart:convert';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart';

/// Shared libsodium instance for tests (initialised once per isolate).
late SodiumSumo sodium;
late CryptoPrimitives crypto;

Future<void> initCrypto() async {
  sodium = await SodiumSumoInit.init();
  crypto = CryptoPrimitives(sodium);
}

/// Smallest Argon2id parameters allowed in `keys.bin` (64 MiB / 2), so that
/// tests stay fast. Defaults (128 MiB / 3) are covered separately.
KeysService fastKeys() => KeysService(
  crypto,
  opsLimit: KeysFormat.minOpsLimit,
  memLimitKiB: KeysFormat.minMemLimitKiB,
);

Uint8List pw(String s) => Uint8List.fromList(utf8.encode(s));

Uint8List patternBytes(int length, [int seed = 0]) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = (i * 31 + seed * 7 + (i >> 8)) & 0xff;
  }
  return out;
}

Stream<List<int>> streamOf(Uint8List data, [int piece = 65536]) async* {
  for (var o = 0; o < data.length; o += piece) {
    yield Uint8List.sublistView(
      data,
      o,
      o + piece < data.length ? o + piece : data.length,
    );
  }
}

/// Encrypts [data] into in-memory part files.
Future<(ObjectHeader, List<Uint8List>)> encryptToParts(
  SecureKey fk,
  Uint8List data, {
  ObjectType type = ObjectType.file,
  bool padded = false,
  int? totalLengthOverride,
  CryptoPrimitives? using,
}) async {
  final c = using ?? crypto;
  final enc = ObjectEncryptor(c);
  final header = enc.newHeader(fk: fk, type: type, padded: padded);
  final parts = <BytesBuilder>[];
  await for (final piece in enc.encrypt(
    fk: fk,
    header: header,
    dataLength: data.length,
    data: streamOf(data),
    totalLengthOverride: totalLengthOverride,
  )) {
    while (parts.length <= piece.partIndex) {
      parts.add(BytesBuilder(copy: false));
    }
    parts[piece.partIndex].add(piece.bytes);
  }
  return (header, [for (final b in parts) b.takeBytes()]);
}

Future<Uint8List> readAllOf(ObjectReader r) async {
  final b = BytesBuilder(copy: false);
  await for (final c in r.readAll()) {
    b.add(c);
  }
  return b.takeBytes();
}

Future<Uint8List> decryptParts(
  SecureKey fk,
  List<Uint8List> parts,
  int dataLength, {
  Uint8List? objectId,
}) async {
  final r = await ObjectReader.open(
    crypto: crypto,
    fk: fk,
    source: MemoryPartSource(parts),
    dataLength: dataLength,
    partCount: parts.length,
    expectedObjectId: objectId,
  );
  try {
    return await readAllOf(r);
  } finally {
    r.close();
  }
}
