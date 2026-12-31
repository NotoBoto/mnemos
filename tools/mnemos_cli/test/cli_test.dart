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
    String channel = 'chan',
    String? recoveryWords,
  }) async {
    final out = StringBuffer(), err = StringBuffer();
    final code = await runCli(
      ['--channel-dir', p(channel), ...args],
      out: out,
      err: err,
      environment: {
        'MNEMOS_PASSWORD': password,
        'LOCALAPPDATA': p('lad'),
        'MNEMOS_RECOVERY_KEY': ?recoveryWords,
      },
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

  test(
    'restore drill from a mirror folder (12.3, 12.6): the mirror holds '
    'no plain names; the new channel serves every file intact to a new '
    'device; the old device moves over; the recovery words work too',
    () async {
      final files = {
        'Docs/a.bin': Uint8List.fromList(
          List.generate(300000, (i) => i * 13 & 255),
        ),
        'b.txt': Uint8List.fromList('hello mirror'.codeUnits),
      };
      for (final e in files.entries) {
        File(p('src/${e.key}'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(e.value);
      }
      var r = await cli(['--data', p('A'), 'init']);
      expect(r.$1, 0, reason: r.$3);
      final words = RegExp(
        r'^  (.+)$',
        multiLine: true,
      ).allMatches(r.$2).map((m) => m.group(1)!).join(' ');
      expect(words.split(' '), hasLength(24));
      expect((await cli(['--data', p('A'), 'put', p('src'), 'Backup'])).$1, 0);
      expect((await cli(['--data', p('A'), 'snapshot'])).$1, 0);
      r = await cli(['--data', p('A'), 'mirror', p('mirror')]);
      expect(r.$1, 0, reason: r.$3);
      expect(r.$2, contains('copied'));
      // Neutral names only.
      for (final f in Directory(p('mirror')).listSync(recursive: true)) {
        expect(f.path, isNot(contains('a.bin')));
        expect(f.path, isNot(contains('Backup')));
        expect(f.path, isNot(endsWith('.tmp')));
      }

      // The channel is lost: restore into a new one.
      r = await cli(['--data', p('R'), 'restore', p('mirror')], channel: 'new');
      expect(r.$1, 0, reason: r.$3);
      expect(r.$2, contains('new epoch: 1'));
      expect(r.$2, contains('objects missing or damaged in the mirror: 0'));
      expect(
        (await cli([
          '--data',
          p('R'),
          'restore',
          p('mirror'),
        ], channel: 'new')).$1,
        64,
        reason: 'the data folder already has a storage',
      );

      // A new device on the new channel: every file, byte for byte.
      for (final e in files.entries) {
        final dest = p('out/${e.key.replaceAll('/', '_')}');
        r = await cli([
          '--data',
          p('D'),
          'get',
          'Backup/src/${e.key}',
          dest,
        ], channel: 'new');
        expect(r.$1, 0, reason: r.$3);
        expect(File(dest).readAsBytesSync(), e.value, reason: e.key);
      }
      r = await cli(['--data', p('D'), 'fsck'], channel: 'new');
      expect(r.$1, 0, reason: r.$3);
      expect(r.$2, contains('damaged objects: 0'));

      // The old device follows the storage into the new channel.
      File(p('src/c.txt')).writeAsStringSync('after the move');
      r = await cli([
        '--data',
        p('A'),
        'put',
        p('src/c.txt'),
        'Later',
      ], channel: 'new');
      expect(r.$1, 0, reason: r.$3);
      r = await cli(['--data', p('D'), 'ls', 'Later'], channel: 'new');
      expect(r.$2, contains('c.txt'));
      // ... and does not go back to the old one.
      r = await cli(['--data', p('A'), 'ls'], channel: 'chan');
      expect(r.$1, isNot(0));

      // The same drill with the recovery words instead of the password.
      r = await cli(
        ['--data', p('R2'), 'restore', p('mirror')],
        channel: 'newer',
        password: '',
        recoveryWords: words,
      );
      expect(r.$1, 0, reason: r.$3);

      // The map is lost and there is a record of an unknown newer key: the
      // restore goes on only when told to (SYNC-12.2-c).
      Directory(p('mirror/meta/map')).deleteSync(recursive: true);
      r = await cli(['--data', p('R5'), 'restore', p('mirror')], channel: 'e');
      expect(r.$1, 0, reason: r.$3);
      expect(r.$2, contains('check your important files'));
      expect(r.$2, isNot(contains('approximate')));
      // The dates are lost too (SYNC-12.2-d).
      Directory(p('mirror/meta/dates')).deleteSync(recursive: true);
      final envelope = Uint8List(200)
        ..[0] = EnvelopeFormat.version
        ..[4] = 9; // key_version 9
      File(p('mirror/journal/999999.mnj')).writeAsStringSync(
        envelopeToText(EnvelopeFormat.journalPrefix, envelope),
      );
      final restore = ['--data', p('R3'), 'restore', p('mirror')];
      r = await cli(restore, channel: 'newest');
      expect(r.$1, isNot(0));
      expect(r.$3, contains('--accept-older'));
      expect(
        await DiskChannelBackend.open(Directory(p('newest'))).history(),
        isEmpty,
        reason: 'nothing was written',
      );
      r = await cli([...restore, '--accept-older'], channel: 'newest');
      expect(r.$1, 0, reason: r.$3);
      expect(r.$2, contains('may not be the last one'));
      expect(r.$2, contains('dates are approximate'));
      expect(r.$2, contains('may be back'));

      // The same for a damaged journal record.
      File(p('mirror/journal/999999.mnj')).writeAsStringSync('');
      final again = ['--data', p('R4'), 'restore', p('mirror')];
      r = await cli(again, channel: 'last');
      expect(r.$1, isNot(0));
      expect(r.$3, contains('missing or damaged'));
      expect(
        await DiskChannelBackend.open(Directory(p('last'))).history(),
        isEmpty,
        reason: 'nothing was written',
      );
      r = await cli([...again, '--accept-older'], channel: 'last');
      expect(r.$1, 0, reason: r.$3);
    },
  );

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

  test('tdjson of the checkout is found from a subfolder', () {
    final deep = Directory('${root.path}/a/b')..createSync(recursive: true);
    expect(checkoutTdjson(deep, os: 'windows'), isNull);
    final dll = File(
      '${root.path}/packages/mnemos_tdlib/windows/bin/tdjson.dll',
    )..createSync(recursive: true);
    expect(
      File(checkoutTdjson(deep, os: 'windows')!).absolute.path,
      dll.absolute.path,
    );
    expect(checkoutTdjson(deep, os: 'linux'), isNull);
    expect(checkoutTdjson(deep, os: 'macos'), isNull);
  });
}
