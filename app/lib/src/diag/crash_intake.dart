// What the last run left behind (requirements 8.6; docs/ARCHITECTURE.md,
// section 6): the mark of a Dart error, the mark a native crash handler
// wrote (Android: CrashGuard.kt; Windows: crash_guard.cpp) and, on
// Android 11+, the system's exit reasons. Each becomes an entry of the
// app's log; the marks are deleted.

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:mnemos_core/mnemos_core.dart';

import 'app_diag.dart';
import 'crash_capture.dart';

/// A native crash mark, checked line by line: only what the native
/// handlers write gets through.
final class NativeCrash {
  const NativeCrash(this.kind, this.lines, this.dropped);

  /// `java` or `seh`.
  final String kind;
  final List<String> lines;

  /// Lines that were not of the expected form (left out).
  final int dropped;

  static const _maxLines = 48;
  static final _head = RegExp(r'^mnemos-crash 1 (java|seh)$');
  static final _java = RegExp(
    r'^(ex|cause|at) [A-Za-z_$][A-Za-z0-9_$.<>-]{0,199}(:-?\d{1,6})?$',
  );
  static final _seh = RegExp(
    r'^code=([0-9A-F]{8}) offset=([0-9A-F]{1,16}) module=(exe|flutter|other)$',
  );

  /// Null when [text] is not a mark at all.
  static NativeCrash? parse(String text) {
    final all = text.split('\n').map((l) => l.trimRight()).toList();
    final head = _head.firstMatch(all.first);
    if (head == null) return null;
    final kind = head[1]!;
    final lines = <String>[];
    var dropped = 0;
    for (final l in all.skip(1)) {
      if (l.isEmpty) continue;
      if (lines.length >= _maxLines) {
        dropped++;
      } else if (kind == 'java' && _java.hasMatch(l)) {
        lines.add(l);
      } else if (kind == 'seh' && _seh.firstMatch(l) != null) {
        final m = _seh.firstMatch(l)!;
        lines.add(
          'code=${_groups(m[1]!)} offset=${_groups(m[2]!)} '
          'module=${m[3]}',
        );
      } else {
        dropped++;
      }
    }
    return NativeCrash(kind, lines, dropped);
  }

  /// Hex digits in fours: the log's scrubbing takes a long run of digits
  /// for an id.
  static String _groups(String hex) {
    final padded = hex.padLeft((hex.length + 3) ~/ 4 * 4, '0');
    return [
      for (var i = 0; i < padded.length; i += 4) padded.substring(i, i + 4),
    ].join(':');
  }
}

/// Names of `ApplicationExitInfo` reasons that CrashGuard reports.
const exitReasonNames = {
  4: 'crash',
  5: 'crash_native',
  6: 'anr',
  7: 'initialization_failure',
};

final class CrashIntake {
  CrashIntake({
    required this.dir,
    String? nativeDir,
    required this.diag,
    required this.android,
    required this.windows,
    MethodChannel? channel,
    int Function()? nowMs,
  }) : nativeDir = nativeDir ?? dir,
       channel = channel ?? diagChannel,
       _now = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  /// `<support>/diag`.
  final String dir;

  /// Where the native handler writes its mark; [dir] but for a test-backend
  /// build on Android.
  final String nativeDir;
  final AppDiag diag;
  final bool android;
  final bool windows;
  final MethodChannel channel;
  final int Function() _now;

  static const diagChannel = MethodChannel('io.github.notoboto.mnemos/diag');

  /// The mark of the native handlers (the same name in CrashGuard.kt).
  static const nativeMarkerName = 'native_crash';

  /// The time of the newest exit reason already taken, ms.
  static const exitSeenName = 'exit_seen';

  static const _maxMarkerBytes = 16 * 1024;

  String _path(String name) =>
      '${name == nativeMarkerName ? nativeDir : dir}'
      '${Platform.pathSeparator}$name';

