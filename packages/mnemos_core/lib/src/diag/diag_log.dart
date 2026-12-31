/// Diagnostic log (MNEMOS_REQUIREMENTS.md 8.6, INVARIANTS.md #25,
/// docs/ARCHITECTURE.md section 6): ring-shaped, encrypted, scrubbed when
/// written — never when sent.
///
/// Personal values reach the log only through [Redacted] wrappers, which
/// are written as anonymous labels. Free text (events, exception messages,
/// stack traces) is scrubbed by patterns before it is sealed. Plain
/// `String` field values are refused: a file name could hide in them.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

import '../crypto/bytes.dart';
import '../crypto/primitives.dart';

/// Severity of a log entry.
enum DiagLevel { debug, info, warning, error }

// ============================================================== wrappers

/// A personal value that is logged only as an anonymous label.
sealed class Redacted {
  const Redacted();
}

final class _Labelled extends Redacted {
  const _Labelled(this.kind, this.value);
  final String kind;
  final String value;
}

final class _Sized extends Redacted {
  const _Sized(this.kind, this.length);
  final String kind;
  final int length;
}

/// Constructors of [Redacted] values (docs/ARCHITECTURE.md, section 6).
abstract final class Redact {
  /// File or folder name: `name#3f2a` (the same name gives the same label
  /// within one log key, nothing more).
  static Redacted name(String value) => _Labelled('name', value);

  /// File system path or URI: «path of length 42».
  static Redacted path(String value) => _Sized('path', value.length);

  /// Phone number: only that there was one.
  static Redacted phone(String value) => const _Sized('phone', 0);

  /// Chat (channel) id or title: `chat#…` label.
  static Redacted chat(Object value) => _Labelled('chat', '$value');

  /// Key, token, password, recovery phrase: only its length.
  static Redacted secret(Object value) => _Sized('secret', switch (value) {
    final Uint8List b => b.length,
    final String s => s.length,
    _ => 0,
  });

  /// Share link or any URL: «link».
  static Redacted link(String value) => const _Sized('link', 0);
}

/// A string the code states is free of personal data (a request name, an
/// enum-like state). It is still scrubbed by patterns.
final class SafeText {
  const SafeText(this.text);
  final String text;
}

// ============================================================== scrubbing

final List<(RegExp, String Function(Match))> _patterns = [
  // Quoted strings in exception messages (file names, paths).
  (
    RegExp(r'''(['"])(?:(?!\1).){1,}?\1'''),
    // A label of an earlier pass stays as it is (scrubbing twice changes
    // nothing).
    (m) => _textLabel.hasMatch(m[0]!)
        ? m[0]!
        : '${m[1]}<text ${m[0]!.length - 2}>${m[1]}',
  ),
  // URIs except Dart package and library locations in stack traces.
  (
    RegExp(r'\b(?!package:|dart:)[a-zA-Z][a-zA-Z0-9+.-]*://\S+'),
    (m) => '<uri>',
  ),
  (RegExp(r'\bt\.me/\S+', caseSensitive: false), (m) => '<link>'),
  // Windows paths (drive and UNC), then Unix paths after a boundary.
  (RegExp(r'\b[A-Za-z]:[\\/][^\s,;)]*'), (m) => '<path>'),
  (RegExp(r'\\\\[^\s\\]+\\[^\s,;)]*'), (m) => '<path>'),
  (RegExp(r'(?<=^|[\s(=\[,])~?/[^\s,;)]+'), (m) => '<path>'),
  // Phone numbers (+ and 7–15 digits, with separators).
  (RegExp(r'\+\d[\d\s()-]{6,18}\d'), (m) => '<phone>'),
  // Long hex and base64-like runs (keys, tokens): at least one digit.
  (RegExp(r'\b[0-9a-fA-F]{17,}\b'), (m) => '<hex>'),
  (
    RegExp(r'(?=[A-Za-z0-9+/_=-]*\d)[A-Za-z0-9+/_-]{17,}={0,2}'),
    (m) => _isFrameRun(m) ? m[0]! : '<b64>',
  ),
  // Share fragments.
  (RegExp(r'#[A-Za-z0-9_-]{8,}'), (m) => '#<fragment>'),
  // Numbers of 5 digits and more (chat and message ids, phone tails).
  (RegExp(r'-?\d{5,}'), (m) => '<num>'),
];

/// What the quoted-text pattern itself writes (its length may have become
/// `<num>`).
final _textLabel = RegExp(r'''^(['"])<text (?:\d+|<num>)>\1$''');

/// The rest of a Dart frame's location after `(package:`: lower-case path,
/// `.dart`, line and column, the closing bracket.
final _dartLocation = RegExp(
  r'(?<=\(package:)[a-z0-9_]+(?:/[a-z0-9_]+)+(?:\.[a-z0-9_]+)*\.dart'
  r':\d+(?::\d+)?\)',
);

