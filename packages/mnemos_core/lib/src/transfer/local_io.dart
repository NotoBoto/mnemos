/// Local files as the host gives them to the transfer queues: the core
/// never opens files itself (no `dart:io`, docs/ARCHITECTURE.md section 4).
library;

/// A local file to upload, by its host key (`local_assets.asset_key`).
abstract interface class LocalSource {
  /// Current length in bytes (a change means the file changed).
  int get length;

  /// The bytes from [offset] to the end.
  Stream<List<int>> open([int offset = 0]);
}

/// Where a download is written.
abstract interface class LocalSink {
  /// Writes [bytes] at [offset] (downloads write in order).
  Future<void> write(int offset, List<int> bytes);

  /// The whole file was written: [length] is its final size.
  Future<void> finish(int length);

  /// Releases the sink (after [finish] or a failure; the partial file
  /// stays for resuming).
  Future<void> close();
}

/// Finds the source of an asset key, or null when it is gone.
typedef SourceResolver = LocalSource? Function(String assetKey);

/// Opens the destination [destKey]; [resumeAt] bytes are already there.
typedef SinkOpener = Future<LocalSink> Function(
  String destKey, {
  required int resumeAt,
});

/// A source in memory (tests, small files).
class MemorySource implements LocalSource {
  MemorySource(this.bytes, {this.piece = 65536});
  List<int> bytes;
  final int piece;

  @override
  int get length => bytes.length;

  @override
  Stream<List<int>> open([int offset = 0]) async* {
    for (var o = offset; o < bytes.length; o += piece) {
      final e = o + piece < bytes.length ? o + piece : bytes.length;
      yield bytes.sublist(o, e);
    }
  }
}

/// A sink in memory (tests).
final class MemorySink implements LocalSink {
  final List<int> bytes = [];
  bool finished = false;

  @override
  Future<void> write(int offset, List<int> data) async {
    if (offset != bytes.length) {
      if (offset > bytes.length) throw StateError('gap in download');
      bytes.length = offset;
    }
    bytes.addAll(data);
  }

  @override
  Future<void> finish(int length) async {
    bytes.length = length;
    finished = true;
  }

  @override
  Future<void> close() async {}
}
