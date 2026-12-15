import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';

/// A mirror folder on disk (INDEX_SYNC_SPEC.md 12.3, SYNC-12.3-a): every
/// file is written to `<path>.tmp` and renamed, so a half-written file is
/// never taken for a copy. Paths come from the core and are checked again
/// here: nothing is read or written outside [root].
final class DirMirrorFileSystem implements MirrorFileSystem {
  DirMirrorFileSystem(this.root);

  final Directory root;

  String _abs(String path) {
    if (!isSafeMirrorPath(path)) throw ArgumentError('unsafe mirror path');
    return '${root.path}${Platform.pathSeparator}'
        '${path.replaceAll('/', Platform.pathSeparator)}';
  }

  @override
  Future<void> write(String path, Stream<List<int>> data) async {
    final target = File(_abs(path));
    await target.parent.create(recursive: true);
    final tmp = File('${target.path}.tmp');
    final sink = tmp.openWrite();
    try {
      await sink.addStream(data);
      await sink.flush();
    } finally {
      await sink.close();
    }
    await tmp.rename(target.path);
  }

  @override
  Future<Uint8List> read(String path) => File(_abs(path)).readAsBytes();

  @override
  Stream<List<int>> openRead(String path) => File(_abs(path)).openRead();

  @override
  Future<int> length(String path) => File(_abs(path)).length();

  @override
  Future<bool> exists(String path) => File(_abs(path)).exists();

  @override
  Future<void> delete(String path) async {
    final f = File(_abs(path));
    if (await f.exists()) await f.delete();
  }

  @override
  Future<List<String>> list(String dir) async {
    final d = Directory(_abs(dir));
    if (!await d.exists()) return const [];
    final base = root.absolute.path.length + 1;
    return [
      await for (final e in d.list(recursive: true, followLinks: false))
        if (e is File && !e.path.endsWith('.tmp'))
          e.absolute.path.substring(base).replaceAll(r'\', '/'),
    ];
  }
}
