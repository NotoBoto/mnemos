import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'native.dart';

/// Source of everything `td_receive` returns: responses and updates of all
/// clients, each with `@client_id`.
abstract interface class TdEventSource {
  /// Decoded TDLib objects. Single-subscription.
  Stream<Map<String, dynamic>> get events;

  /// Stops receiving; [events] closes afterwards.
  Future<void> stop();
}

/// Calls the blocking `td_receive` in its own isolate, so the UI isolate never
/// blocks, and delivers decoded objects through a [SendPort] (plan 0b §9).
///
/// `td_receive` serves every client of the process and must not be called
/// concurrently, so a process needs exactly one running receiver.
final class TdReceiverIsolate implements TdEventSource {
  TdReceiverIsolate._(this._control, this._events);

  /// Starts the isolate; it loads `tdjson` from [libraryPath] by itself.
  static Future<TdReceiverIsolate> start(
    String libraryPath, {
    double timeout = 1.0,
  }) async {
    final fromIsolate = ReceivePort('tdlib-receiver');
    final events = StreamController<Map<String, dynamic>>();
    final control = Completer<SendPort>();
    final exit = ReceivePort();
    final errors = ReceivePort();

    fromIsolate.listen((Object? message) {
      switch (message) {
        case final SendPort port:
          control.complete(port);
        case final Map<String, dynamic> object:
          events.add(object);
        case null: // The loop ended after stop().
          fromIsolate.close();
          errors.close();
          exit.close();
          unawaited(events.close());
      }
    });
    errors.listen((Object? error) {
      final list = error! as List<Object?>;
      events.addError(
        StateError('TDLib receiver failed: ${list[0]}'),
        list[1] == null ? null : StackTrace.fromString(list[1]! as String),
      );
    });
    exit.listen((_) {
      // Exit without a final null means the isolate died.
      fromIsolate.close();
      errors.close();
      exit.close();
      if (!control.isCompleted) {
        control.completeError(StateError('TDLib receiver did not start'));
      }
      if (!events.isClosed) unawaited(events.close());
    });

    await Isolate.spawn(
      _receiveLoop,
      (fromIsolate.sendPort, libraryPath, timeout),
      debugName: 'tdlib-receiver',
      onError: errors.sendPort,
      onExit: exit.sendPort,
      errorsAreFatal: true,
    );
    return TdReceiverIsolate._(await control.future, events);
  }

  final SendPort _control;
  final StreamController<Map<String, dynamic>> _events;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  Future<void> stop() async {
    if (_events.isClosed) return;
    _control.send('stop');
    await _events.done;
  }
}

Future<void> _receiveLoop((SendPort, String, double) args) async {
  final (toMain, libraryPath, timeout) = args;
  final api = TdJsonFfi.open(libraryPath);
  final control = ReceivePort();
  var running = true;
  control.listen((_) => running = false);
  toMain.send(control.sendPort);

  while (running) {
    final result = api.receive(timeout);
    if (result != null) {
      toMain.send(jsonDecode(result) as Map<String, dynamic>);
    }
    // Lets the control port deliver 'stop' between blocking calls.
    await Future<void>.delayed(Duration.zero);
  }
  control.close();
  toMain.send(null);
}
