// Unhandled Dart errors go to the app's diagnostic log (requirements 8.6;
// docs/ARCHITECTURE.md, section 6): the type, the first line of the text
// and the top of the stack, all scrubbed (INVARIANTS.md #25). A mark on
// disk makes the next start offer the report.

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

  static const _maxTextLength = 300;
  static const _stackLines = 12;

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
      final trace = _top(stack);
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

  /// The first line only: a framework error goes on with a dump of
  /// widgets, and those hold the texts on the screen.
  static String _firstLine(Object error) {
    String text;
    try {
      text = '$error';
    } on Object {
      return '';
    }
    // Scrubbed whole, then cut: a cut first could leave half a key or a
    // number too short for the patterns.
    final line = scrubText(text.split('\n').first.trim());
    return line.length > _maxTextLength
        ? line.substring(0, _maxTextLength)
        : line;
  }

  static String _top(StackTrace? stack) => stack == null
      ? ''
      : scrubText(stack.toString().split('\n').take(_stackLines).join('\n'));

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
