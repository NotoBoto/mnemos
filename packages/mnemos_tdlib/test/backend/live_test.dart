// Live check of TdlibChannelBackend (docs/LIVE_TESTS.md). Needs
// MNEMOS_LIVE_ACCOUNT (a label of test_accounts.json, logged in with
// `mnemos_cli login`), MNEMOS_SECRETS and MNEMOS_TDJSON; skipped otherwise.
// A test account on the normal servers (`production`) also needs
// MNEMOS_LIVE_PRODUCTION=1 and is refused in CI (INVARIANTS.md #22).
// Run by tools/live_tests.ps1, by hand. Creates one channel, works in it and
// deletes it.
//
// Diagnostics: MNEMOS_LIVE_TDLIB_LOG=<file outside the repository> writes
// TDLib's own log there at verbosity 3 (it holds personal data: never
// commit or attach it, INVARIANTS.md #25), and a failed read prints the
// state of the file (sizes and flags only, no paths).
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
      final log = env['MNEMOS_LIVE_TDLIB_LOG'];
      if (log != null && log.isNotEmpty) {
        td.execute({
          '@type': 'setLogStream',
          'log_stream': {
            '@type': 'logStreamFile',
            'path': log,
            'max_file_size': 64 << 20,
            'redirect_stderr': false,
          },
        });
        td.execute({'@type': 'setLogVerbosityLevel', 'new_verbosity_level': 3});
      }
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
        try {
          expect(
            await backend.readRange(part.id, 100, 1000),
            data.sublist(100, 1100),
          );
        } catch (_) {
          await _printFileState(client, chatId, part.id);
          rethrow;
        }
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

/// Sizes and flags of the document file of [msgId]; no paths, no ids
/// beyond the run's own (INVARIANTS.md #25).
Future<void> _printFileState(TdClient client, int chatId, int msgId) async {
  try {
    final m = await client.send({
      '@type': 'getMessage',
      'chat_id': chatId,
      'message_id': msgId,
    });
    final file = ((m['content'] as Map)['document'] as Map)['document'] as Map;
    final local = file['local'] as Map;
    final remote = file['remote'] as Map;
    // ignore: avoid_print
    print(
      'file state: size=${file['size']} expected=${file['expected_size']} '
      'local: completed=${local['is_downloading_completed']} '
      'active=${local['is_downloading_active']} '
      'can_download=${local['can_be_downloaded']} '
      'offset=${local['download_offset']} '
      'prefix=${local['downloaded_prefix_size']} '
      'downloaded=${local['downloaded_size']} '
      'path_set=${(local['path'] as String? ?? '').isNotEmpty} '
      'remote: uploaded=${remote['is_uploading_completed']} '
      'uploading=${remote['is_uploading_active']} '
      'uploaded_size=${remote['uploaded_size']}',
    );
  } catch (e) {
    // ignore: avoid_print
    print('file state not available: $e');
  }
}
