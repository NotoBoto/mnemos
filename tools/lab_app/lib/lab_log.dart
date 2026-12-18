import 'dart:async';
import 'dart:io';

/// Log of the Lab: shown on screen and appended to `lab.log` outside the
/// repository. Never log phone numbers, codes, passwords, channel titles,
/// file names or keys (INVARIANTS.md #25); chat ids stay in the Lab state.
final class LabLog {
  LabLog(this._file);

  final File? _file;
  final List<String> lines = [];
  final StreamController<String> _changes = StreamController.broadcast();

  Stream<String> get changes => _changes.stream;

  void call(String message) {
    final now = DateTime.now();
    final line = '${now.toIso8601String().substring(11, 23)} $message';
    lines.add(line);
    if (lines.length > 2000) lines.removeRange(0, 500);
    _changes.add(line);
    final file = _file;
    // Written at once: a Lab closed with its window or killed must not lose
    // the lines of a long run (check 14 lost six hours of them that way).
    file?.writeAsStringSync(
      '${now.toIso8601String()} $message\n',
      mode: FileMode.append,
      flush: true,
    );
  }

  Future<void> flush() async {}
}
