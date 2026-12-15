/// Names (INDEX_SYNC_SPEC.md 5.6): `name_key`, valid names, extension,
/// the " (n)" suffix and file-system names.
///
/// Everything here is part of rules v1: a change is a new `rules_version`
/// (INVARIANTS.md rule 9).
library;

import '../text/case_folding.dart';
import '../text/unicode_normalization.dart';

/// Longest name in UTF-16 code units after NFC (SYNC-5.6-b).
const int maxNameLength = 255;

/// Replacement for an empty name (rules v1 text, SYNC-5.6-b).
const String emptyName = 'без имени';

/// SYNC-5.6-a: `casefold(NFC(name))` by the pinned Unicode 15.1 tables.
String nameKey(String name) => caseFold(nfc(name));

/// SYNC-5.6-b: makes [raw] a valid stored name: NFC; `/` and NUL → `_`;
/// `.` and `..` → `_`, `__`; empty → «без имени»; longer than 255 UTF-16
/// units → the stem is cut from its end, the extension kept.
String sanitizeName(String raw, {required bool isFile}) {
  var s = nfc(raw).replaceAll('/', '_').replaceAll('\u0000', '_');
  if (s.isEmpty) s = emptyName;
  if (s == '.') s = '_';
  if (s == '..') s = '__';
  return _fit(s, isFile: isFile);
}

String _fit(String s, {required bool isFile}) {
  if (s.length <= maxNameLength) return s;
  final (stem, ext) = isFile ? splitExtension(s) : (s, null);
  final tail = ext == null ? '' : '.$ext';
  final room = maxNameLength - tail.length;
  if (room < 1) return _cutUtf16(s, maxNameLength);
  return _cutUtf16(stem, room) + tail;
}

/// Cuts [s] to at most [n] UTF-16 units without splitting a surrogate pair.
String _cutUtf16(String s, int n) {
  if (s.length <= n) return s;
  if (n <= 0) return '';
  var end = n;
  final last = s.codeUnitAt(end - 1);
  if (last >= 0xD800 && last <= 0xDBFF) end--;
  return s.substring(0, end);
}

/// SYNC-5.6-c: the part after the LAST dot when the dot is not the first
/// character, followed by 1–16 code points, none of them a space.
/// Returns `(stem, extension or null)`.
(String, String?) splitExtension(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0) return (name, null);
  final ext = name.substring(dot + 1);
  final n = ext.runes.length;
  if (n < 1 || n > 16 || ext.contains(' ')) return (name, null);
  return (name.substring(0, dot), ext);
}

/// SYNC-5.6-d: the name for the [n]-th candidate (`n ≥ 2`):
/// `stem (n).ext`, stem cut so the result fits 255 units.
String suffixedName(String name, int n, {required bool isFile}) {
  final (stem, ext) = isFile ? splitExtension(name) : (name, null);
  final tail = ' ($n)${ext == null ? '' : '.$ext'}';
  final room = maxNameLength - tail.length;
  return _cutUtf16(stem, room < 0 ? 0 : room) + tail;
}

/// SYNC-5.6-d: [name] if its key is free, otherwise the smallest `n ≥ 2`
/// with a free `stem (n).ext`. A suffix is always added anew, even when the
/// stem already ends in " (k)".
String uniqueName(
  String name, {
  required bool isFile,
  required bool Function(String key) taken,
}) {
  if (!taken(nameKey(name))) return name;
  for (var n = 2; ; n++) {
    final candidate = suffixedName(name, n, isFile: isFile);
    if (!taken(nameKey(candidate))) return candidate;
  }
}

/// SYNC-5.4-n: `stem (<device>, DD.MM).ext` (no words: user decision of
/// 14.12.2026), date in UTC from the
/// message date (seconds).
String conflictCopyName(String name, String deviceName, int dateSeconds) {
  final dev = conflictDeviceLabel(deviceName);
  final d = DateTime.fromMillisecondsSinceEpoch(
    dateSeconds * 1000,
    isUtc: true,
  );
  String two(int v) => v.toString().padLeft(2, '0');
  final (stem, ext) = splitExtension(name);
  final tail =
      ' ($dev, ${two(d.day)}.${two(d.month)})'
      '${ext == null ? '' : '.$ext'}';
  final room = maxNameLength - tail.length;
  if (room < 1) return _cutUtf16(stem + tail, maxNameLength);
  return _cutUtf16(stem, room) + tail;
}

/// Longest device name inside a conflict copy name, UTF-16 units.
const int maxConflictDeviceLength = 64;

/// SYNC-5.4-n (revised before the v1 freeze, review R2): the device name as
/// it goes into a conflict copy name: NFC, `/` and NUL → `_`, cut to 64
/// UTF-16 units without splitting a surrogate pair; empty → «?».
String conflictDeviceLabel(String deviceName) {
  final s = nfc(deviceName).replaceAll('/', '_').replaceAll('\u0000', '_');
  final cut = _cutUtf16(s, maxConflictDeviceLength);
  return cut.isEmpty ? '?' : cut;
}

// ------------------------------------------------------------ file systems

const _windowsReserved = {
  'CON', 'PRN', 'AUX', 'NUL', //
  'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8', 'COM9',
  'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8', 'LPT9',
};

/// SYNC-5.6-e: [name] made valid for the file system of the device. On
/// Windows `< > : " / \ | ? *` and control characters → `_`, trailing dots
/// and spaces removed, reserved names (also with an extension) get `_`
/// appended. Elsewhere only `/` and NUL matter (already excluded). The name
/// in the storage does not change.
String fileSystemName(String name, {required bool windows}) {
  if (!windows) return name.isEmpty ? '_' : name;
  final b = StringBuffer();
  for (final r in name.runes) {
    final bad = r < 0x20 || '<>:"/\\|?*'.runes.contains(r);
    if (bad) {
      b.write('_');
    } else {
      b.writeCharCode(r);
    }
  }
  var s = b.toString();
  while (s.isNotEmpty && (s.endsWith('.') || s.endsWith(' '))) {
    s = s.substring(0, s.length - 1);
  }
  if (s.isEmpty) s = '_';
  final dot = s.indexOf('.');
  final base = (dot < 0 ? s : s.substring(0, dot)).toUpperCase();
  if (_windowsReserved.contains(base)) {
    s = dot < 0 ? '${s}_' : '${s.substring(0, dot)}_${s.substring(dot)}';
  }
  return s;
}

/// SYNC-5.6-e: file-system names for the children of one folder. Names that
/// collide after [fileSystemName] (and, on case-insensitive systems, after
/// case folding) get the suffix of 5.6-d. [entries] are `(name, isFile)` in
/// a stable order (the caller's listing order); the result keeps it.
List<String> fileSystemNames(
  List<(String, bool)> entries, {
  required bool windows,
  required bool caseInsensitive,
}) {
  String key(String s) => caseInsensitive ? caseFold(nfc(s)) : nfc(s);
  final used = <String>{};
  final out = <String>[];
  for (final (name, isFile) in entries) {
    final base = fileSystemName(name, windows: windows);
    var candidate = base;
    for (var n = 2; used.contains(key(candidate)); n++) {
      candidate = fileSystemName(
        suffixedName(base, n, isFile: isFile),
        windows: windows,
      );
    }
    used.add(key(candidate));
    out.add(candidate);
  }
  return out;
}
