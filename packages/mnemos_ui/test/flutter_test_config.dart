import 'dart:async';
import 'dart:io';

/// Goldens are rendered and compared on Linux only, where CI checks them:
/// other systems antialias shapes differently, and a tolerance would hide
/// real changes. Elsewhere golden tests are skipped ([skipGoldens]).
/// New goldens come from the CI runner: on a mismatch it keeps the rendered
/// images as the `golden-failures` artifact (`.github/workflows/ci.yml`).
final bool skipGoldens = !Platform.isLinux;

Future<void> testExecutable(FutureOr<void> Function() testMain) =>
    Future.sync(testMain);
