/// TEMPORARY Windows implementation of flutter_secure_storage: every value is
/// encrypted with DPAPI (`CryptProtectData`, bound to the Windows user) and
/// kept in its own file under `%LOCALAPPDATA%\mnemos-dev\secure-storage\`.
/// See pubspec.yaml for why it exists.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';

final class _Blob extends Struct {
  @Uint32()
  external int cbData;
  external Pointer<Uint8> pbData;
}

typedef _ProtectC = Int32 Function(
  Pointer<_Blob>,
  Pointer<Utf16>,
  Pointer<_Blob>,
  Pointer<Void>,
  Pointer<Void>,
  Uint32,
  Pointer<_Blob>,
);
typedef _ProtectDart = int Function(
  Pointer<_Blob>,
  Pointer<Utf16>,
  Pointer<_Blob>,
  Pointer<Void>,
  Pointer<Void>,
  int,
  Pointer<_Blob>,
);
typedef _UnprotectC = Int32 Function(
  Pointer<_Blob>,
  Pointer<Pointer<Utf16>>,
  Pointer<_Blob>,
  Pointer<Void>,
  Pointer<Void>,
  Uint32,
  Pointer<_Blob>,
);
typedef _UnprotectDart = int Function(
  Pointer<_Blob>,
  Pointer<Pointer<Utf16>>,
  Pointer<_Blob>,
  Pointer<Void>,
  Pointer<Void>,
  int,
  Pointer<_Blob>,
);

/// CRYPTPROTECT_UI_FORBIDDEN: never show a prompt.
const _uiForbidden = 0x1;

final class _Dpapi {
  _Dpapi() {
    final crypt32 = DynamicLibrary.open('crypt32.dll');
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    _protect = crypt32.lookupFunction<_ProtectC, _ProtectDart>(
      'CryptProtectData',
    );
    _unprotect = crypt32.lookupFunction<_UnprotectC, _UnprotectDart>(
      'CryptUnprotectData',
    );
    _localFree = kernel32
        .lookupFunction<
          Pointer<Void> Function(Pointer<Void>),
          Pointer<Void> Function(Pointer<Void>)
        >('LocalFree');
  }

  late final _ProtectDart _protect;
  late final _UnprotectDart _unprotect;
  late final Pointer<Void> Function(Pointer<Void>) _localFree;

  Uint8List _run(Uint8List data, bool protect) => using((arena) {
    final input = arena<_Blob>();
    final output = arena<_Blob>();
    final buf = arena<Uint8>(data.isEmpty ? 1 : data.length);
    buf.asTypedList(data.length).setAll(0, data);
    input.ref
      ..cbData = data.length
      ..pbData = buf;
    final ok = protect
        ? _protect(
            input,
            nullptr,
            nullptr,
            nullptr,
            nullptr,
            _uiForbidden,
            output,
          )
        : _unprotect(
            input,
            nullptr,
            nullptr,
            nullptr,
            nullptr,
            _uiForbidden,
            output,
          );
    // Zero the plaintext copy in native memory before it is freed.
    buf.asTypedList(data.length).fillRange(0, data.length, 0);
    if (ok == 0) throw StateError('DPAPI failed');
    final result = Uint8List.fromList(
      output.ref.pbData.asTypedList(output.ref.cbData),
    );
    if (!protect) {
      output.ref.pbData
          .asTypedList(output.ref.cbData)
          .fillRange(0, output.ref.cbData, 0);
    }
    _localFree(output.ref.pbData.cast());
    return result;
  });

  Uint8List protect(Uint8List data) => _run(data, true);
  Uint8List unprotect(Uint8List data) => _run(data, false);
}

/// Registered by Flutter as the Windows implementation (pubspec.yaml).
final class FlutterSecureStorageWindows extends FlutterSecureStoragePlatform {
  static void registerWith() {
    FlutterSecureStoragePlatform.instance = FlutterSecureStorageWindows();
  }

  final _dpapi = _Dpapi();

  Directory get _dir {
    // Temporary development stand-in: never in a release build.
    if (const bool.fromEnvironment('dart.vm.product')) {
      throw StateError(
        'DPAPI stand-in of flutter_secure_storage is for development only',
      );
    }
    final local = Platform.environment['LOCALAPPDATA'];
    if (local == null || local.isEmpty) {
      throw StateError('LOCALAPPDATA is not set');
    }
    return Directory('$local\\mnemos-dev\\secure-storage');
  }

  File _file(String key) =>
      File('${_dir.path}\\${base64Url.encode(utf8.encode(key))}.dpapi');

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) async {
    await _dir.create(recursive: true);
    final file = _file(key);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsBytes(
      _dpapi.protect(Uint8List.fromList(utf8.encode(value))),
      flush: true,
    );
    await tmp.rename(file.path);
  }

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async {
    final file = _file(key);
    if (!await file.exists()) return null;
    return utf8.decode(_dpapi.unprotect(await file.readAsBytes()));
  }

  @override
  Future<bool> containsKey({
    required String key,
    required Map<String, String> options,
  }) => _file(key).exists();

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) async {
    final file = _file(key);
    if (await file.exists()) await file.delete();
  }

  @override
  Future<Map<String, String>> readAll({
    required Map<String, String> options,
  }) async {
    final result = <String, String>{};
    if (!await _dir.exists()) return result;
    await for (final e in _dir.list()) {
      if (e is! File || !e.path.endsWith('.dpapi')) continue;
      final name = e.uri.pathSegments.last;
      final key = utf8.decode(
        base64Url.decode(name.substring(0, name.length - 6)),
      );
      result[key] = utf8.decode(_dpapi.unprotect(await e.readAsBytes()));
    }
    return result;
  }

  @override
  Future<void> deleteAll({required Map<String, String> options}) async {
    if (await _dir.exists()) await _dir.delete(recursive: true);
  }
}