  /// Takes the marks and exit reasons into the log. True when the last
  /// run had an error or a crash. Never throws. Called with the log open:
  /// a mark is deleted once its entry is written, so the entry must not
  /// be one that only waits in memory.
  Future<bool> run() async {
    var found = false;
    try {
      Directory(dir).createSync(recursive: true);
    } on FileSystemException {
      // The marks are then missing too.
    }
    if (_take(CrashCapture.markerName) != null) {
      // The error itself was written when it happened.
      diag.event(DiagLevel.info, 'last run: dart error');
      found = true;
    }
    final native = _take(nativeMarkerName);
    if (native != null) {
      found = true;
      final crash = NativeCrash.parse(native.text);
      diag.event(DiagLevel.error, 'last run: native crash', {
        'kind': SafeText(crash?.kind ?? 'unreadable'),
        'at_ms': native.modifiedMs,
        if (crash != null && crash.lines.isNotEmpty)
          'trace': SafeText(crash.lines.join('\n')),
        if (crash != null && crash.dropped > 0) 'dropped': crash.dropped,
      });
    }
    if (android && await _exitReasons()) found = true;
    return found;
  }

  /// [run] once the log is open ([AppDiag.open] has run). Not open
  /// (libsodium did not load): nothing is taken and the marks stay for
  /// the next start, false.
  Future<bool> runIfLogOpen() async => diag.opened && await run();

  /// Windows: names the mark's file to the native crash filter, which
  /// writes nothing until then. Called first thing; a mark of the last
  /// run stays where it is until [run] (a new crash writes over it).
  Future<void> arm() async {
    if (!windows) return;
    try {
      Directory(dir).createSync(recursive: true);
      await channel.invokeMethod<bool>('setCrashFile', _path(nativeMarkerName));
    } on Object {
      // No native handler in this build: nothing is caught natively.
    }
  }

  /// Reads and deletes a mark; null when there is none.
  ({String text, int modifiedMs})? _take(String name) {
    final f = File(_path(name));
    try {
      if (!f.existsSync()) return null;
      final modified = f.lastModifiedSync().millisecondsSinceEpoch;
      var text = '';
      try {
        final bytes = f.readAsBytesSync();
        text = String.fromCharCodes(
          bytes.take(_maxMarkerBytes).where((b) => b < 0x80),
        );
      } on FileSystemException {
        // There, but unreadable: still a mark.
      }
      f.deleteSync();
      return (text: text, modifiedMs: modified);
    } on FileSystemException {
      return null;
    }
  }

  Future<bool> _exitReasons() async {
    final seenFile = File(_path(exitSeenName));
    int? seen;
    try {
      if (seenFile.existsSync()) {
        seen = int.tryParse(seenFile.readAsStringSync().trim());
      }
    } on FileSystemException {
      seen = null;
    }
    void remember(int ms) {
      try {
        seenFile.writeAsStringSync('$ms', flush: true);
      } on FileSystemException {
        // Reported again next time.
      }
    }

    if (seen == null) {
      // The first run with this log: what the system remembers from
      // before is not this log's business.
      remember(_now());
      return false;
    }
    final List<Object?> list;
    try {
      list =
          await channel.invokeListMethod<Object?>('exitReasons', {
            'sinceMs': seen,
          }) ??
          const [];
    } on Object {
      return false;
    }
    var newest = seen;
    var found = false;
    for (final item in list) {
      if (item is! Map) continue;
      final reason = item['reason'];
      final status = item['status'];
      final time = item['timestamp'];
      if (reason is! int || time is! int || time <= seen) continue;
      final name = exitReasonNames[reason];
      if (name == null) continue;
      found = true;
      if (time > newest) newest = time;
      diag.event(DiagLevel.error, 'last run: process exit', {
        'reason': SafeText(name),
        if (status is int) 'status': status,
        'at_ms': time,
      });
    }
    if (newest != seen) remember(newest);
    return found;
  }
}
