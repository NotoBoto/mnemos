// Spec ↔ code ↔ test trace (CRYPTO_SPEC.md section 13, plan/STAGE_02.md).
//
// Collects rule IDs (`CRYPTO-…`, `SYNC-…`, `SHARE-…`) from the specifications, finds
// where code (`packages/*/lib`, `app/lib`, `web/src`) and tests (`packages/*/test`,
// `app/test`, `web/test`) mention them,
// prints a Markdown table and fails if
//   - an ID with a required prefix has no test and is not deferred
//     (`tools/spec_trace_deferred.txt`), or
//   - code or tests mention an ID that is not in any specification;
// with --require-app (plan/STAGE_03.md, «Инструменты проверки») also if
//   - a rule the app itself must carry out (`tools/spec_trace_app.txt`) has
//     no call in `app/lib` with its ID on the call's line or in the comment
//     right above it, unless deferred by an `<ID> app — <why>` line.
//
// Usage (from the repository root, or --root):
//   dart run tools/spec_trace.dart [--require CRYPTO[,SYNC][,SHARE]]
//       [--require-app] [--out file.md] [--root dir]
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
  var requireApp = false;
  String? outPath;
  for (var i = 0; i < args.length; i++) {
    switch (args[i]) {
      case '--require':
        require = args[++i].split(',').map((s) => s.trim()).toSet();
      case '--require-app':
        requireApp = true;
      case '--out':
        outPath = args[++i];
      case '--root':
        Directory.current = args[++i];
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
  // `<ID> app — <why>`: only the call from the app is deferred.
  final deferredApp = <String, String>{};
  final deferredFile = File('tools/spec_trace_deferred.txt');
  if (deferredFile.existsSync()) {
    for (final line in deferredFile.readAsLinesSync()) {
      final t = line.trim();
      if (t.isEmpty || t.startsWith('#')) continue;
      final id = t.split(RegExp(r'\s+')).first;
      final rest = t.substring(id.length).trim();
      if (rest.startsWith('app ')) {
        deferredApp[id] = rest
            .substring(4)
            .trim()
            .replaceFirst(RegExp(r'^—\s*'), '');
      } else {
        deferred[id] = rest;
      }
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
  for (final id in {...deferred.keys, ...deferredApp.keys}) {
    if (!specIds.contains(id)) {
      problems.add('$id is deferred but not in any spec');
    }
  }
  final appRules = readAppRules(problems);
  for (final id in deferredApp.keys) {
    if (!appRules.any((r) => r.id == id)) {
      problems.add('$id: app call deferred, but not in $appRulesPath');
    }
  }
  final appStatus = <String>[];
  for (final r in appRules) {
    if (!specIds.contains(r.id)) {
      problems.add('${r.id} is in $appRulesPath but not in any spec');
      continue;
    }
    final at = appCallSites(r);
    final String status;
    if (at.isNotEmpty) {
      status = 'called: ${at.join(', ')}';
      // A forgotten deferral would hide the call going away later.
      if (deferredApp.containsKey(r.id)) {
        problems.add('${r.id}: called, but its app deferral is still there');
      }
    } else if (deferredApp[r.id] case final why?) {
      status = 'deferred: $why';
    } else {
      status = '**NO CALL**';
      if (requireApp) {
        problems.add(
          '${r.id}: no call of ${r.call} in app/lib with the ID on its line '
          'or in the comment above it',
        );
      }
    }
    appStatus.add('| ${r.id} | `${r.call}` | $status |');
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
  out
    ..writeln()
    ..writeln('Rules the app must carry out ($appRulesPath):')
    ..writeln()
    ..writeln('| ID | Call in app/lib | Status |')
    ..writeln('|---|---|---|');
  appStatus.forEach(out.writeln);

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

const appRulesPath = 'tools/spec_trace_app.txt';

final wholeId = RegExp('^${idPattern.pattern}\$');

/// A rule of [appRulesPath]: its ID, the name the app must call (a core
/// function, or a host event it must handle) and why.
typedef AppRule = ({String id, String call, String why});

/// `<ID> <call> — <why>` lines; a bad line is a problem.
List<AppRule> readAppRules(List<String> problems) {
  final f = File(appRulesPath);
  if (!f.existsSync()) return const [];
  final line = RegExp(r'^(\S+)\s+([A-Za-z_][A-Za-z0-9_]*)\s+—\s+(\S.*)$');
  final rules = <AppRule>[];
  for (final raw in f.readAsLinesSync()) {
    final t = raw.trim();
    if (t.isEmpty || t.startsWith('#')) continue;
    final m = line.firstMatch(t);
    if (m == null || !wholeId.hasMatch(m[1]!)) {
      problems.add('$appRulesPath: not `<ID> <call> — <why>`: $t');
      continue;
    }
    rules.add((id: m[1]!, call: m[2]!, why: m[3]!));
  }
  return rules;
}

/// The places in `app/lib` (`file:line`) that call [r]'s name — `name(`,
/// not a method of the same name (`x.name(`), on a line that is not a
/// comment — with its ID on that line or in the comment lines right above
/// it.
List<String> appCallSites(AppRule r) {
  final dir = Directory('app/lib');
  if (!dir.existsSync()) return const [];
  final call = RegExp('(?<![.\\w])${RegExp.escape(r.call)}\\s*\\(');
  final id = RegExp('\\b${RegExp.escape(r.id)}\\b');
  final sites = <String>[];
  for (final f in dir.listSync(recursive: true).whereType<File>()) {
    if (!f.path.endsWith('.dart')) continue;
    final lines = f.readAsLinesSync();
    for (var i = 0; i < lines.length; i++) {
      final code = lines[i].trimLeft();
      if (code.startsWith('//') || !call.hasMatch(code)) continue;
      var named = id.hasMatch(lines[i]);
      for (var j = i - 1; !named && j >= 0; j--) {
        final above = lines[j].trimLeft();
        if (!above.startsWith('//')) break;
        named = id.hasMatch(above);
      }
      if (named) {
        sites.add('${f.path.replaceAll('\\', '/').split('/').last}:${i + 1}');
      }
    }
  }
  return sites;
}
