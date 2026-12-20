/// The «сбой в точке» test bench (plan/STAGE_03.md, «Инструменты
/// проверки»): a multi-step operation is killed at each of its crash points
/// ([crashPoint]) in turn, started again from the files it left, and the
/// invariant written for it is checked.
///
/// No `dart:io` here: the test gives the sources to read and the way to
/// copy its files (app/test/crash_support.dart does both for the app).
library;

import 'dart:async';

import 'crash_point.dart';

/// What [crashPoint] throws where the bench kills the process, and at every
/// point after it: a killed process runs no more steps. An [Error], so
/// `on Exception` does not take it for a failure to handle; code that
/// catches everything may still go on, which changes nothing: the files of
/// the moment of the kill were copied before the throw.
final class CrashSignal extends Error {
  CrashSignal(this.point);
  final String point;

  @override
  String toString() => 'CrashSignal($point)';
}

/// The bench found the operation or its test wrong.
final class CrashBenchFailure implements Exception {
  const CrashBenchFailure(this.message);
  final String message;

  @override
  String toString() => 'CrashBenchFailure: $message';
}

final _call = RegExp(r'\bcrashPoint\(\s*');
final _literal = RegExp(r"^'([^'\\$]*)'\s*\)");
final _pointName = RegExp(r'^[a-z][a-z0-9_]*(\.[a-z0-9_]+)+$');

/// The crash points named in Dart [source]: the literal of every
/// [crashPoint] call outside comments. A call whose argument is not a
/// literal point name throws [CrashBenchFailure] (the bench could not find
/// that point, so it could never be checked).
Set<String> crashPointsIn(String source) {
  final points = <String>{};
  for (final line in source.split('\n')) {
    final code = line.trimLeft();
    if (code.startsWith('//')) continue;
    for (final m in _call.allMatches(line)) {
      final rest = line.substring(m.end);
      // The declaration itself (`void crashPoint(String point)`).
      if (rest.startsWith('String ')) continue;
      final lit = _literal.firstMatch(rest);
      final name = lit?[1];
      if (name == null || !_pointName.hasMatch(name)) {
        throw CrashBenchFailure(
          'crashPoint needs a literal \'<operation>.<step>\': ${line.trim()}',
        );
      }
      points.add(name);
    }
  }
  return points;
}

/// One run of the operation under the bench.
final class CrashRun {
  CrashRun._(this.point);

  /// The point this run is killed at; null for the run without a kill.
  final String? point;

  final _killed = Completer<void>();

  /// Completes when the process is «killed». An operation that runs on
  /// after a caught failure (a wizard showing «Повторить») should stop
  /// waiting for its end then.
  Future<void> get killed => _killed.future;
  bool get isKilled => _killed.isCompleted;
}

/// Checks [operations] (`'profiles.write'`; several when one flow runs
/// through more than one) against every crash point the [sources] name for
/// them, and returns the points checked.
///
/// First a run without a kill: every point must be reached, and [check]
/// holds for the files it leaves (`point` null). Then for each point: a
/// fresh start ([setUp]), [run] until the point, where the files are
/// copied ([capture], at once: nothing written after the kill counts) and
/// [CrashSignal] is thrown; then [check] starts again from that copy and
/// checks the invariant written for the operation. Anything [run] throws
/// after the kill is what a dead process never did and is dropped.
///
/// Fails with [CrashBenchFailure] when the operations have no point, when a
/// point is never reached, or when a point outside the sources is reached.
Future<List<String>> checkCrashPoints<S>({
  required List<String> operations,
  required Iterable<String> sources,
  required Future<void> Function() setUp,
  required Future<void> Function(CrashRun run) run,
  required S Function() capture,
  required Future<void> Function(S files, String? point) check,
}) async {
  if (operations.isEmpty) {
    throw const CrashBenchFailure('no operation given');
  }
  bool ours(String p) => operations.any((o) => p.startsWith('$o.'));
  final declared = <String>{
    for (final s in sources) ...crashPointsIn(s).where(ours),
  }.toList()..sort();
  if (declared.isEmpty) {
    throw CrashBenchFailure(
      '${operations.join(', ')}: no crash point in the sources — a '
      'multi-step operation marks its steps with crashPoint',
    );
  }

  // Without a kill: every point reached, the invariant holds at the end.
  final reached = <String>{};
  await setUp();
  setCrashHook((p) {
    if (ours(p)) reached.add(p);
  });
  try {
    await _guarded(CrashRun._(null), run);
  } finally {
    setCrashHook(null);
  }
  final unknown = reached.difference(declared.toSet());
  if (unknown.isNotEmpty) {
    throw CrashBenchFailure(
      'reached points the sources do not name: ${unknown.join(', ')}',
    );
  }
  final missed = declared.where((p) => !reached.contains(p)).toList();
  if (missed.isNotEmpty) {
    throw CrashBenchFailure(
      'never reached without a kill: ${missed.join(', ')} — the test does '
      'not run the whole operation, or the point is dead code',
    );
  }
  await check(capture(), null);

  for (final point in declared) {
    await setUp();
    final r = CrashRun._(point);
    S? files;
    setCrashHook((p) {
      if (r.isKilled) throw CrashSignal(p);
      if (p != point) return;
      files = capture();
      r._killed.complete();
      throw CrashSignal(p);
    });
    try {
      await _guarded(r, run);
    } on Object {
      if (!r.isKilled) rethrow;
    } finally {
      setCrashHook(null);
    }
    if (!r.isKilled) {
      throw CrashBenchFailure('$point: not reached in its own run');
    }
    try {
      await check(files as S, point);
    } on CrashBenchFailure {
      rethrow;
    } on Object catch (e) {
      throw CrashBenchFailure('after a kill at $point: $e');
    }
  }
  return declared;
}

/// Runs [run] in its own error zone: work the operation left running
/// without awaiting it (a listener, an `unawaited` step) fails into this
/// zone. Before the kill such a failure fails the run; after it, it is what
/// the dead process never did and is dropped.
Future<void> _guarded(CrashRun r, Future<void> Function(CrashRun run) run) {
  final done = Completer<void>();
  runZonedGuarded(
    () async {
      try {
        await run(r);
        if (!done.isCompleted) done.complete();
      } on Object catch (e, s) {
        if (!done.isCompleted) done.completeError(e, s);
      }
    },
    (e, s) {
      if (r.isKilled || e is CrashSignal) return;
      if (!done.isCompleted) done.completeError(e, s);
    },
  );
  return done.future;
}
