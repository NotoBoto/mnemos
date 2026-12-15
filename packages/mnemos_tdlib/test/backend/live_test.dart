// Live check of TdlibChannelBackend (docs/LIVE_TESTS.md). Needs
// MNEMOS_LIVE_ACCOUNT (a label of test_accounts.json, logged in with
// `mnemos_cli login`), MNEMOS_SECRETS and MNEMOS_TDJSON; skipped otherwise.
// A test account on the normal servers (`production`) also needs
// MNEMOS_LIVE_PRODUCTION=1 and is refused in CI (INVARIANTS.md #22).
// Run by tools/live_tests.ps1, by hand. Creates one channel, works in it and
// deletes it.
@TestOn('vm')
@Tags(['live'])
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

void main() {
  final env = Platform.environment;
  final account = env['MNEMOS_LIVE_ACCOUNT'];
  final skip =
      [
        'MNEMOS_LIVE_ACCOUNT',
        'MNEMOS_SECRETS',
        tdjsonPathVariable,
      ].any((k) => (env[k] ?? '').isEmpty)
      ? 'live account is not configured'
      : false;

  test(
    'send, read back, page history, pin, delete',
    () async {
      final config = devSessionConfig(account!);
      final td = TdJson.open();
      final client = await td.createClient();
      await authorize(client, config, allowProduction: liveProductionAllowed());
      int? chatId;
      TdlibChannelBackend? backend;
      try {
        chatId = await createStorageChannel(client, 'Mnemos live test');
        backend = await TdlibChannelBackend.open(
          client,
          chatId: chatId,
          tempDir: Directory(
            '${config.dataDir}${Platform.pathSeparator}upload-tmp',
          ),
        );
        final text = await backend.sendText('μj1:live');
        final data = Uint8List.fromList(List.generate(70000, (i) => i & 0xff));
        final part = await backend.sendPart(
          'live.0.mnm',
          data.length,
          Stream.value(data),
          caption: () async => 'μ1:live',
        );
        expect(
          await backend.readRange(part.id, 100, 1000),
          data.sublist(100, 1100),
        );
        final history = await backend.history(afterId: text.id - 1);
        expect(history.map((e) => e.id), containsAll([text.id, part.id]));
        await backend.setPinned(part.id, pinned: true);
        expect(await backend.pinnedMessages(), contains(part.id));
        await backend.deleteMessages([text.id, part.id]);
        expect(await backend.getMessages([text.id]), [null]);
      } finally {
        // The run's channel is deleted afterwards (INVARIANTS.md #22): a
        // failed delete is reported loudly, and the client is closed anyway.
        if (chatId != null) {
          try {
            await client.send({'@type': 'deleteChat', 'chat_id': chatId});
          } catch (e) {
            // ignore: avoid_print
            print('!!! live channel NOT deleted ($e): delete it by hand !!!');
          }
        }
        await backend?.close();
        if (!client.isClosed) await client.close();
        await td.dispose();
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
