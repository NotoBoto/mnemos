// Spec ↔ code ↔ test trace (CRYPTO_SPEC.md section 13, plan/STAGE_02.md).
//
// Collects rule IDs (`CRYPTO-…`, `SYNC-…`, `SHARE-…`) from the specifications, finds
// where code (`packages/*/lib`, `app/lib`, `web/src`) and tests (`packages/*/test`,
// `app/test`, `web/test`) mention them,
// prints a Markdown table and fails if
//   - an ID with a required prefix has no test and is not deferred
//     (`tools/spec_trace_deferred.txt`), or
//   - code or tests mention an ID that is not in any specification.
//
// Usage (from the repository root):
//   dart run tools/spec_trace.dart [--require CRYPTO[,SYNC][,SHARE]] [--out file.md]
import 'dart:io';

// A section number may have three levels (`SHARE-9.1.1-a`).
final idPattern = RegExp(r'\b(CRYPTO|SYNC|SHARE)-\d+(?:\.\d+)*-[a-z]+\b');

const specs = [
  'docs/CRYPTO_SPEC.md',
  'docs/INDEX_SYNC_SPEC.md',
  'docs/SHARING_SPEC.md',
];

void main(List<String> args) {
  var require = <String>{'CRYPTO'};
  String? outPath;
  for (var i = 0; i < args.length; i++) {
    switch (args[i]) {
      case '--require':
        require = args[++i].split(',').map((s) => s.trim()).toSet();
      case '--out':
        outPath = args[++i];
      default:
        stderr.writeln('unknown argument ${args[i]}');
        exit(2);
    }
  }

  final specIds = <String>{};
  for (final s in specs) {
    specIds.addAll(
      idPattern.allMatches(File(s).readAsStringSync()).map((m) => m[0]!),
    );
  }

  final deferred = <String, String>{};
  final deferredFile = File('tools/spec_trace_deferred.txt');
  if (deferredFile.existsSync()) {
    for (final line in deferredFile.readAsLinesSync()) {
      final t = line.trim();
      if (t.isEmpty || t.startsWith('#')) continue;
      final id = t.split(RegExp(r'\s+')).first;
      deferred[id] = t.substring(id.length).trim();
    }
  }

  final code = <String, Set<String>>{};
  final tests = <String, Set<String>>{};
  final packages = Directory('packages');
  // The app too: device storage and the lock (CRYPTO-10-a) live there.
  // The web reader too: it is checked by the same vectors (SHARE-9.2-b).
  final roots = [
    for (final pkg in [
      ...packages.listSync().whereType<Directory>(),
      Directory('app'),
    ]) ...[
      ('${pkg.path}/lib', code, '.dart'),
      ('${pkg.path}/test', tests, '.dart'),
    ],
    ('web/src', code, '.ts'),
    ('web/test', tests, '.ts'),
  ];
  for (final (path, map, ext) in roots) {
    final dir = Directory(path);
    if (!dir.existsSync()) continue;
    for (final f in dir.listSync(recursive: true).whereType<File>()) {
      if (!f.path.endsWith(ext)) continue;
      final rel = f.path.replaceAll('\\', '/');
      for (final m in idPattern.allMatches(f.readAsStringSync())) {
        map.putIfAbsent(m[0]!, () => {}).add(rel);
      }
    }
  }

  final problems = <String>[];
  for (final id in {...code.keys, ...tests.keys}) {
    if (!specIds.contains(id)) {
      problems.add('$id is mentioned in code/tests but not in any spec');
    }
  }
  for (final id in deferred.keys) {
    if (!specIds.contains(id)) {
      problems.add('$id is deferred but not in any spec');
    }
  }

  int byId(String a, String b) {
    List<Object> key(String id) {
      final m = RegExp(r'^(\w+)-([\d.]+)-([a-z]+)$').firstMatch(id)!;
      return [m[1]!, ...m[2]!.split('.').map(int.parse), m[3]!];
    }

    final ka = key(a), kb = key(b);
    for (var i = 0; i < ka.length && i < kb.length; i++) {
      final x = ka[i], y = kb[i];
      // `4-a` before `4.1-a`: a section ends before its subsections.
      final c = (x is int && y is int)
          ? x.compareTo(y)
          : (x is int)
          ? 1
          : (y is int)
          ? -1
          : '$x'.compareTo('$y');
      if (c != 0) return c;
    }
    return ka.length.compareTo(kb.length);
  }

  final sorted = specIds.toList()..sort(byId);
  final out = StringBuffer()
    ..writeln('| ID | Code | Tests | Status |')
    ..writeln('|---|---|---|---|');
  var covered = 0;
  for (final id in sorted) {
    final c = code[id] ?? const {};
    final t = tests[id] ?? const {};
    final prefix = id.split('-').first;
    String status;
    if (t.isNotEmpty) {
      // Tested here, but part of the rule is implemented in a later stage.
      status = deferred.containsKey(id)
          ? 'ok (partial; rest: ${deferred[id]})'
          : 'ok';
      covered++;
    } else if (deferred.containsKey(id)) {
      status = 'deferred: ${deferred[id]}';
    } else if (require.contains(prefix)) {
      status = '**NO TEST**';
      problems.add('$id has no test');
    } else {
      status = 'not yet';
    }
    String files(Set<String> s) => s.isEmpty
        ? '—'
        : (s.map((p) => p.split('/').last).toSet().toList()..sort()).join(', ');
    out.writeln('| $id | ${files(c)} | ${files(t)} | $status |');
  }
  out.writeln();
  out.writeln(
    '$covered of ${sorted.length} IDs have tests; required prefixes: ${require.join(', ')}.',
  );

  if (outPath != null) {
    File(outPath).writeAsStringSync(out.toString());
  } else {
    stdout.write(out);
  }
  if (problems.isNotEmpty) {
    stderr.writeln('\nspec_trace: ${problems.length} problem(s):');
    for (final p in problems) {
      stderr.writeln('  - $p');
    }
    exit(1);
  }
}
