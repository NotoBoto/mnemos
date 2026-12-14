import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// The four functions of TDLib's JSON interface (`td/telegram/td_json_client.h`).
///
/// Requests and responses are UTF-8 JSON strings. Implemented by [TdJsonFfi];
/// tests substitute a fake.
abstract interface class TdJsonApi {
  /// `td_create_client_id`: a new TDLib instance; it starts receiving requests
  /// only after the first [send] to it.
  int createClientId();

  /// `td_send`: asynchronous request; the answer arrives through [receive].
  void send(int clientId, String request);

  /// `td_receive`: the next response or update of any client, or null after
  /// [timeout] seconds. Blocks; must be called from one thread at a time.
  String? receive(double timeout);

  /// `td_execute`: synchronous request, only for methods TDLib marks as
  /// "can be called synchronously" (`getOption`, `setLogVerbosityLevel`, ...).
  String? execute(String request);
}

typedef _CreateClientIdC = Int32 Function();
typedef _CreateClientIdDart = int Function();
typedef _SendC = Void Function(Int32, Pointer<Utf8>);
typedef _SendDart = void Function(int, Pointer<Utf8>);
typedef _ReceiveC = Pointer<Utf8> Function(Double);
typedef _ReceiveDart = Pointer<Utf8> Function(double);
typedef _ExecuteC = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _ExecuteDart = Pointer<Utf8> Function(Pointer<Utf8>);

/// [TdJsonApi] over the native `tdjson` library loaded with `dart:ffi`.
final class TdJsonFfi implements TdJsonApi {
  TdJsonFfi._(DynamicLibrary lib, this.libraryPath)
    : _createClientId = lib
          .lookupFunction<_CreateClientIdC, _CreateClientIdDart>(
            'td_create_client_id',
          ),
      _send = lib.lookupFunction<_SendC, _SendDart>('td_send'),
      _receive = lib.lookupFunction<_ReceiveC, _ReceiveDart>('td_receive'),
      _execute = lib.lookupFunction<_ExecuteC, _ExecuteDart>('td_execute');

  /// Loads `tdjson` from [libraryPath], or from [defaultLibraryPath] if null.
  factory TdJsonFfi.open([String? libraryPath]) {
    final path = libraryPath ?? defaultLibraryPath();
    return TdJsonFfi._(DynamicLibrary.open(path), path);
  }

  /// The path the library was opened with; receiver isolates open the same one.
  final String libraryPath;

  final _CreateClientIdDart _createClientId;
  final _SendDart _send;
  final _ReceiveDart _receive;
  final _ExecuteDart _execute;

  @override
  int createClientId() => _createClientId();

  @override
  void send(int clientId, String request) {
    final native = request.toNativeUtf8();
    try {
      _send(clientId, native);
    } finally {
      malloc.free(native);
    }
  }

  @override
  String? receive(double timeout) => _copy(_receive(timeout));

  @override
  String? execute(String request) {
    final native = request.toNativeUtf8();
    try {
      return _copy(_execute(native));
    } finally {
      malloc.free(native);
    }
  }

  /// TDLib owns returned strings only until its next call on the same thread:
  /// copy at once.
  static String? _copy(Pointer<Utf8> result) =>
      result == nullptr ? null : result.toDartString();
}

/// Environment variable with an explicit path to `tdjson`, for tests and
/// tools that run outside a Flutter bundle (`flutter test`, `dart run`).
const tdjsonPathVariable = 'MNEMOS_TDJSON';

/// Where the plugin bundles `tdjson` on each platform (see the plugin's
/// android/, windows/, linux/, ios/ and macos/ folders).
String defaultLibraryPath() {
  final fromEnv = Platform.environment[tdjsonPathVariable];
  if (fromEnv != null && fromEnv.isNotEmpty) return fromEnv;
  if (Platform.isAndroid || Platform.isLinux) return 'libtdjson.so';
  if (Platform.isWindows) return 'tdjson.dll';
  if (Platform.isMacOS || Platform.isIOS) return 'tdjson.framework/tdjson';
  throw UnsupportedError(
    'TDLib: unsupported platform ${Platform.operatingSystem}',
  );
}