/// A class name R8 makes for a lambda: `MainActivity$$ExternalSyntheticLambda0`.
final _r8Class = RegExp(
  r'(?<=\$\$)ExternalSynthetic[A-Za-z]{1,20}\d{1,3}(?![A-Za-z0-9+/_=-])',
);
final _digit = RegExp(r'\d');

/// Whether a long run is part of a stack frame, not a key or a token. More
/// than 4 digits in it: not taken for a path of source code.
bool _isFrameRun(Match m) =>
    _r8Class.matchAsPrefix(m.input, m.start) != null ||
    (_dartLocation.matchAsPrefix(m.input, m.start) != null &&
        _digit.allMatches(m[0]!).length <= 4);

/// Scrubs free text (exception messages, stack traces) by the patterns of
/// MNEMOS_REQUIREMENTS.md 8.6.
String scrubText(String text) {
  var out = text;
  for (final (re, f) in _patterns) {
    out = out.replaceAllMapped(re, f);
  }
  return out;
}

const _maxErrorLength = 300;
const _stackLines = 12;

/// How `dart:io` (which the core does not import) writes the path of a file
/// error, and what comes after it.
final _filePath = RegExp(r", path = '.*$");
final _osError = RegExp(r'\(OS Error: .*, errno = (\d+)\)$');

/// The text of a foreign error for the log: its first line only (a
/// framework error goes on with a dump of widgets, a database error with
/// the values of the statement), scrubbed, then cut ([_cut]). A file error
/// is written without its path: its message and the OS error code. Empty
/// when the error's `toString` throws.
String scrubError(Object error) {
  String text;
  try {
    text = '$error'.split('\n').first.trim();
  } on Object {
    return '';
  }
  var os = '';
  if (_filePath.hasMatch(text)) {
    if (_osError.firstMatch(text) case final m?) os = ' (OS error ${m[1]})';
    text = text.replaceFirst(_filePath, '');
  }
  // Scrubbed whole, then cut: a cut first could leave half a key or a
  // number too short for the patterns.
  final line = _cut(scrubText(text));
  return (line.length > _maxErrorLength
          ? line.substring(0, _maxErrorLength)
          : line) +
      os;
}

/// The top of a stack for the log, each line scrubbed and cut.
String scrubStack(StackTrace stack) => stack
    .toString()
    .split('\n')
    .take(_stackLines)
    .map((l) => _cut(scrubText(l)))
    .join('\n');

/// What [scrubText] leaves in place of a path, a URI, a link or quoted
/// text.
final _marker = RegExp(r'''<path>|<uri>|<link>|(['"])<text \d+>\1''');
final _quote = RegExp('[\'"`\u2018\u2019\u201C\u201D\u00AB\u00BB]');

/// Cuts a scrubbed line of foreign text right after the first marker of
/// a path, a URI or quoted text, and at any quote left before it. The
/// patterns end a path at its first space and quoted text at its first
/// inner quote, so what follows a marker may be the rest of a name
/// (`'<text 29>'s photo.jpg'`, `<path> Photos/tax return.jpg`), and a
/// quote left over is quoted text the patterns did not close.
String _cut(String line) {
  final marker = _marker.firstMatch(line);
  var end = marker?.end ?? line.length;
  final quote = line.indexOf(_quote);
  if (quote >= 0 && quote < (marker?.start ?? line.length)) end = quote;
  return end < line.length ? '${line.substring(0, end).trimRight()}…' : line;
}

// ================================================================ storage

/// Where sealed log records are kept (memory, a file of the host).
abstract interface class DiagStore {
  /// Records, oldest first.
  List<Uint8List> read();
  void append(Uint8List record);

  /// Drops the [count] oldest records.
  void dropOldest(int count);
}

final class MemoryDiagStore implements DiagStore {
  final List<Uint8List> records = [];

  @override
  List<Uint8List> read() => List.of(records);

  @override
  void append(Uint8List record) => records.add(record);

  @override
  void dropOldest(int count) =>
      records.removeRange(0, count.clamp(0, records.length));
}

/// One decrypted entry.
final class DiagEntry {
  const DiagEntry(this.timeMs, this.level, this.event, this.fields);
  final int timeMs;
  final DiagLevel level;
  final String event;
  final Map<String, Object?> fields;

  @override
  String toString() {
    final t = DateTime.fromMillisecondsSinceEpoch(timeMs, isUtc: true);
    final f = fields.isEmpty ? '' : ' ${jsonEncode(fields)}';
    return '${t.toIso8601String()} ${level.name} $event$f';
  }
}

// ==================================================================== log

/// Default size limit of one log (setting, category 18).
const int defaultDiagLimitBytes = 1024 * 1024;

