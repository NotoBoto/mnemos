import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';

/// A local file to upload: its length now and its bytes from an offset.
final class FileSource implements LocalSource {
  FileSource(this.file);
  final File file;

  @override
  int get length => file.lengthSync();

  @override
  Stream<List<int>> open([int offset = 0]) => file.openRead(offset);
}

/// Writes a download to `<path>.part` and renames it to [path] once the
/// whole file is there; a partial file stays for resuming.
final class FileSink implements LocalSink {
  FileSink._(this.path, this._raf);

  final String path;
  final RandomAccessFile _raf;

  static Future<FileSink> open(String path, {required int resumeAt}) async {
    final part = File('$path.part');
    await part.parent.create(recursive: true);
    final raf = await part.open(mode: FileMode.append);
    // The saved progress may be ahead of the file after a power loss (the
    // last writes never reached the disk): never pad with zeros.
    final have = await raf.length();
    if (have < resumeAt) {
      await raf.close();
      throw StateError('partial download is shorter than its progress');
    }
    await raf.truncate(resumeAt);
    return FileSink._(path, raf);
  }

  @override
  Future<void> write(int offset, List<int> bytes) async {
    await _raf.setPosition(offset);
    await _raf.writeFrom(bytes);
    // Flushed before the core saves the progress of this segment.
    await _raf.flush();
  }

  @override
  Future<void> finish(int length) async {
    await _raf.truncate(length);
    await _raf.flush();
    await _raf.close();
    final target = File(path);
    if (await target.exists()) await target.delete();
    await File('$path.part').rename(path);
  }

  @override
  Future<void> close() async {
    try {
      await _raf.close();
    } on FileSystemException {
      // Already closed by finish().
    }
  }
}

/// Diagnostic records in one file: 4-byte big-endian length, then the
/// sealed record (docs/ARCHITECTURE.md, section 6).
final class FileDiagStore implements DiagStore {
  FileDiagStore(this.file);
  final File file;

  @override
  List<Uint8List> read() {
    if (!file.existsSync()) return [];
    final b = file.readAsBytesSync();
    final out = <Uint8List>[];
    var o = 0;
    while (o + 4 <= b.length) {
      final n = ByteData.sublistView(b, o, o + 4).getUint32(0);
      if (o + 4 + n > b.length) break; // Torn tail: dropped.
      out.add(Uint8List.sublistView(b, o + 4, o + 4 + n));
      o += 4 + n;
    }
    return out;
  }

  static Uint8List _frame(Uint8List r) {
    final out = Uint8List(4 + r.length);
    ByteData.sublistView(out).setUint32(0, r.length);
    out.setRange(4, out.length, r);
    return out;
  }

  @override
  void append(Uint8List record) {
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(_frame(record), mode: FileMode.append, flush: true);
  }

  @override
  void dropOldest(int count) {
    final rest = read().skip(count).toList();
    final b = BytesBuilder(copy: false);
    for (final r in rest) {
      b.add(_frame(r));
    }
    file.writeAsBytesSync(b.takeBytes(), flush: true);
  }
}
