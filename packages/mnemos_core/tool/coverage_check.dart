// Line coverage gate of the core (stage 2 criterion: at least 90 %).
//
//   dart test -x perf --coverage-path=coverage/lcov.info
//   dart run tool/coverage_check.dart coverage/lcov.info
//
// Checks every module (a folder under lib/src) and every file named with
// --file against --min (90 by default) and prints the table. Exit code 1
// when any of them is below. Lines marked `// coverage:ignore-line` (or in
// an ignore-start/end block) are already left out by `dart test`.
import 'dart:io';

void main(List<String> args) {
  var min = 90.0;
  String? lcov;
  final files = <String>[];
  for (var i = 0; i < args.length; i++) {
    switch (args[i]) {
      case '--min':
        min = double.parse(args[++i]);
      case '--file':
        files.add(args[++i]);
      default:
        lcov = args[i];
    }
  }
  if (lcov == null) {
    stderr.writeln(
      'usage: coverage_check.dart <lcov.info> [--min 90] [--file lib/...]',
    );
    exit(2);
  }

  // Per file: (lines, hit).
  final perFile = <String, (int, int)>{};
  String? file;
  for (final line in File(lcov).readAsLinesSync()) {
    if (line.startsWith('SF:')) {
      final path = line.substring(3).replaceAll(r'\', '/');
      final at = path.lastIndexOf('/lib/');
      file = path.startsWith('lib/') || at < 0 ? path : path.substring(at + 1);
    } else if (line.startsWith('DA:') && file != null) {
      final hits = int.parse(line.substring(3).split(',')[1]);
      final (n, h) = perFile[file] ?? (0, 0);
      perFile[file] = (n + 1, h + (hits > 0 ? 1 : 0));
    }
  }
  if (perFile.isEmpty) {
    stderr.writeln('no coverage data in $lcov');
    exit(2);
  }

  final groups = <String, (int, int)>{};
  void add(String key, (int, int) v) {
    final (n, h) = groups[key] ?? (0, 0);
    groups[key] = (n + v.$1, h + v.$2);
  }

  for (final e in perFile.entries) {
    final parts = e.key.split('/');
    // lib/src/<module>/...; a file right under lib/src is its own module.
    add(parts.length > 3 ? parts.take(3).join('/') : e.key, e.value);
    add('(core)', e.value);
  }
  for (final f in files) {
    final v = perFile[f];
    if (v == null) {
      stderr.writeln('no coverage data for $f');
      exit(2);
    }
    groups[f] = v;
  }

  var failed = false;
  final keys = groups.keys.toList()..sort();
  for (final k in keys) {
    final (n, h) = groups[k]!;
    if (n == 0) continue; // no executable lines (declarations only)
    final pct = 100 * h / n;
    final low = pct < min;
    failed |= low;
    stdout.writeln(
      '${low ? 'LOW ' : 'ok  '}${pct.toStringAsFixed(1).padLeft(5)} %  '
      '${'$h/$n'.padLeft(11)}  $k',
    );
  }
  if (failed) {
    stderr.writeln('line coverage below $min % (see LOW above)');
    exit(1);
  }
}
