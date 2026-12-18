// The in-memory channel (docs/ARCHITECTURE.md, section 2): the behaviour
// every core test relies on — growing ids with gaps, server dates, pins,
// range reads, the live stream, scripted faults, copies and reopening.
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryChannelBackend c;
  setUp(() => c = InMemoryChannelBackend());

  Uint8List bytes(int n) => Uint8List.fromList(List.generate(n, (i) => i));

  test('ids grow with gaps and are never reused; dates grow', () async {
    final a = await c.sendText('a');
    final b = await c.sendText('b');
    expect(b.id, greaterThan(a.id));
    expect(b.date, greaterThan(a.date));
    await c.deleteMessages([b.id]);
    final d = await c.sendText('c');
    expect(d.id, greaterThan(b.id));
    expect(c.deleted, [b.id]);
    expect((await c.getMessages([a.id, b.id, d.id]))[1], isNull);
  });

  test('history pages ascend after an id', () async {
    final ids = [for (var i = 0; i < 230; i++) (await c.sendText('$i')).id];
    final seen = await readWholeChannel(c).map((e) => e.id).toList();
    expect(seen, ids);
    expect(
      (await c.history(afterId: ids[5], limit: 2)).map((e) => e.id),
      ids.sublist(6, 8),
    );
  });

  test('parts stream in, the caption comes after the stream; ranges read '
      'back', () async {
    var drained = false;
    final sent = await c.sendPart(
      'p.0.mnm',
      1000,
      Stream.fromIterable([bytes(1000)]).map((b) {
        drained = true;
        return b;
      }),
      caption: () async {
        expect(drained, isTrue);
        return 'cap';
      },
    );
    expect(await c.documentSize(sent.id), 1000);
    expect(await c.readRange(sent.id, 10, 5), [10, 11, 12, 13, 14]);
    expect(() => c.readRange(sent.id, 999, 2), throwsRangeError);
    await expectLater(
      c.sendPart('q', 10, Stream.value(bytes(3)), caption: () async => ''),
      throwsArgumentError,
    );
    expect(c.bytesSent, 1000);
    expect(c.bytesReceived, 5);
  });

  test('missing documents are ChannelNotFound', () async {
    await expectLater(c.downloadDocument(5), throwsA(isA<ChannelNotFound>()));
    await expectLater(
      c.setPinned(5, pinned: true),
      throwsA(isA<ChannelNotFound>()),
    );
  });

  test('scripted faults hit the named operation the given number of '
      'times; offline fails everything', () async {
    c.injectFailure(const FloodWait(3), op: 'sendText', times: 2);
    await expectLater(c.sendText('x'), throwsA(isA<FloodWait>()));
    await expectLater(c.sendText('x'), throwsA(isA<FloodWait>()));
    await c.sendText('x');
    c.online = false;
    await expectLater(c.topMessageId(), throwsA(isA<NetworkError>()));
    c.online = true;
    expect(c.calls['sendText'], 3);
  });

  test('newMessages carries posts while online, sends included', () async {
    final got = <int>[];
    final sub = c.newMessages.listen((e) => got.add(e.id));
    final a = c.post('from elsewhere');
    c.online = false;
    c.post('missed');
    c.online = true;
    final b = await c.sendText('own');
    expect(got, [a, b.id]);
    await sub.cancel();
  });

  test('pins, copies to a peer, invite, reopen keeps everything', () async {
    final k = await c.sendDocument('keys.bin', bytes(4));
    await c.setPinned(k, pinned: true);
    expect(await c.pinnedMessages(), [k]);
    final peer = InMemoryChannelBackend(chatId: -2002);
    c.peers[-2002] = peer;
    final copies = await c.copyMessages([k], -2002);
    expect(await peer.downloadDocument(copies.single), bytes(4));
    expect(await c.createInviteLink(), startsWith('https://t.me/+'));
    await c.close();
    await expectLater(c.sendText('x'), throwsA(isA<ChannelError>()));
    final r = c.reopen();
    expect(await r.pinnedMessages(), [k]);
    expect((await r.sendText('y')).id, greaterThan(k));
  });
}
