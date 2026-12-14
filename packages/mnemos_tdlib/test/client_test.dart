import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

/// Fake tdjson: records requests; the test answers through [events].
final class FakeApi implements TdJsonApi {
  final sent = <(int, Map<String, dynamic>)>[];
  final executed = <Map<String, dynamic>>[];
  String? Function(Map<String, dynamic>) onExecute = (_) =>
      jsonEncode({'@type': 'ok'});
  int _nextId = 1;

  @override
  int createClientId() => _nextId++;

  @override
  void send(int clientId, String request) =>
      sent.add((clientId, jsonDecode(request) as Map<String, dynamic>));

  @override
  String? receive(double timeout) => throw UnimplementedError();

  @override
  String? execute(String request) {
    final r = jsonDecode(request) as Map<String, dynamic>;
    executed.add(r);
    return onExecute(r);
  }
}

final class FakeSource implements TdEventSource {
  final controller = StreamController<Map<String, dynamic>>();
  var stopped = false;

  @override
  Stream<Map<String, dynamic>> get events => controller.stream;

  @override
  Future<void> stop() async {
    stopped = true;
    await controller.close();
  }
}

void main() {
  late FakeApi api;
  late FakeSource source;
  late TdJson td;

  setUp(() {
    api = FakeApi();
    source = FakeSource();
    td = TdJson.custom(api, () async => source);
  });

  Future<void> pump() => Future<void>.delayed(Duration.zero);

  test('execute decodes the answer and throws TdError on error', () {
    api.onExecute = (r) => r['name'] == 'version'
        ? jsonEncode({'@type': 'optionValueString', 'value': '1.8.71'})
        : jsonEncode({'@type': 'error', 'code': 400, 'message': 'bad'});
    expect(td.version(), '1.8.71');
    expect(api.executed.single, {'@type': 'getOption', 'name': 'version'});
    expect(
      () => td.commitHash(),
      throwsA(
        isA<TdError>()
            .having((e) => e.code, 'code', 400)
            .having((e) => e.request, 'request', 'getOption'),
      ),
    );
  });

  test('createClient wakes the instance up with a first request', () async {
    final client = await td.createClient();
    expect(client.id, 1);
    expect(api.sent.single.$1, 1);
    expect(api.sent.single.$2['@type'], 'getOption');
  });

  test('responses are matched by @extra, updates go to the stream', () async {
    final client = await td.createClient();
    final updates = <Map<String, dynamic>>[];
    final sub = client.updates.listen(updates.add);

    final first = client.send({'@type': 'getMe'});
    final second = client.send({'@type': 'getOption', 'name': 'x'});
    final extra1 = api.sent[1].$2['@extra'];
    final extra2 = api.sent[2].$2['@extra'];
    expect(extra1, isNot(extra2));

    // Answers come in reverse order, with an update and another client in between.
    source.controller
      ..add({'@type': 'optionValueEmpty', '@extra': extra2, '@client_id': 1})
      ..add({'@type': 'updateOption', 'name': 'y', '@client_id': 1})
      ..add({'@type': 'user', '@extra': extra1, '@client_id': 2})
      ..add({'@type': 'user', '@extra': extra1, '@client_id': 1});

    expect((await second)['@type'], 'optionValueEmpty');
    final me = await first;
    expect(me['@type'], 'user');
    expect(me.containsKey('@extra'), isFalse);
    await pump();
    expect(updates.map((u) => u['@type']), ['updateOption']);
    await sub.cancel();
  });

  test('an error answer fails only its own request', () async {
    final client = await td.createClient();
    final request = client.send({'@type': 'getChat', 'chat_id': 1});
    source.controller.add({
      '@type': 'error',
      'code': 404,
      'message': 'Chat not found',
      '@extra': api.sent.last.$2['@extra'],
      '@client_id': 1,
    });
    await expectLater(
      request,
      throwsA(isA<TdError>().having((e) => e.code, 'code', 404)),
    );
  });

  test('close waits for authorizationStateClosed, then dispose stops the '
      'receiver', () async {
    final client = await td.createClient();
    final closing = client.close();
    expect(api.sent.last.$2['@type'], 'close');
    final pending = expectLater(
      client.send({'@type': 'getMe'}),
      throwsStateError,
    );
    source.controller.add({
      '@type': 'updateAuthorizationState',
      'authorization_state': {'@type': 'authorizationStateClosed'},
      '@client_id': 1,
    });
    await closing;
    expect(client.isClosed, isTrue);
    expect(client.authorizationState?['@type'], 'authorizationStateClosed');
    await pending;
    await expectLater(client.send({'@type': 'getMe'}), throwsStateError);

    await td.dispose();
    expect(source.stopped, isTrue);
  });

  test('dispose refuses while a client is open', () async {
    await td.createClient();
    expect(td.dispose, throwsStateError);
  });

  test('receiver failure fails pending requests', () async {
    final client = await td.createClient();
    final request = client.send({'@type': 'getMe'});
    source.controller.addError(StateError('boom'));
    await expectLater(request, throwsStateError);
    expect(client.isClosed, isTrue);
  });
}
