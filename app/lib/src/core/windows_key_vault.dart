// The system key store on Windows (CRYPTO_SPEC.md, section 10; stage 3
// review, B5). `flutter_secure_storage_windows` kept every key of every
// profile in one DPAPI file, rewrote it in place on every write and deleted
// it when a read failed: a power cut or a second instance reading mid-write
// lost all keys. Here:
// - one file per name: `<app data>/keys/<hex of the name>.key`, so a write
//   touches one key only;
// - a write goes to `.tmp`, is flushed, the old file becomes `.bak`, and
//   the new one replaces it (`MoveFileEx` with REPLACE_EXISTING and
//   WRITE_THROUGH); a reader that finds no file or a damaged one falls back
//   to `.bak`;
// - a file is never deleted because it could not be read;
// - DPAPI (CurrentUser) with the name as extra entropy: a file renamed to
//   another key's name does not open;
// - one call at a time in the process; one process at a time by the
//   runner's mutex (`windows/runner/main.cpp`).
// Keys written by the plugin are moved over once, then its file goes.

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

import 'key_vault.dart';

/// Seals and opens the bytes of one key, bound to its [name].
abstract interface class KeySealer {
  Uint8List seal(String name, Uint8List plain);

  /// Throws when [sealed] is damaged or belongs to another name.
  Uint8List open(String name, Uint8List sealed);
}

/// DPAPI for the current user, without any prompt.
final class DpapiSealer implements KeySealer {
  const DpapiSealer();

  static const _uiForbidden = 0x1;

  static Uint8List _entropy(String name) =>
      Uint8List.fromList(utf8.encode('io.github.notoboto.mnemos/key/$name'));

  @override
  Uint8List seal(String name, Uint8List plain) => _run(name, plain, true);

  @override
  Uint8List open(String name, Uint8List sealed) => _run(name, sealed, false);

  static Uint8List _run(String name, Uint8List data, bool protect) => using((
    arena,
  ) {
    Pointer<CRYPT_INTEGER_BLOB> blob(Uint8List b) {
      final p = arena<Uint8>(b.isEmpty ? 1 : b.length);
      p.asTypedList(b.length).setAll(0, b);
      final out = arena<CRYPT_INTEGER_BLOB>();
      out.ref
        ..cbData = b.length
        ..pbData = p;
      return out;
    }

    final input = blob(data);
    final entropy = blob(_entropy(name));
    final output = arena<CRYPT_INTEGER_BLOB>();
    final Win32Result<bool> r = protect
        ? CryptProtectData(input, null, entropy, null, _uiForbidden, output)
        : CryptUnprotectData(input, null, entropy, null, _uiForbidden, output);
    // The plain bytes in native memory are zeroed either way.
    input.ref.pbData.asTypedList(data.length).fillRange(0, data.length, 0);
    if (!r.value || output.ref.pbData.address == 0) {
      throw KeyFileDamaged('DPAPI ${r.error}');
    }
    final out = output.ref.pbData.asTypedList(output.ref.cbData);
    try {
      return Uint8List.fromList(out);
    } finally {
      if (!protect) out.fillRange(0, out.length, 0);
      LocalFree(HLOCAL(output.ref.pbData.cast()));
    }
  });
}

/// A key file that does not open (damaged, or not this user's).
final class KeyFileDamaged implements Exception {
  const KeyFileDamaged(this.what);
  final String what;
  @override
  String toString() => 'KeyFileDamaged: $what';
}

/// Every name has its own file under [dir]; see the file header.
final class FileKeyVault implements KeyVault {
  FileKeyVault(
    this.dir, {
    KeySealer? sealer,
    this.legacyFile,
    this.readLegacy,
    void Function(String from, String to)? replace,
  }) : sealer = sealer ?? const DpapiSealer(),
       _replace = replace ?? _defaultReplace;

  /// `<app data>/keys`.
  final String dir;
  final KeySealer sealer;

  /// The plugin's `flutter_secure_storage.dat`, moved over once.
  final String? legacyFile;

  /// Reads [legacyFile]: name → base64 value. Throws when it cannot.
  final Map<String, String> Function(String path)? readLegacy;

  final void Function(String from, String to) _replace;

  static const _magic = [0x4d, 0x4b, 0x56, 0x31]; // MKV1
  static const _ext = '.key';
  static const _migrated = 'migrated';

  Future<void> _last = Future.value();
  bool _ready = false;

  /// One call at a time: a write never meets a read of the same file.
  Future<T> _serial<T>(FutureOr<T> Function() fn) {
    final next = _last.then((_) async {
      if (!_ready) {
        _migrate();
        _ready = true;
      }
      return fn();
    });
    _last = next.then<void>((_) {}, onError: (_) {});
    return next;
  }

