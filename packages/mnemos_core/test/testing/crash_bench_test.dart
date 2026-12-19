// The «сбой в точке» test bench itself (plan/STAGE_03.md, «Инструменты
// проверки»): it kills an operation at every point its sources name, checks
// from the files of the moment of the kill, and fails on an operation
// without points, a point never reached and a point that is not a literal.
import 'dart:async';
import 'dart:io';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_core/testing.dart';
import 'package:test/test.dart';

/// The «disk» of the demo operations.
Map<String, String> disk = {};

/// Atomic replace: a temporary file, then a rename.
Future<void> swap(String value) async {
  disk['v.tmp'] = value;
  crashPoint('demo.swap.tmp_written');
  await Future<void>.delayed(Duration.zero);
  disk['v'] = disk.remove('v.tmp')!;
  crashPoint('demo.swap.renamed');
}

/// In place, in two halves: a kill between them leaves half a value.
Future<void> torn(String value) async {
  disk['v'] = value.substring(0, 2);
  crashPoint('demo.torn.half');
  disk['v'] = value;
}

/// A point only some runs reach.
Future<void> sometimes({required bool deep}) async {
  disk['v'] = 'new';
  crashPoint('demo.sometimes.first');
  if (deep) crashPoint('demo.sometimes.deep');
}

/// Catches everything and goes on, writing after the kill.
Future<void> stubborn() async {
  try {
    disk['v'] = 'half';
    crashPoint('demo.stubborn.half');
  } on Object {
    // A process that was alive would write this; a killed one never does.
    disk['v'] = 'zombie';
  }
  crashPoint('demo.stubborn.after');
  disk['v'] = 'new';
  stubbornEnded++;
}

int stubbornEnded = 0;

/// Reaches its point only on the first run of the test.
var flakyRuns = 0;
Future<void> flaky() async {
  if (flakyRuns++ == 0) crashPoint('demo.flaky.once');
}

/// Leaves a failing step running without awaiting it.
Future<void> leaky() async {
  crashPoint('demo.leaky.step');
  unawaited(Future<void>.error(StateError('lost step')));
  await Future<void>.delayed(Duration.zero);
}

void main() {
  final source = File('test/testing/crash_bench_test.dart').readAsStringSync();

  Future<List<String>> bench(
    String op,
    Future<void> Function() run,
    Future<void> Function(Map<String, String> files, String? point) check, {
    Iterable<String>? sources,
  }) => checkCrashPoints<Map<String, String>>(
    operations: [op],
    sources: sources ?? [source],
    setUp: () async => disk = {'v': 'old'},
    run: (_) => run(),
    capture: () => Map.of(disk),
    check: check,
  );

  test('every point is killed in turn and checked from the files of that '
      'moment; the run without a kill is checked too', () async {
    final seen = <String?>[];
    final points = await bench('demo.swap', () => swap('new'), (
      files,
      point,
    ) async {
      seen.add(point);
      // The invariant: the value is whole, old or new.
      expect(files['v'], anyOf('old', 'new'));
    });
    expect(points, ['demo.swap.renamed', 'demo.swap.tmp_written']);
    expect(seen, [null, 'demo.swap.renamed', 'demo.swap.tmp_written']);
  });

  test('a broken invariant fails and names the point', () async {
    await expectLater(
      bench('demo.torn', () => torn('new value'), (files, point) async {
        expect(files['v'], anyOf('old', 'new value'));
      }),
      throwsA(
        isA<CrashBenchFailure>().having(
          (e) => e.message,
          'message',
          contains('after a kill at demo.torn.half'),
        ),
      ),
    );
  });

  test('an operation without points fails', () async {
    await expectLater(
      bench('demo.none', () async {}, (_, _) async {}),
      throwsA(
        isA<CrashBenchFailure>().having(
          (e) => e.message,
          'message',
          contains('no crash point'),
        ),
      ),
    );
  });

  test('a point the run never reaches fails', () async {
    await expectLater(
      bench('demo.sometimes', () => sometimes(deep: false), (_, _) async {}),
      throwsA(
        isA<CrashBenchFailure>().having(
          (e) => e.message,
          'message',
          contains('demo.sometimes.deep'),
        ),
      ),
    );
    // Reached: passes.
    await bench('demo.sometimes', () => sometimes(deep: true), (_, _) async {});
  });

  test('a point reached but not named in the sources fails', () async {
    await expectLater(
      bench(
        'demo.swap',
        () => swap('new'),
        (_, _) async {},
        sources: ["crashPoint('demo.swap.tmp_written');"],
      ),
      throwsA(
        isA<CrashBenchFailure>().having(
          (e) => e.message,
          'message',
          contains('demo.swap.renamed'),
        ),
      ),
    );
  });

  test('a killed process runs no more steps: its later points throw, what '
      'it writes after the kill does not count', () async {
    final at = <String?, String?>{};
    await bench('demo.stubborn', stubborn, (files, point) async {
      at[point] = files['v'];
    });
    expect(at, {
      null: 'new',
      'demo.stubborn.after': 'half',
      'demo.stubborn.half': 'half',
    });
    // Killed at «half», it caught the signal and wrote «zombie», but its
    // next point threw: only the run without a kill reached the end.
    expect(stubbornEnded, 1);
  });

  test('crashPointsIn: literals only; comments and the declaration are '
      'skipped', () {
    expect(
      crashPointsIn('''
  // crashPoint('<operation>.<step>') in a comment
  /// crashPoint(not.a.literal)
void crashPoint(String point) {}
  crashPoint('a.b'); crashPoint( 'a.c_2' );
'''),
      {'a.b', 'a.c_2'},
    );
    // Split so that reading this file as a source does not see them.
    for (final bad in [
      'crash'
          'Point(name);',
      'crash'
          "Point('nodot');",
      'crash'
          "Point('a.\$b');",
      'crash'
          "Point('A.b');",
    ]) {
      expect(
        () => crashPointsIn(bad),
        throwsA(isA<CrashBenchFailure>()),
        reason: bad,
      );
    }
  });

  test('without the bench crashPoint does nothing', () {
    setCrashHook(null);
    crashPoint('demo.swap.tmp_written');
  });

  test('no operation given fails', () async {
    await expectLater(
      checkCrashPoints<int>(
        operations: const [],
        sources: [source],
        setUp: () async {},
        run: (_) async {},
        capture: () => 0,
        check: (_, _) async {},
      ),
      throwsA(isA<CrashBenchFailure>()),
    );
  });

  test('a point reached without a kill but not in its own run fails', () async {
    flakyRuns = 0;
    await expectLater(
      bench('demo.flaky', flaky, (_, _) async {}),
      throwsA(
        isA<CrashBenchFailure>().having(
          (e) => e.message,
          'message',
          contains('demo.flaky.once: not reached in its own run'),
        ),
      ),
    );
  });

  test('a step left failing before any kill fails the run; after the kill '
      'it is dropped', () async {
    await expectLater(
      bench('demo.leaky', leaky, (_, _) async {}),
      throwsA(isA<StateError>()),
    );
  });

  test('a failure of the check after a kill is passed on as it is', () async {
    const own = CrashBenchFailure('own');
    await expectLater(
      bench('demo.swap', () => swap('new'), (_, point) async {
        if (point != null) throw own;
      }),
      throwsA(same(own)),
    );
  });

  test('the signal and the failure name themselves', () {
    expect('${CrashSignal('a.b')}', 'CrashSignal(a.b)');
    expect('${const CrashBenchFailure('x')}', 'CrashBenchFailure: x');
  });
}
