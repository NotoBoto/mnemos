// The «сбой в точке» bench in the app (plan/STAGE_03.md, «Инструменты
// проверки»; plan/REVIEW_CHECKLIST.md, mandatory scenarios): the write of
// `profiles.json` killed at each of its points, and the rules of the bench
// for the app's sources.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos_core/testing.dart';

import 'crash_support.dart';

ProfileRecord profile(String id) => ProfileRecord(
  id: id,
  name: 'Mnemos',
  chatId: -100,
  storageId: Uint8List(16),
  deviceId: Uint8List(16),
);

void main() {
  test(
    'profiles.write: killed at any point, profiles.json still reads, as '
    'the old list or the new one (a lost list would hide a storage)',
    () async {
      final dirs = <Directory>[];
      addTearDown(() {
        for (final d in dirs) {
          if (d.existsSync()) d.deleteSync(recursive: true);
        }
      });
      late Directory dir;
      String path(Directory d) => '${d.path}${Platform.pathSeparator}p.json';
      final old = const ProfileList([]).put(profile('p-00000001'));
      final next = old.put(profile('p-00000002'));

      final points = await checkCrashPoints<FilesCopy>(
        operations: ['profiles.write'],
        sources: appSources(),
        setUp: () async {
          dir = Directory.systemTemp.createTempSync('mnemos_crash');
          dirs.add(dir);
          await JsonProfilesFile(path(dir)).write(old);
        },
        run: (_) => JsonProfilesFile(path(dir)).write(next),
        capture: () => FilesCopy.of(dir),
        check: (files, point) async {
          final again = Directory.systemTemp.createTempSync('mnemos_crash');
          dirs.add(again);
          files.restoreTo(again);
          final read = await JsonProfilesFile(path(again)).read();
          final ids = [for (final p in read.profiles) p.id];
          expect(
            ids,
            anyOf(equals(['p-00000001']), equals(['p-00000001', 'p-00000002'])),
            reason: 'killed at $point',
          );
          if (point == null) expect(ids, hasLength(2));
        },
      );
      expect(points, ['profiles.write.renamed', 'profiles.write.tmp_written']);
    },
  );

  test('every operation with crash points in the app or the core has a '
      'bench test: its name is in an `operations:` list of a test', () {
    final ops = <String>{
      for (final s in appSources())
        for (final p in crashPointsIn(s)) p.substring(0, p.lastIndexOf('.')),
    };
    expect(ops, isNotEmpty);
    final tests = [
      for (final root in testRoots)
        for (final f in Directory(root).listSync(recursive: true))
          if (f is File && f.path.endsWith('_test.dart')) f.readAsStringSync(),
    ];
    final benched = <String>{
      for (final t in tests)
        for (final m in RegExp(r'operations:\s*\[([^\]]*)\]').allMatches(t))
          for (final o in RegExp(r"'([a-z0-9_.]+)'").allMatches(m[1]!)) o[1]!,
    };
    expect(ops.difference(benched), isEmpty);
  });

  test('lib/ never imports the test helpers of the core', () {
    for (final f in Directory('lib').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      expect(
        f.readAsStringSync(),
        isNot(contains('package:mnemos_core/testing.dart')),
        reason: f.path,
      );
    }
  });
}
