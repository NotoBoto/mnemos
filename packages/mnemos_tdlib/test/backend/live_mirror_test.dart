// Live check of a mirror in a second account on Telegram's test servers
// (INDEX_SYNC_SPEC.md 12.4; docs/LIVE_TESTS.md). Needs two test_dc labels
// of test_accounts.json, both logged in with `mnemos login`:
// MNEMOS_LIVE_ACCOUNT (main) and MNEMOS_LIVE_MIRROR_ACCOUNT (second), plus
// MNEMOS_SECRETS and MNEMOS_TDJSON; skipped otherwise, not run in CI.
// Test-server accounts only: it creates two channels and leaves the mirror
// channel behind, which the rule "one channel per run, deleted afterwards"
// does not allow on the normal servers (docs/LIVE_TESTS.md, section 4).
//
// The second account sets the mirror up and logs out (its session is not
// kept, INVARIANTS.md #36): the next run asks for its login code again.
// The main account copies a part with its caption into the mirror and
// tries to delete its own copy; the answer is printed (an open question of
// session 2e: can a post-only administrator delete its own posts?).
@TestOn('vm')
@Tags(['live'])
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

void main() {
  final env = Platform.environment;
  final main = env['MNEMOS_LIVE_ACCOUNT'];
  final second = env['MNEMOS_LIVE_MIRROR_ACCOUNT'];
  final skip =
      [
        'MNEMOS_LIVE_ACCOUNT',
        'MNEMOS_LIVE_MIRROR_ACCOUNT',
        'MNEMOS_SECRETS',
        tdjsonPathVariable,
      ].any((k) => (env[k] ?? '').isEmpty)
      ? 'live mirror accounts are not configured'
      : false;

  test(
    'second account: setup, post-only rights, copies with captions',
    () async {
      final td = TdJson.open();
      final mainConfig = devSessionConfig(main!);
      final mainClient = await td.createClient();
      final mainId = await authorize(mainClient, mainConfig);
      final secondClient = await td.createClient();
      await authorize(secondClient, devSessionConfig(second!));
      final target = await MirrorAccount(secondClient)
          .setUp(mainUserId: mainId, title: 'Mnemos live mirror');
      final mirrorChat = mirrorTargetChat(target)!;
      if (!secondClient.isClosed) await secondClient.close();

      final chatId = await createStorageChannel(mainClient, 'Mnemos live');
      final temp = Directory(
        '${mainConfig.dataDir}${Platform.pathSeparator}upload-tmp',
      );
      final source = await TdlibChannelBackend.open(
        mainClient,
        chatId: chatId,
        tempDir: temp,
      );
      final mirror = await TdlibChannelBackend.open(
        mainClient,
        chatId: mirrorChat,
        tempDir: temp,
      );
      try {
        final data = Uint8List.fromList(List.generate(90000, (i) => i & 0xff));
        final part = await source.sendPart(
          'live.0.mnm',
          data.length,
          Stream.value(data),
          caption: () async => 'μ1:live-caption',
        );
        final text = await source.sendText('μj1:live');
        final copies = await source.copyMessages([
          part.id,
          text.id,
        ], mirrorChat);
        final got = await mirror.getMessages(copies);
        expect(got[0]!.fileName, 'live.0.mnm');
        expect(got[0]!.caption, 'μ1:live-caption', reason: 'caption kept');
        expect(await mirror.readRange(copies[0], 0, data.length), data);
        expect(got[1]!.text, 'μj1:live');

        // The open question: may the main account delete its own copy?
        String outcome;
        try {
          await mirror.deleteMessages([copies[1]]);
          final left = await mirror.getMessages([copies[1]]);
          outcome = left.single == null ? 'deleted' : 'still there';
        } on ChannelException catch (e) {
          outcome = 'refused (${e.runtimeType})';
        }
        // ignore: avoid_print
        print('post-only admin deleting its own copy: $outcome');
      } finally {
        await mainClient.send({'@type': 'deleteChat', 'chat_id': chatId});
        await source.close();
        await mirror.close();
        if (!mainClient.isClosed) await mainClient.close();
        await td.dispose();
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