final class DiagLog {
  /// [key]: the local cache key (CRYPTO_SPEC.md 10); the log keeps a copy
  /// and wipes it in [dispose]. [nowMs] gives the time of entries.
  DiagLog({
    required this.crypto,
    required this._key,
    required this.store,
    required this.nowMs,
    this.limitBytes = defaultDiagLimitBytes,
  }) : _labelKey = crypto.randomKey();

  final CryptoPrimitives crypto;
  final DiagStore store;
  final int Function() nowMs;

  /// Followed from the next entry on (the setting may change).
  int limitBytes;
  final SecureKey _key;
  bool _disposed = false;

  /// Random key of this log session for name labels: the same name gives
  /// the same label within a session, and labels cannot be matched across
  /// sessions (no new KDF context, CRYPTO_SPEC.md 3).
  final SecureKey _labelKey;

  static final _ad = Uint8List.fromList(utf8.encode('mnemos-diag-v1'));

  void debug(String event, [Map<String, Object?> fields = const {}]) =>
      log(DiagLevel.debug, event, fields);
  void info(String event, [Map<String, Object?> fields = const {}]) =>
      log(DiagLevel.info, event, fields);
  void warning(String event, [Map<String, Object?> fields = const {}]) =>
      log(DiagLevel.warning, event, fields);

  /// An error with its exception text ([scrubError]) and stack
  /// ([scrubStack]).
  void error(
    String event,
    Object error, [
    StackTrace? stack,
    Map<String, Object?> fields = const {},
  ]) => log(DiagLevel.error, event, {
    ...fields,
    'error': SafeText('${error.runtimeType}: ${scrubError(error)}'),
    if (stack != null) 'stack': SafeText(scrubStack(stack)),
  });

  /// Writes one entry. Field values: `null`, `bool`, `int`, `double`,
  /// [Enum], [Duration], [Redacted] or [SafeText]; anything else (a plain
  /// `String` in particular) is an [ArgumentError]. A store that fails (a
  /// full disk) loses the entry and nothing else: what is logged goes on.
  /// After [dispose] nothing is written.
  void log(DiagLevel level, String event, Map<String, Object?> fields) {
    if (_disposed) return;
    final f = <String, Object?>{
      for (final MapEntry(:key, :value) in fields.entries)
        scrubText(key): _render(value),
    };
    final plain = utf8.encode(
      jsonEncode({
        't': nowMs(),
        'l': level.index,
        'e': scrubText(event),
        if (f.isNotEmpty) 'f': f,
      }),
    );
    final nonce = crypto.randomBytes(CryptoSizes.nonce);
    final ct = crypto.aeadEncrypt(
      key: _key,
      nonce: nonce,
      plaintext: Uint8List.fromList(plain),
      ad: _ad,
    );
    try {
      store.append(concatBytes([nonce, ct]));
      _trim();
    } on Exception {
      // The log is only diagnostics.
    }
  }

  Object? _render(Object? v) => switch (v) {
    null || bool() || int() || double() => v,
    Enum() => v.name,
    Duration() => v.inMilliseconds,
    SafeText() => scrubText(v.text),
    _Labelled() => '${v.kind}#${_label(v.value)}',
    _Sized(:final kind, :final length) =>
      length > 0 ? '<$kind len $length>' : '<$kind>',
    _ => throw ArgumentError(
      'log fields take numbers, enums, Redacted or SafeText, not '
      '${v.runtimeType}',
    ),
  };

  String _label(String value) => hexOf(
    crypto.blake2b(Uint8List.fromList(utf8.encode(value)), key: _labelKey),
  ).substring(0, 4);

  void _trim() {
    final records = store.read();
    var total = records.fold(0, (n, r) => n + r.length);
    var drop = 0;
    while (total > limitBytes && drop < records.length - 1) {
      total -= records[drop++].length;
    }
    if (drop > 0) store.dropOldest(drop);
  }

  /// Every readable entry, oldest first (for «Сообщить об ошибке»; the
  /// user sees all of it before saving, requirement 8.6).
  List<DiagEntry> entries() {
    final out = <DiagEntry>[];
    if (_disposed) return out;
    for (final r in store.read()) {
      if (r.length < CryptoSizes.nonce + CryptoSizes.mac) continue;
      try {
        final plain = crypto.aeadDecrypt(
          key: _key,
          nonce: Uint8List.sublistView(r, 0, CryptoSizes.nonce),
          ciphertext: Uint8List.sublistView(r, CryptoSizes.nonce),
          ad: _ad,
        );
        final m = jsonDecode(utf8.decode(plain)) as Map<String, Object?>;
        out.add(
          DiagEntry(
            m['t']! as int,
            DiagLevel.values[m['l']! as int],
            m['e']! as String,
            (m['f'] as Map<String, Object?>?) ?? const {},
          ),
        );
      } on Object {
        // A damaged record is skipped; the log is only diagnostics.
      }
    }
    return out;
  }

  /// The report text: every entry, one per line.
  String report() => entries().join('\n');

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _key.dispose();
    _labelKey.dispose();
  }
}
