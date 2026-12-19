/// [PartSource] over the messages of a [ChannelBackend]: reads part files by
/// ranges (`readRange`, `documentSize`) without downloading them whole
/// (CRYPTO-5.7-f; docs/ARCHITECTURE.md, section 4).
library;

import 'dart:typed_data';

import '../crypto/errors.dart';
import '../crypto/object_cipher.dart';
import 'channel_backend.dart';

final class ChannelPartSource implements PartSource {
  /// [partMsgIds]: message ids of the parts, in part order.
  ChannelPartSource(this.backend, this.partMsgIds);

  final ChannelBackend backend;
  final List<int> partMsgIds;

  final Map<int, int> _sizes = {};

  int _msg(int partIndex) {
    if (partIndex < 0 || partIndex >= partMsgIds.length) {
      throw const MalformedDataException('part is missing');
    }
    return partMsgIds[partIndex];
  }

  /// The size the server reports for the document, asked once.
  @override
  Future<int> partLength(int partIndex) async =>
      _sizes[partIndex] ??= await backend.documentSize(_msg(partIndex));

  @override
  Future<Uint8List> read(int partIndex, int offset, int length) async {
    final size = await partLength(partIndex);
    if (offset < 0 || length < 0 || offset + length > size) {
      throw const MalformedDataException('part is shorter than expected');
    }
    final bytes = await backend.readRange(_msg(partIndex), offset, length);
    if (bytes.length != length) {
      throw const MalformedDataException('short read of a part');
    }
    return bytes;
  }
}
