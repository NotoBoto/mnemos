// The app's side of the «сбой в точке» bench (package:mnemos_core/testing.dart;
// plan/STAGE_03.md, «Инструменты проверки»): the sources it reads for crash
// points and a copy of the files at the moment of the kill.
import 'dart:io';

/// Where crash points may be: the app's `lib` and the core's (an operation
/// of the app may run through the core). Tests run in the app folder.
const sourceRoots = ['lib', '../packages/mnemos_core/lib'];

/// Where bench tests may be.
const testRoots = ['test', '../packages/mnemos_core/test'];

/// The texts of every Dart file under [roots].
List<String> appSources([List<String> roots = sourceRoots]) => [
  for (final root in roots)
    for (final f in Directory(root).listSync(recursive: true))
      if (f is File && f.path.endsWith('.dart')) f.readAsStringSync(),
];

/// The files under a folder, copied synchronously: crash points are plain
/// calls, so the copy is taken in the same instant as the kill.
final class FilesCopy {
  FilesCopy._(this._files, this._dirs);

  /// Every file and folder under [dir], by its path relative to [dir].
  factory FilesCopy.of(Directory dir) {
    final files = <String, List<int>>{};
    final dirs = <String>[];
    if (dir.existsSync()) {
      for (final e in dir.listSync(recursive: true)) {
        final rel = e.path.substring(dir.path.length + 1);
        if (e is File) files[rel] = e.readAsBytesSync();
        if (e is Directory) dirs.add(rel);
      }
    }
    return FilesCopy._(files, dirs);
  }

  final Map<String, List<int>> _files;
  final List<String> _dirs;

  Iterable<String> get paths => _files.keys;

  /// Writes the files into [dir] (an empty folder of the restarted app).
  void restoreTo(Directory dir) {
    for (final d in _dirs) {
      Directory('${dir.path}${Platform.pathSeparator}$d')
          .createSync(recursive: true);
    }
    for (final MapEntry(:key, :value) in _files.entries) {
      File('${dir.path}${Platform.pathSeparator}$key')
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(value);
    }
  }
}
