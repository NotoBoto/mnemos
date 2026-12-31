// The app's own diagnostic log (requirements 8.6; INVARIANTS.md #25;
// docs/ARCHITECTURE.md, section 6): the core's DiagLog over a file in the
// app's data folder, its key in the system key store. Until the key store
// is ready the entries wait in memory; text is scrubbed before it waits.

import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:mnemos_core/mnemos_core.dart';

import '../core/key_vault.dart';
import '../lock/app_lock.dart' show AppLock;
import 'app_diag_store.dart';
import 'crash_capture.dart';
import 'crash_intake.dart';

final class _Waiting {
  const _Waiting(this.timeMs, this.level, this.event, this.fields);
  final int timeMs;
  final DiagLevel level;
  final String event;
  final Map<String, Object?> fields;
}

final class AppDiag {
  AppDiag({int Function()? nowMs, this.echo = kDebugMode})
    : _now = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  /// The log's key in the key store. Under `mnemos.`, so the wipe of the
  /// local data (`LocalDataWiper`) deletes it with the profiles' keys.
  static const keyName = 'mnemos.app.diag';

  /// The file, in the folder given to [open].
  static const fileName = 'app.log';

  /// Everything the app keeps in the folder of the log.
  static const filesOnDisk = [
    fileName,
    '$fileName.tmp',
    CrashCapture.markerName,
    CrashIntake.nativeMarkerName,
    CrashIntake.exitSeenName,
  ];

  /// Entries kept while the log is not open; the oldest go first.
  static const maxWaiting = 200;

  /// Debug builds: every line goes to the console too.
  final bool echo;
  final int Function() _now;
  final Queue<_Waiting> _waiting = Queue();
  DiagLog? _log;
  AppDiagStore? _store;
  int _limitKib = 0;
  int? _stamp;

  /// [open] has run: entries go to the log (its file or, after a failure,
  /// its memory) and no longer wait.
  bool get opened => _log != null;

  /// The log writes to its file (not only to memory).
  bool get onDisk => _store != null;

  /// One line of the app's diagnostics (`diagLineProvider`).
  void line(String text) => event(DiagLevel.info, text);

  /// An entry. [event] is fixed text of the code; values go to [fields]:
  /// numbers, enums, [Redacted] or [SafeText] — never a plain `String`.
  void event(
    DiagLevel level,
    String event, [
    Map<String, Object?> fields = const {},
  ]) {
    try {
      final safe = scrubText(event);
      if (echo) debugPrint('mnemos.diag ${level.name} $safe');
      final log = _log;
      if (log != null) {
        log.log(level, safe, fields); // scrubs the values itself
        return;
      }
      final f = <String, Object?>{
        for (final MapEntry(:key, :value) in fields.entries)
          key: switch (value) {
            // Scrubbed now: nothing personal waits in memory as text.
            SafeText(:final text) => SafeText(scrubText(text)),
            _ => value,
          },
      };
      _waiting.add(_Waiting(_now(), level, safe, f));
      while (_waiting.length > maxWaiting) {
        _waiting.removeFirst();
      }
    } on Object {
      // The log is only diagnostics: a full disk or a bad value must not
      // break what was being logged.
    }
  }

  /// Opens the log in [dir] (made if missing) with the key from [vault].
  /// No key but a file: the file starts anew — it is a log, not data.
  /// Never throws: on a failure the log stays in memory for this run.
  Future<void> open({
    required KeyVault vault,
    required CryptoPrimitives crypto,
    required String dir,
    required int limitKib,
  }) async {
    if (_log != null) return;
    // The setting may change while the key store is awaited
    // (setLimitKib): the file and the log both take the value of then.
    _limitKib = limitKib;
    String? failure;
    try {
      // An unfinished wipe of the local data deletes every `mnemos.*`
      // key and then checks that none is left: no new key meanwhile.
      if (await vault.read(AppLock.wipingName) != null) {
        failure = 'wipe pending';
      } else {
        Directory(dir).createSync(recursive: true);
        final file = File('$dir${Platform.pathSeparator}$fileName');
        var key = await vault.read(keyName);
        if (key == null || key.length != CryptoSizes.key) {
          if (file.existsSync()) file.deleteSync();
          key = crypto.randomBytes(CryptoSizes.key);
          await vault.write(keyName, key);
        }
        if (_log != null) return; // a second open() won meanwhile
        final store = AppDiagStore(file, maxFileBytes: _limitKib * 1024)
          ..read();
        _store = store;
        _log = openDiagLog(crypto, key, store, _limitKib, _time);
      }
    } on Object catch (e) {
      failure = '${e.runtimeType}';
      _store = null;
    }
    _log ??= DiagLog(
      crypto: crypto,
      key: crypto.randomKey(),
      store: MemoryDiagStore(),
      nowMs: _time,
    );
    final waiting = _waiting.toList();
    _waiting.clear();
    for (final w in waiting) {
      _stamp = w.timeMs;
      try {
        _log!.log(w.level, w.event, w.fields);
      } on Object {
        // Skipped: see event().
      }
    }
    _stamp = null;
    if (failure != null) {
      event(DiagLevel.warning, 'diag log in memory only', {
        'cause': SafeText(failure),
      });
    }
  }

  int _time() => _stamp ?? _now();

  /// The setting «Размер журнала ошибок» changed.
  void setLimitKib(int kib) {
    if (kib == _limitKib || kib <= 0) return;
    _limitKib = kib;
    final log = _log;
    if (log == null) return;
    setDiagLimit(log, kib);
    event(DiagLevel.info, 'diag log limit', {'kib': kib});
  }

  /// The wipe of the local data (`LocalDataWiper`): the entries are gone
  /// and so are the files in [dir] (the log and what a crash leaves). The
  /// rest of this run is logged in memory only. A file that cannot be
  /// deleted now is unreadable (its key is gone) and goes at the next
  /// [open].
  void erase(String dir) {
    _waiting.clear();
    _store = null;
    final old = _log;
    if (old != null) {
      _log = DiagLog(
        crypto: old.crypto,
        key: old.crypto.randomKey(),
        store: MemoryDiagStore(),
        nowMs: _time,
      );
      old.dispose();
    }
    for (final name in filesOnDisk) {
      try {
        final f = File('$dir${Platform.pathSeparator}$name');
        if (f.existsSync()) f.deleteSync();
      } on FileSystemException {
        // See above.
      }
    }
  }

  /// Every entry, oldest first: those in the log, then those waiting.
  List<DiagEntry> entries() {
    final out = <DiagEntry>[];
    try {
      out.addAll(_log?.entries() ?? const []);
    } on Object {
      // Unreadable: the waiting ones are still shown.
    }
    for (final w in _waiting) {
      out.add(
        DiagEntry(w.timeMs, w.level, w.event, {
          for (final MapEntry(:key, :value) in w.fields.entries)
            key: switch (value) {
              null || bool() || int() || double() => value,
              Enum() => value.name,
              Duration() => value.inMilliseconds,
              SafeText(:final text) => text,
              // Labelled only by the log itself.
              _ => '<redacted>',
            },
        }),
      );
    }
    return out;
  }

  void dispose() {
    _log?.dispose();
    _log = null;
    _store = null;
  }
}
