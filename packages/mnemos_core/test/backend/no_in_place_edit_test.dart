// SYNC-1-b, INVARIANTS.md #41: state in the channel is never edited in
// place. Every path of the core, the TDLib backend, the app and the tools is
// held by reading the sources: nothing calls `replaceDocument` except the
// pass-throughs of backends (review А of PR #116, 7).
import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('SYNC-1-b: no caller of replaceDocument outside the backend '
      'pass-through', () {
    final roots = [
      'lib',
      '../mnemos_tdlib/lib',
      '../../app/lib',
      '../../tools/mnemos_cli/lib',
    ];
    final calls = <String>[];
    var files = 0;
    for (final root in roots) {
      final dir = Directory(root);
      if (!dir.existsSync()) continue;
      for (final f in dir.listSync(recursive: true).whereType<File>()) {
        if (!f.path.endsWith('.dart')) continue;
        files++;
        final lines = f.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          if (!lines[i].contains('.replaceDocument(')) continue;
          final where = '${f.path.replaceAll(r'\', '/')}:${i + 1}';
          // A backend passing its own override on is not a caller.
          if (lines[i].contains('inner.replaceDocument(') ||
              lines[i].contains('super.replaceDocument(')) {
            continue;
          }
          calls.add('$where: ${lines[i].trim()}');
        }
      }
    }
    expect(files, greaterThan(100), reason: 'the sources were found');
    expect(calls, isEmpty);
  });
}
