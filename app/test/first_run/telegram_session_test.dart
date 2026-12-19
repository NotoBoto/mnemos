// The real session's logout (stage 3 review, В8; review of PR 102, minor
// 11): `TdlibTelegramSessions` on a tiny TDLib stand-in, not FakeSession.
// TDLib closes the client once a logout is complete; offline it never
// answers, and the session says «not known» but still closes the client.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/first_run/telegram_session.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

/// Answers every request with `ok`; `logOut` only when [online], then the
/// client's final state, as TDLib does.
final class _Td implements TdJsonApi, TdEventSource {
  bool online = true;
  final requests = <String>[];
  final _events = StreamController<Map<String, dynamic>>();

  @override
  int createClientId() => 1;
  @override
  String? receive(double timeout) => throw UnimplementedError();
  @override
  String? execute(String request) => jsonEncode({'@type': 'ok'});
  @override
  Stream<Map<String, dynamic>> get events => _events.stream;
  @override
  Future<void> stop() => _events.close();

  void _push(Map<String, dynamic> o) => scheduleMicrotask(() {
    if (!_events.isClosed) _events.add({...o, '@client_id': 1});
  });

  void _closed() => _push({
    '@type': 'updateAuthorizationState',
    'authorization_state': {'@type': 'authorizationStateClosed'},
  });

  @override
  void send(int clientId, String request) {
    final r = jsonDecode(request) as Map<String, dynamic>;
    final type = r['@type'] as String;
    requests.add(type);
    if (type == 'logOut' && !online) return; // Held until the network.
    _push({'@type': 'ok', '@extra': r['@extra']});
    if (type == 'logOut' || type == 'close') _closed();
  }
}

void main() {
  late _Td fake;
  late TdJson td;
  late Directory dir;

  setUp(() async {
    fake = _Td();
    td = TdJson.custom(fake, () async => fake);
    dir = await Directory.systemTemp.createTemp('mnemos-session-test');
  });

  tearDown(() async {
    await td.dispose();
    if (dir.existsSync()) await dir.delete(recursive: true);
  });

  Future<TelegramSession> start() => TdlibTelegramSessions(
    td,
    const TelegramBuild(apiId: 1, apiHash: 'x', testDc: true),
  ).start(dir.path, Uint8List(32));

  test('В8: a confirmed logout says so; logOut is sent once and the client '
      'is closed', () async {
    final s = await start();
    expect(await s.logOut(timeout: const Duration(seconds: 5)), isTrue);
    expect(fake.requests.where((r) => r == 'logOut'), hasLength(1));
    expect(fake.requests, isNot(contains('close')), reason: 'TDLib closed it');
  });

  test('В8: no answer (offline): not known, false — and the client is '
      'closed anyway, its files free', () async {
    fake.online = false;
    final s = await start();
    expect(
      await s.logOut(timeout: const Duration(milliseconds: 100)),
      isFalse,
    );
    expect(fake.requests.where((r) => r == 'logOut'), hasLength(1));
    expect(fake.requests.last, 'close', reason: 'closed after the timeout');
  });
}
