import 'dart:async';
import 'dart:convert';

import 'native.dart';
import 'receiver.dart';

/// A TDLib object as JSON. Typed models come in stage 2 (plan 0b §9).
typedef TdObject = Map<String, dynamic>;

/// TDLib answered a request with an `error` object.
final class TdError implements Exception {
  const TdError(this.code, this.message, this.request);

  final int code;
  final String message;

  /// `@type` of the failed request.
  final String request;

  @override
  String toString() => 'TdError($code, $message) for $request';
}

/// TDLib log verbosity set by [TdJson.open]: 1 = errors only (plan 0b §9).
/// Higher levels may write personal data to the log (INVARIANTS.md #25).
const defaultLogVerbosity = 1;

/// Entry point to TDLib in this process: synchronous requests and clients.
///
/// One instance per process: it owns the only `td_receive` loop.
final class TdJson {
  TdJson._(this.api, this._startEvents);

  /// Loads `tdjson` and sets the log verbosity to [logVerbosity].
  factory TdJson.open({
    String? libraryPath,
    int logVerbosity = defaultLogVerbosity,
  }) {
    final api = TdJsonFfi.open(libraryPath);
    final td = TdJson._(api, () => TdReceiverIsolate.start(api.libraryPath));
    td.execute({
      '@type': 'setLogVerbosityLevel',
      'new_verbosity_level': logVerbosity,
    });
    return td;
  }

  /// For tests: any [TdJsonApi] and event source.
  TdJson.custom(this.api, Future<TdEventSource> Function() startEvents)
    : _startEvents = startEvents;

  final TdJsonApi api;
  final Future<TdEventSource> Function() _startEvents;

  Future<TdEventSource>? _source;
  StreamSubscription<TdObject>? _subscription;
  final Map<int, TdClient> _clients = {};

  /// `td_execute`. Throws [TdError] if TDLib answers with `error`.
  TdObject execute(TdObject request) {
    final result = api.execute(jsonEncode(request));
    if (result == null) {
      throw TdError(0, 'no result', request['@type'] as String? ?? '?');
    }
    return _throwIfError(jsonDecode(result) as TdObject, request);
  }

  /// TDLib version, e.g. `1.8.71` (`getOption("version")` via `td_execute`).
  String version() => _optionString('version');

  /// The TDLib commit the library was built from.
  String commitHash() => _optionString('commit_hash');

  String _optionString(String name) {
    final value = execute({'@type': 'getOption', 'name': name});
    return value['value'] as String;
  }

  /// Creates a TDLib instance and starts the receiver on first use.
  Future<TdClient> createClient() async {
    await (_source ??= _startReceiver());
    if (_subscription == null) throw StateError('TDLib receiver stopped');
    final id = api.createClientId();
    final client = TdClient._(this, id);
    _clients[id] = client;
    // A client starts working on its first request (td_json_client.h).
    client._sendRaw({'@type': 'getOption', 'name': 'version'}, null);
    return client;
  }

  Future<TdEventSource> _startReceiver() async {
    final source = await _startEvents();
    _subscription = source.events.listen(
      _dispatch,
      onError: (Object e, StackTrace s) {
        for (final c in _clients.values.toList()) {
          c._fail(e, s);
        }
      },
      onDone: () {
        _subscription = null;
        for (final c in _clients.values.toList()) {
          c._fail(StateError('TDLib receiver stopped'), StackTrace.current);
        }
      },
    );
    return source;
  }

  void _dispatch(TdObject object) {
    final id = object['@client_id'];
    if (id is! int) return; // Log messages of TDLib itself (updateLogMessage).
    _clients[id]?._handle(object);
  }

  void _closed(TdClient client) {
    _clients.remove(client.id);
  }

  /// Stops the receiver when no client is open. Clients must be closed first.
  Future<void> dispose() async {
    if (_clients.isNotEmpty) {
      throw StateError('close all TDLib clients before dispose()');
    }
    final source = _source;
    _source = null;
    if (source == null) return;
    await (await source).stop();
    await _subscription?.cancel();
    _subscription = null;
  }

  static TdObject _throwIfError(TdObject object, TdObject request) {
    if (object['@type'] == 'error') {
      throw TdError(
        object['code'] as int? ?? 0,
        object['message'] as String? ?? '',
        request['@type'] as String? ?? '?',
      );
    }
    return object;
  }
}

/// One TDLib instance (one account). Requests are matched to responses with
/// `@extra`; everything else arrives through [updates].
final class TdClient {
  TdClient._(this._td, this.id);

  final TdJson _td;
  final int id;

  int _nextExtra = 0;
  final Map<int, (TdObject, Completer<TdObject>)> _pending = {};
  final StreamController<TdObject> _updates = StreamController.broadcast();
  final Completer<void> _closed = Completer();

  /// Updates (`update*`) and other objects without a waiting request.
  Stream<TdObject> get updates => _updates.stream;

  /// Someone listens to [updates] (tests: a backend that was refused or
  /// closed left no subscription).
  bool get hasUpdateListeners => _updates.hasListener;

  /// Last `authorizationState` from `updateAuthorizationState`.
  TdObject? authorizationState;

  /// Last `updateFreezeState` (TDLib sends it early, before a channel
  /// backend may listen; SYNC-13-c).
  TdObject? freezeState;

  /// Last `state` of `updateConnectionState`.
  TdObject? connectionState;

  bool get isClosed => _closed.isCompleted;

  /// Sends [request] and completes with TDLib's answer.
  /// Throws [TdError] if the answer is `error`.
  Future<TdObject> send(TdObject request) {
    if (isClosed) {
      return Future.error(StateError('TDLib client $id is closed'));
    }
    final completer = Completer<TdObject>();
    _sendRaw(request, completer);
    return completer.future;
  }

  void _sendRaw(TdObject request, Completer<TdObject>? completer) {
    final extra = _nextExtra++;
    if (completer != null) _pending[extra] = (request, completer);
    _td.api.send(id, jsonEncode({...request, '@extra': extra}));
  }

  /// Sends `close` and waits for `authorizationStateClosed`.
  Future<void> close() async {
    if (isClosed) return;
    // The `ok` answer may come after the final state; only the state matters.
    _sendRaw({'@type': 'close'}, null);
    await _closed.future;
  }

  void _handle(TdObject object) {
    final extra = object.remove('@extra');
    final pending = extra is int ? _pending.remove(extra) : null;
    if (pending != null) {
      final (request, completer) = pending;
      try {
        completer.complete(TdJson._throwIfError(object, request));
      } on TdError catch (e, s) {
        completer.completeError(e, s);
      }
      return;
    }
    if (object['@type'] == 'updateAuthorizationState') {
      final state = object['authorization_state'] as TdObject;
      authorizationState = state;
      _updates.add(object);
      if (state['@type'] == 'authorizationStateClosed') _finish();
      return;
    }
    if (object['@type'] == 'updateFreezeState') freezeState = object;
    if (object['@type'] == 'updateConnectionState') {
      connectionState = object['state'] as TdObject;
    }
    if (extra == null) _updates.add(object);
  }

  void _fail(Object error, StackTrace stack) {
    for (final (_, completer) in _pending.values) {
      completer.completeError(error, stack);
    }
    _pending.clear();
    if (!_updates.isClosed) _updates.addError(error, stack);
    _finish();
  }

  void _finish() {
    if (_closed.isCompleted) return;
    for (final (_, completer) in _pending.values) {
      completer.completeError(StateError('TDLib client $id is closed'));
    }
    _pending.clear();
    _closed.complete();
    _td._closed(this);
    unawaited(_updates.close());
  }
}
