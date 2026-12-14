// Names of rules v1 (INDEX_SYNC_SPEC.md 5.6, 5.4) against
// test/vectors/names.json.
import 'dart:convert';
import 'dart:io';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

void main() {
  final v = (jsonDecode(
    File('test/vectors/names.json').readAsStringSync(),
  ) as Map).cast<String, Object?>();
  List<Map<String, Object?>> rows(String k) =>
      (v[k]! as List).map((e) => (e as Map).cast<String, Object?>()).toList();
  List<List<Object?>> pairs(String k) =>
      (v[k]! as List).map((e) => (e as List).cast<Object?>()).toList();

  test('name_key = casefold(NFC(name)), Unicode 15.1 (SYNC-5.6-a)', () {
    for (final [name, key] in pairs('name_key')) {
      expect(nameKey(name! as String), key, reason: '$name');
    }
    // Not the platform's lower-casing: the full folding of status F.
    expect(nameKey('ß'), 'ss');
    expect(nameKey('ß'), isNot('ß'.toLowerCase()));
  });

  test('valid names and replacement (SYNC-5.6-b)', () {
    for (final r in rows('sanitize')) {
      final out = sanitizeName(r['raw']! as String, isFile: r['file']! as bool);
      expect(out, r['name'], reason: '${r['raw']}');
      expect(out.length, lessThanOrEqualTo(maxNameLength));
    }
  });

  test('extension (SYNC-5.6-c)', () {
    for (final [name, stem, ext] in pairs('extension')) {
      expect(splitExtension(name! as String), (stem, ext), reason: '$name');
    }
  });

  test('suffix " (n)" (SYNC-5.6-d)', () {
    for (final r in rows('unique')) {
      final taken = (r['taken']! as List).cast<String>().toSet();
      final out = uniqueName(
        r['name']! as String,
        isFile: r['file']! as bool,
        taken: taken.contains,
      );
      expect(out, r['result'], reason: '${r['name']}');
      expect(out.length, lessThanOrEqualTo(maxNameLength));
    }
  });

  test('conflict copy name in UTC (SYNC-5.4-n)', () {
    for (final r in rows('conflict_copy')) {
      expect(
        conflictCopyName(
          r['name']! as String,
          r['device']! as String,
          r['date']! as int,
        ),
        r['result'],
      );
    }
    final long = conflictCopyName('${'я' * 300}.txt', 'ПК', 0);
    expect(long.length, maxNameLength);
    expect(long, endsWith(' (конфликт, ПК 01.01).txt'));
  });

  test('file-system names (SYNC-5.6-e)', () {
    for (final r in rows('file_system')) {
      expect(
        fileSystemName(r['name']! as String, windows: r['windows']! as bool),
        r['result'],
        reason: '${r['name']}',
      );
    }
    for (final r in rows('file_system_folder')) {
      final entries = [
        for (final e in r['entries']! as List)
          ((e as List)[0] as String, e[1] as bool),
      ];
      expect(
        fileSystemNames(
          entries,
          windows: r['windows']! as bool,
          caseInsensitive: r['case_insensitive']! as bool,
        ),
        r['result'],
      );
    }
  });
}