  String _path(String name) {
    final hex = StringBuffer();
    for (final b in utf8.encode(name)) {
      hex.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return '$dir${Platform.pathSeparator}$hex$_ext';
  }

  static String? _nameOf(String file) {
    if (!file.endsWith(_ext)) return null;
    final hex = file.substring(0, file.length - _ext.length);
    if (hex.isEmpty || hex.length.isOdd) return null;
    final bytes = <int>[];
    for (var i = 0; i < hex.length; i += 2) {
      final b = int.tryParse(hex.substring(i, i + 2), radix: 16);
      if (b == null) return null;
      bytes.add(b);
    }
    try {
      return utf8.decode(bytes);
    } on FormatException {
      return null;
    }
  }

  @override
  Future<Uint8List?> read(String name) => _serial(() => _read(name));

  Uint8List? _read(String name) {
    final path = _path(name);
    Object? damage;
    for (final p in [path, '$path.bak']) {
      final f = File(p);
      if (!f.existsSync()) continue;
      try {
        return _unpack(name, f.readAsBytesSync());
      } on Object catch (e) {
        // Never deleted: the next file, or an error the caller shows.
        damage = e;
      }
    }
    if (damage != null) throw KeyFileDamaged('$name: $damage');
    return null;
  }

  Uint8List _unpack(String name, Uint8List sealed) {
    final plain = sealer.open(name, sealed);
    try {
      var ok = plain.length >= _magic.length;
      for (var k = 0; ok && k < _magic.length; k++) {
        ok = plain[k] == _magic[k];
      }
      if (!ok) throw const KeyFileDamaged('format');
      return Uint8List.fromList(plain.sublist(_magic.length));
    } finally {
      plain.fillRange(0, plain.length, 0);
    }
  }

  @override
  Future<void> write(String name, Uint8List value) =>
      _serial(() => _write(name, value));

  void _write(String name, Uint8List value) {
    Directory(dir).createSync(recursive: true);
    final plain = Uint8List(_magic.length + value.length)
      ..setAll(0, _magic)
      ..setAll(_magic.length, value);
    final Uint8List sealed;
    try {
      sealed = sealer.seal(name, plain);
    } finally {
      plain.fillRange(0, plain.length, 0);
    }
    final path = _path(name);
    final tmp = File('$path.tmp');
    final raf = tmp.openSync(mode: FileMode.write);
    try {
      raf.writeFromSync(sealed);
      raf.flushSync();
    } finally {
      raf.closeSync();
    }
    // Always one whole file: the new one, the old one, or the old as .bak.
    if (File(path).existsSync()) _replace(path, '$path.bak');
    _replace(tmp.path, path);
  }

  @override
  Future<void> delete(String name) => _serial(() => _delete(name));

  void _delete(String name) {
    final path = _path(name);
    for (final p in [path, '$path.bak', '$path.tmp']) {
      final f = File(p);
      if (f.existsSync()) f.deleteSync();
    }
  }

  @override
  Future<void> deletePrefix(String prefix) => _serial(() {
    for (final n in _names()) {
      if (n.startsWith(prefix)) _delete(n);
    }
  });

  @override
  Future<List<String>> names() => _serial(_names);

  List<String> _names() {
    final d = Directory(dir);
    if (!d.existsSync()) return [];
    final found = <String>{};
    for (final e in d.listSync(followLinks: false)) {
      var file = e.uri.pathSegments.last;
      if (file.endsWith('.bak')) file = file.substring(0, file.length - 4);
      final n = _nameOf(file);
      if (n != null) found.add(n);
    }
    return found.toList();
  }

  /// Moves the plugin's keys over once; its file goes only after every key
  /// is written here and reads back the same. A file that cannot be read is
  /// left as it is (never deleted).
  void _migrate() {
    final legacy = legacyFile;
    final reader = readLegacy;
    if (legacy == null || reader == null) return;
    final marker = File('$dir${Platform.pathSeparator}$_migrated');
    if (marker.existsSync()) return;
    if (!File(legacy).existsSync()) {
      Directory(dir).createSync(recursive: true);
      marker.writeAsStringSync('');
      return;
    }
    final Map<String, String> old;
    try {
      old = reader(legacy);
    } on Object {
      return;
    }
    for (final e in old.entries) {
      final Uint8List value;
      try {
        value = base64Decode(e.value);
      } on FormatException {
        continue;
      }
      // A key written here since wins over the plugin's copy.
      if (File(_path(e.key)).existsSync()) continue;
      _write(e.key, value);
      final back = _read(e.key);
      if (back == null || !_same(back, value)) {
        throw KeyFileDamaged('migration of ${e.key.length}-char name');
      }
    }
    marker.writeAsStringSync('');
    File(legacy).deleteSync();
  }

  static bool _same(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static void _defaultReplace(String from, String to) {
    if (!Platform.isWindows) {
      File(from).renameSync(to);
      return;
    }
    using((arena) {
      final r = MoveFileEx(
        arena.pcwstr(from),
        arena.pcwstr(to),
        MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
      );
      if (!r.value) {
        throw FileSystemException('MoveFileEx ${r.error}', from);
      }
    });
  }
}

/// Reads the plugin's `flutter_secure_storage.dat`: DPAPI without entropy
/// over a JSON object of base64 strings. Throws when it cannot; never
/// deletes it.
Map<String, String> readPluginFile(String path) {
  final sealed = File(path).readAsBytesSync();
  final plain = using((arena) {
    final p = arena<Uint8>(sealed.isEmpty ? 1 : sealed.length);
    p.asTypedList(sealed.length).setAll(0, sealed);
    final input = arena<CRYPT_INTEGER_BLOB>();
    input.ref
      ..cbData = sealed.length
      ..pbData = p;
    final output = arena<CRYPT_INTEGER_BLOB>();
    final r = CryptUnprotectData(input, null, null, null, 0x1, output);
    if (!r.value || output.ref.pbData.address == 0) {
      throw KeyFileDamaged('legacy DPAPI ${r.error}');
    }
    final out = output.ref.pbData.asTypedList(output.ref.cbData);
    try {
      return utf8.decode(out);
    } finally {
      out.fillRange(0, out.length, 0);
      LocalFree(HLOCAL(output.ref.pbData.cast()));
    }
  });
  final decoded = jsonDecode(plain);
  if (decoded is! Map) throw const FormatException('not an object');
  return {
    for (final e in decoded.entries)
      if (e.key is String && e.value is String)
        e.key as String: e.value as String,
  };
}
