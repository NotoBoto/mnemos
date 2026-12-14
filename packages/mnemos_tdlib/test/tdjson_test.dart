// Runs against the real tdjson. Needs the library from tools/fetch_tdlib.sh and
// MNEMOS_TDJSON=<path to libtdjson.so | tdjson.dll>; skipped otherwise.
// No network: the client is closed before it gets TDLib parameters.
@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

void main() {
  final path = Platform.environment[tdjsonPathVariable];
  final skip = path == null || path.isEmpty
      ? '$tdjsonPathVariable is not set'
      : false;

  test('td_execute: version and commit match tools/tdlib.version', () {
    final td = TdJson.open();
    final pinned = File('../../tools/tdlib.version').readAsLinesSync();
    String value(String key) =>
        pinned.firstWhere((l) => l.startsWith('$key=')).split('=')[1];
    expect(td.version(), value('TDLIB_VERSION'));
    expect(td.commitHash(), value('TDLIB_COMMIT'));
  }, skip: skip);

  test('client in a receiver isolate: first state, then close', () async {
    final td = TdJson.open();
    final client = await td.createClient();
    final first = await client.updates
        .where((u) => u['@type'] == 'updateAuthorizationState')
        .first
        .timeout(const Duration(seconds: 30));
    expect(
      (first['authorization_state'] as Map)['@type'],
      'authorizationStateWaitTdlibParameters',
    );
    final option = await client.send({'@type': 'getOption', 'name': 'version'});
    expect(option['value'], td.version());
    await client.close().timeout(const Duration(seconds: 30));
    await td.dispose().timeout(const Duration(seconds: 10));
  }, skip: skip);
}
