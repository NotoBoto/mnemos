// Unhandled Dart errors go to the app's diagnostic log (requirements 8.6;
// docs/ARCHITECTURE.md, section 6): the type, the first line of the text
// and the top of the stack, all scrubbed and cut after the first path,
// URI or quoted text (INVARIANTS.md #25). A mark on disk makes the next
// start offer the report.

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:mnemos_core/mnemos_core.dart';

import 'app_diag.dart';

/// Where an error was caught.
enum CrashSource { flutter, platform }

final class CrashCapture {
  CrashCapture(this.diag);

  final AppDiag diag;

  /// The empty file that says «the last run had an error»; in [dir].
  static const markerName = 'dart_error';

  /// Different errors written in one run; an error repeated every frame
  /// is written once.
  static const maxPerRun = 50;

  /// The folder of the mark (`<support>/diag`); null until it is known.
  String? dir;

  final Set<int> _seen = {};
  bool _marked = false;
  bool _busy = false;

  /// Takes over `FlutterError.onError` (the handler there before is still
  /// called: the console in debug builds) and `PlatformDispatcher.onError`.
  /// Returns what puts the old handlers back (tests).
  VoidCallback install() {
    final flutterBefore = FlutterError.onError;
    final platformBefore = PlatformDispatcher.instance.onError;
    FlutterError.onError = (details) {
      record(
        CrashSource.flutter,
        details.exception,
        details.stack,
        library: details.library,
        mark: !details.silent,
      );
      flutterBefore?.call(details);
    };
    PlatformDispatcher.instance.onError = (error, stack) {
      record(CrashSource.platform, error, stack);
      // Not «handled» unless the handler before says so: the engine still
      // prints the error, as without this one.
      return platformBefore?.call(error, stack) ?? false;
    };
    return () {
      FlutterError.onError = flutterBefore;
      PlatformDispatcher.instance.onError = platformBefore;
    };
  }

  void record(
    CrashSource source,
    Object error,
    StackTrace? stack, {
    String? library,
    bool mark = true,
  }) {
    if (_busy) return; // an error of the logging itself
    _busy = true;
    try {
      final type = '${error.runtimeType}';
      final trace = stack == null ? '' : scrubStack(stack);
      if (_seen.length >= maxPerRun || !_seen.add(Object.hash(type, trace))) {
        return;
      }
      diag.event(DiagLevel.error, 'dart error', {
        'source': source,
        'type': SafeText(type),
        'error': SafeText(_firstLine(error)),
        if (library != null) 'library': SafeText(library),
        if (trace.isNotEmpty) 'stack': SafeText(trace),
      });
      if (mark) _mark();
    } on Object {
      // Nothing more to do.
    } finally {
      _busy = false;
    }
  }

  /// A file error is written without its path: its message and the OS
  /// error code.
  static String _firstLine(Object error) {
    try {
      return scrubErrorText(
        error is FileSystemException
            ? [
                error.message,
                if (error.osError case final os?) '(OS error ${os.errorCode})',
              ].join(' ')
            : '$error',
      );
    } on Object {
      return ''; // its toString threw
    }
  }

  void _mark() {
    final d = dir;
    if (_marked || d == null) return;
    try {
      Directory(d).createSync(recursive: true);
      File('$d${Platform.pathSeparator}$markerName').writeAsStringSync('');
      _marked = true;
    } on FileSystemException {
      // The entry is in the log anyway.
    }
  }
}
