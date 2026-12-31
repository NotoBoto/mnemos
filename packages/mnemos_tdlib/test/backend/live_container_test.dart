// Live check of containers of small files (docs/LIVE_TESTS.md; SYNC-4.5-d,
// SYNC-4.5-f, CRYPTO-5.7-f): the core host over TdlibChannelBackend uploads
// a container of almost 32 MiB, reads one file of it by a range of segments
// (TDLib fetches only that range), then all files by one download of the
// whole container; the peak memory of that download is printed. Same
// variables and rules as live_test.dart; test servers only. Creates one
// channel and deletes it.
@TestOn('vm')
@Tags(['live'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  final env = Platform.environment;
  final skip =
      [
        'MNEMOS_LIVE_ACCOUNT',
        'MNEMOS_SECRETS',
        tdjsonPathVariable,
      ].any((k) => (env[k] ?? '').isEmpty)
      ? 'live account is not configured'
      : liveProductionAllowed()
      ? 'test servers only'
      : false;

  test(
    'a container of 32 MiB: one file by a range, then all files at once',
    () async {
      final config = devSessionConfig(env['MNEMOS_LIVE_ACCOUNT']!);
      final td = TdJson.open();
      final client = await td.createClient();
      await authorize(client, config);
      int? chatId;
      TdlibChannelBackend? backend;
      CoreHost? host;
      final db = sqlite3.openInMemory();
      try {
        final crypto = CryptoPrimitives(await SodiumSumoInit.init());
        chatId = await createStorageChannel(client, 'Mnemos live container');
        final chat = chatId;
        // Shorter than the timeout of the test: after that one `finally` does
        // not run and the channel stays (INVARIANTS.md rule 22).
        await (() async {
          final channel = backend = await TdlibChannelBackend.open(
            client,
            chatId: chat,
            tempDir: Directory(
              '${config.dataDir}${Platform.pathSeparator}upload-tmp',
            ),
          );
          final s = await createStorage(
            crypto: crypto,
            channel: channel,
            password: utf8.encode(hexOf(crypto.randomBytes(16))),
            keysService: KeysService(
              crypto,
              opsLimit: KeysFormat.minOpsLimit,
              memLimitKiB: KeysFormat.minMemLimitKiB,
            ),
          );
          s.recoveryKey?.dispose();
          // 41 files of 800 000 bytes: the most that fit one container.
          const count = 41, size = 800000;
          final rnd = Random(1);
          final files = [
            for (var i = 0; i < count; i++)
              Uint8List.fromList(List.generate(size, (_) => rnd.nextInt(256))),
          ];
          final sinks = <String, _Sink>{};
          final core = host = CoreHost(crypto: crypto);
          final p = await core.openProfile(
            ProfileConfig(
              id: 'live',
              db: db,
              sqlite: sqlite3,
              backend: channel,
              keys: s.keys,
              storageId: s.storageId,
              deviceId: crypto.randomBytes(16),
              deviceName: 'live',
              sources: (k) => MemorySource(files[int.parse(k)]),
              sinks: (k, {required resumeAt}) async => sinks[k] = _Sink(),
            ),
          );
          final batch = p.newUploadBatch();
          for (var i = 0; i < count; i++) {
            p.putFile('$i', 'f$i.bin', batch: batch);
          }
          final clock = Stopwatch()..start();
          await p.runTransfers();
          await p.flush();
          _say('uploaded in ${clock.elapsedMilliseconds} ms');
          final boxes = p.engine.sql.select(
            'SELECT object_id, size, part_msg_ids FROM objects WHERE type = 7',
          );
          expect(boxes, hasLength(1), reason: 'SYNC-4.5-f: one container');
          final part =
              (cborDecode(boxes.single['part_msg_ids']! as Uint8List)! as List)
                      .single
                  as int;
          final length = await channel.documentSize(part);
          _say('container: $length bytes');
          expect(length, greaterThan(31 << 20));

          // One file from the middle: a range of segments.
          await channel.forgetLocalCopy(part);
          clock.reset();
          p.download('f20.bin', '20');
          await p.runTransfers();
          final range = await _downloaded(client, chat, part);
          _say('one file: ${clock.elapsedMilliseconds} ms, TDLib took $range');
          expect(sinks['20']!.data, files[20]);
          expect(range, inInclusiveRange(size, 4 << 20));

          // All of them: the whole container, from the server again.
          await channel.forgetLocalCopy(part);
          sinks.clear();
          for (var i = 0; i < count; i++) {
            p.download('f$i.bin', '$i');
          }
          final before = _traffic(p);
          clock.reset();
          final peak = await peakRssDuring(p.runTransfers);
          _say(
            'all files: ${clock.elapsedMilliseconds} ms, memory '
            '+${peak >> 20} MiB at the peak (the $count files kept by the test '
            'are ${count * size >> 20} MiB of it)',
          );
          for (var i = 0; i < count; i++) {
            expect(sinks['$i']!.data, files[i], reason: 'file $i');
          }
          expect(_traffic(p) - before, length, reason: 'one download');
          expect(await _downloaded(client, chat, part), length);
        })().timeout(const Duration(minutes: 8));
      } finally {
        // As in live_test.dart: the run's channel is always deleted.
        if (chatId != null) {
          try {
            await client
                .send({'@type': 'deleteChat', 'chat_id': chatId})
                .timeout(const Duration(seconds: 30));
          } catch (e) {
            _say('!!! live channel NOT deleted ($e): delete it by hand !!!');
          }
        }
        await host?.dispose();
        await backend?.close();
        db.close();
        if (!client.isClosed) await client.close();
        await td.dispose();
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 10)),
  );
}

// ignore: avoid_print
void _say(String line) => print(line);

int _traffic(Profile p) =>
    p.transfers.trafficSince(1).values.fold(0, (a, b) => a + b);

/// Bytes of the document of [msgId] TDLib holds.
Future<int> _downloaded(TdClient client, int chatId, int msgId) async {
  final m = await client.send({
    '@type': 'getMessage',
    'chat_id': chatId,
    'message_id': msgId,
  });
  final file = ((m['content'] as Map)['document'] as Map)['document'] as Map;
  return (file['local'] as Map)['downloaded_size'] as int;
}

/// The highest growth of the process memory while [run] goes, sampled every
/// 2 ms by another isolate (decryption blocks this one).
Future<int> peakRssDuring(Future<Object?> Function() run) async {
  final port = ReceivePort();
  final messages = port.asBroadcastStream();
  final start = messages.first;
  await Isolate.spawn(_sampleRss, port.sendPort);
  final stop = await start as SendPort;
  await run();
  final peak = messages.first;
  stop.send(null);
  final (first, top) = await peak as (int, int);
  port.close();
  return top - first;
}

Future<void> _sampleRss(SendPort out) async {
  final stop = ReceivePort();
  final first = ProcessInfo.currentRss;
  var top = first, going = true;
  stop.listen((_) => going = false);
  out.send(stop.sendPort);
  while (going) {
    top = max(top, ProcessInfo.currentRss);
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
  out.send((first, top));
  stop.close();
}

/// Keeps the file as bytes (MemorySink's list of ints would take 8 times
/// the memory).
final class _Sink implements LocalSink {
  final _bytes = BytesBuilder();
  Uint8List get data => _bytes.toBytes();

  @override
  Future<void> write(int offset, List<int> bytes) async {
    expect(offset, _bytes.length);
    _bytes.add(bytes);
  }

  @override
  Future<void> finish(int length) async => expect(_bytes.length, length);

  @override
  Future<void> close() async {}
}
