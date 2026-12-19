/// Crash points of multi-step operations (plan/STAGE_03.md, «Инструменты
/// проверки»: the «сбой в точке» test bench; plan/REVIEW_CHECKLIST.md,
/// mandatory scenarios).
///
/// A multi-step operation outside the journal (wipe, key and password
/// change, profile write, storage creation and completion, storage
/// removal) marks the places where a killed process would leave its files
/// with `crashPoint('<operation>.<step>')`. The name is a string literal:
/// the bench finds the points of an operation by reading the sources
/// (`crashPointsIn`, package:mnemos_core/testing.dart).
///
/// A kill happens only at a marked point: a write torn in its middle is not
/// modelled, so a file written in one step must still be atomic (a
/// temporary file, then a rename), which review checks.
///
/// Outside tests the call does nothing: the hook runs inside an `assert`,
/// which release and profile builds drop, and no hook is set in a debug
/// run of the app either.
library;

/// The hook of the test bench, or null.
void Function(String point)? _hook;

/// Marks a point of a multi-step operation where the process may be
/// killed: `'<operation>.<step>'`, a string literal (lower case, digits,
/// `_` and dots).
void crashPoint(String point) {
  assert(() {
    _hook?.call(point);
    return true;
  }());
}

/// Sets (or, with null, removes) the hook [crashPoint] calls. For the test
/// bench only (package:mnemos_core/testing.dart); never called by the app.
void setCrashHook(void Function(String point)? hook) => _hook = hook;
