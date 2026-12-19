// tools/spec_trace.dart --require-app (plan/STAGE_03.md, «Инструменты
// проверки»): a rule of tools/spec_trace_app.txt needs a call in app/lib
// with its ID on the call's line or in the comment right above it.
//
// Run from the repository root: dart test tools/test
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

final script = File('tools/spec_trace.dart').absolute.path;

/// A repository in a temporary folder: one spec with [ids], the app
/// source [app], the app rules [rules] and the deferrals [deferred].
Directory repo({
  List<String> ids = const ['CRYPTO-4.1-a'],
  String app = '',
  String rules = '',
  String deferred = '',
}) {
  final d = Directory.systemTemp.createTempSync('spec_trace');
  addTearDown(() => d.deleteSync(recursive: true));
  void put(String path, String text) => File('${d.path}/$path')
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(text);
  put('docs/CRYPTO_SPEC.md', ids.map((i) => '- rule (`$i`)\n').join());
  put('docs/INDEX_SYNC_SPEC.md', '');
  put('docs/SHARING_SPEC.md', '');
  put('app/lib/a.dart', app);
  // Every rule has a test: only the app check can fail.
  put('app/test/a_test.dart', ids.map((i) => '// $i\n').join());
  Directory('${d.path}/packages').createSync();
  put('tools/spec_trace_app.txt', rules);
  put('tools/spec_trace_deferred.txt', deferred);
  return d;
}

Future<ProcessResult> trace(Directory root, {bool requireApp = true}) =>
    Process.run(
      Platform.resolvedExecutable,
      ['run', script, '--root', root.path, if (requireApp) '--require-app'],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );

const rule = 'CRYPTO-4.1-a passwordBytes — NFKC before Argon2id\n';

void main() {
  test('a call with the ID in the comment above it passes', () async {
    final r = await trace(
      repo(
        rules: rule,
        app: '''
void f() {
  // CRYPTO-4.1-a: NFKC, then UTF-8.
  // (more words)
  final b = passwordBytes(text);
}
''',
      ),
    );
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect(
      '${r.stdout}',
      contains('| CRYPTO-4.1-a | `passwordBytes` | called: a.dart:4 |'),
    );
  });

  test('the ID on the call line passes', () async {
    final r = await trace(
      repo(rules: rule, app: 'final b = passwordBytes(t); // CRYPTO-4.1-a\n'),
    );
    expect(r.exitCode, 0, reason: '${r.stderr}');
  });

  test('no call, a call without the ID above, a method of the same name, '
      'or the ID only in a comment further up — fails', () async {
    for (final app in [
      '',
      'final b = passwordBytes(t);\n',
      '// CRYPTO-4.1-a\nfinal b = core.passwordBytes(t);\n',
      '// CRYPTO-4.1-a\n\nfinal b = passwordBytes(t);\n',
      '// CRYPTO-4.1-a passwordBytes(t)\n',
      '// CRYPTO-4.1-ab\nfinal b = passwordBytes(t);\n',
    ]) {
      final r = await trace(repo(rules: rule, app: app));
      expect(r.exitCode, 1, reason: app);
      expect('${r.stderr}', contains('CRYPTO-4.1-a: no call of passwordBytes'));
    }
  });

  test('without --require-app the table says it, nothing fails', () async {
    final r = await trace(repo(rules: rule), requireApp: false);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect('${r.stdout}', contains('**NO CALL**'));
  });

  test('an `<ID> app — why` line defers only the call; a test deferral does '
      'not', () async {
    var r = await trace(
      repo(rules: rule, deferred: 'CRYPTO-4.1-a app — fix Б7\n'),
    );
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect('${r.stdout}', contains('| deferred: fix Б7 |'));
    r = await trace(
      repo(rules: rule, deferred: 'CRYPTO-4.1-a stage 9 — tests later\n'),
    );
    expect(r.exitCode, 1);
    // Called, but the deferral forgotten: it would hide a lost call later.
    r = await trace(
      repo(
        rules: rule,
        app: 'final b = passwordBytes(t); // CRYPTO-4.1-a\n',
        deferred: 'CRYPTO-4.1-a app — fix Б7\n',
      ),
    );
    expect(r.exitCode, 1);
    expect('${r.stderr}', contains('its app deferral is still there'));
  });

  test('a bad line, an ID in no spec, an app deferral of an ID not in the '
      'list — fail', () async {
    for (final (rules, deferred, says) in [
      ('CRYPTO-4.1-a passwordBytes no dash\n', '', 'not `<ID> <call> — <why>`'),
      ('CRYPTO-9-z f — why\n', '', 'CRYPTO-9-z is in tools/spec_trace_app.txt'),
      ('', 'CRYPTO-4.1-a app — why\n', 'app call deferred, but not in'),
    ]) {
      final r = await trace(repo(rules: rules, deferred: deferred));
      expect(r.exitCode, 1, reason: rules + deferred);
      expect('${r.stderr}', contains(says));
    }
  });
}
