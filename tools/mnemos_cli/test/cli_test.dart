// The command-line tool on the channel kept on disk (docs/ARCHITECTURE.md,
// section 8): two devices, upload, listing, download, snapshot, integrity
// check; the disk channel survives reopening.
import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_cli/mnemos_cli.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

final class _NoPrompts implements CliPrompts {
  @override
  Future<String> storagePassword() async => throw StateError('asked');
  @override
  Future<String> phoneNumber() async => throw StateError('asked');
  @override
  Future<String> code() async => throw StateError('asked');
  @override
  Future<String> password(String hint) async => throw StateError('asked');
}

void main() {
  late Directory root;
  setUp(() async => root = await Directory.systemTemp.createTemp('mnemos-cli'));
  tearDown(() async => root.delete(recursive: true));

  String p(String rel) => '${root.path}${Platform.pathSeparator}$rel';

  Future<(int, String, String)> cli(
    List<String> args, {
    String password = 'demo pass',
  }) async {
    final out = StringBuffer(), err = StringBuffer();
    final code = await runCli(
      ['--channel-dir', p('chan'), ...args],
      out: out,
      err: err,
      environment: {'MNEMOS_PASSWORD': password, 'LOCALAPPDATA': p('lad')},
      prompts: _NoPrompts(),
      keysService: (c) => KeysService(
        c,
        opsLimit: KeysFormat.minOpsLimit,
        memLimitKiB: KeysFormat.minMemLimitKiB,
      ),
    );
    return (code, '$out', '$err');
  }

  test('init, put, ls, get on another device, snapshot, fsck', () async {
    final data = Uint8List.fromList(List.generate(200000, (i) => i * 7 & 255));
    File(p('src/Docs/a.bin'))
      ..createSync(recursive: true)
      ..writeAsBytesSync(data);
    File(p('src/b.txt')).writeAsStringSync('hello');

    var r = await cli(['--data', p('A'), 'init']);
    expect(r.$1, 0, reason: r.$3);
    expect(r.$2, contains('storage created'));
    expect((await cli(['--data', p('A'), 'init'])).$1, 64);

    r = await cli(['--data', p('A'), 'put', p('src'), 'Backup']);
    expect(r.$1, 0, reason: r.$3);
    expect(r.$2, contains('uploaded 2 of 2'));

    r = await cli(['--data', p('B'), 'ls', 'Backup/src']);
    expect(r.$1, 0, reason: r.$3);
    expect(r.$2, contains('joined the storage'));
    expect(r.$2, contains('Docs/'));
    expect(r.$2, contains('b.txt\t5 B'));

    r = await cli(['--data', p('B'), 'get', 'Backup/src/Docs/a.bin', p('out')]);
    expect(r.$1, 0, reason: r.$3);
    expect(File(p('out')).readAsBytesSync(), data);

    expect((await cli(['--data', p('B'), 'snapshot'])).$1, 0);
    r = await cli(['--data', p('A'), 'fsck']);
    expect(r.$1, 0, reason: r.$3);
    expect(r.$2, contains('damaged objects: 0'));
    expect(r.$2, contains('snapshot pinned: true'));

    expect((await cli(['--data', p('A'), 'ls'], password: 'nope')).$1, 65);
    expect(
      File(p('A/profile.db')).readAsBytesSync().take(6),
      isNot('SQLite'.codeUnits),
      reason: 'SQLCipher',
    );
  });

  test('bad arguments', () async {
    expect((await cli(['frobnicate'])).$1, 64);
    expect(await runCli(['ls'], out: StringBuffer(), err: StringBuffer()), 64);
  });

  test('the disk channel keeps messages, pins, documents and ids', () async {
    final dir = Directory(p('c'));
    var c = DiskChannelBackend.open(dir);
    final a = await c.sendText('one');
    final d = await c.sendDocument('k.bin', Uint8List.fromList([1, 2, 3]));
    await c.setPinned(d, pinned: true);
    final b = await c.sendText('two');
    await c.deleteMessages([b.id]);
    await c.editCaption(d, 'cap');
    c = DiskChannelBackend.open(dir);
    final page = await c.history();
    expect(page.map((e) => e.id), [a.id, d]);
    expect(page[1].caption, 'cap');
    expect(await c.pinnedMessages(), [d]);
    expect(await c.downloadDocument(d), [1, 2, 3]);
    final next = await c.sendText('three');
    expect(next.id, greaterThan(b.id), reason: 'ids are never reused');
    expect(next.date, greaterThan(page.last.date));
  });
}
