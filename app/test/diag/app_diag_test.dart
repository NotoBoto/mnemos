// The app's diagnostic log (requirements 8.6; docs/ARCHITECTURE.md,
// section 6): its file (ring, torn tail, reopening), its key in the key
// store, entries that wait until the log is open, and the wipe of the
// local data, which takes the key with it.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/diag/app_diag.dart';
import 'package:mnemos/src/diag/app_diag_store.dart';
import 'package:mnemos/src/lock/app_lock.dart';
import 'package:mnemos/src/lock/local_data_wiper.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart';

late CryptoPrimitives crypto;
final sep = Platform.pathSeparator;

void main() {
  late Directory tmp;
  late String dir;

  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('mnemos-diag-');
    dir = '${tmp.path}${sep}diag';
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  File logFile() => File('$dir$sep${AppDiag.fileName}');

  Future<AppDiag> opened(KeyVault vault, {int limitKib = 256}) async {
    final d = AppDiag(echo: false);
    await d.open(vault: vault, crypto: crypto, dir: dir, limitKib: limitKib);
    addTearDown(d.dispose);
    return d;
  }

  group('file', () {
    setUp(() => Directory(dir).createSync());

    Uint8List rec(int n, int fill) => Uint8List(n)..fillRange(0, n, fill);

    test('records come back in order after reopening', () {
      final f = logFile();
      AppDiagStore(f, maxFileBytes: 1 << 20)
        ..append(rec(10, 1))
        ..append(rec(20, 2));
      final again = AppDiagStore(f, maxFileBytes: 1 << 20)..append(rec(5, 3));
      expect(again.read().map((r) => (r.length, r.first)), [
        (10, 1),
        (20, 2),
        (5, 3),
      ]);
    });

    test('a torn tail is cut off, and what is written after it is read', () {
      final f = logFile();
      AppDiagStore(f, maxFileBytes: 1 << 20)
        ..append(rec(10, 1))
        ..append(rec(20, 2));
      final whole = f.lengthSync();
      // A record cut by a killed process: its length and half its bytes.
      f.writeAsBytesSync([0, 0, 0, 40, 9, 9, 9], mode: FileMode.append);
      final s = AppDiagStore(f, maxFileBytes: 1 << 20);
      expect(s.read().length, 2);
      expect(f.lengthSync(), whole);
      s.append(rec(7, 3));
      expect(
        AppDiagStore(f, maxFileBytes: 1 << 20).read().map((r) => r.first),
        [1, 2, 3],
      );
    });

    test('a length that cannot be a record is damage, not a record', () {
      final f = logFile();
      AppDiagStore(f, maxFileBytes: 1 << 20).append(rec(10, 1));
      f.writeAsBytesSync([0x7f, 0xff, 0xff, 0xff], mode: FileMode.append);
      expect(AppDiagStore(f, maxFileBytes: 1 << 20).read().length, 1);
    });

    test('dropped records leave the file once it outgrows its limit', () {
      final f = logFile();
      final s = AppDiagStore(f, maxFileBytes: 400);
      for (var i = 0; i < 3; i++) {
        s.append(rec(96, i));
      }
      s.dropOldest(1); // 300 bytes on disk: within the limit, not rewritten
      expect(f.lengthSync(), 300);
      s
        ..append(rec(96, 3))
        ..append(rec(96, 4)); // 500 bytes
      s.dropOldest(1);
      expect(f.lengthSync(), 300);
      expect(File('${f.path}.tmp').existsSync(), isFalse);
      expect(AppDiagStore(f, maxFileBytes: 400).read().map((r) => r.first), [
        2,
        3,
        4,
      ]);
    });

    test('a ring: the log stays within the setting, the newest stay', () async {
      final d = await opened(MemoryKeyVault(), limitKib: 4);
      for (var i = 0; i < 400; i++) {
        d.event(DiagLevel.info, 'event', {'i': i});
      }
      expect(logFile().lengthSync(), lessThanOrEqualTo(4 * 1024));
      final seen = [for (final e in d.entries()) e.fields['i']! as int];
      expect(seen.last, 399);
      expect(seen.first, greaterThan(0));
      expect(seen, [for (var i = seen.first; i < 400; i++) i]);
    });
  });

  test('the key is made at the first opening; the log is sealed and is '
      'read again after a restart', () async {
    final vault = MemoryKeyVault();
    final first = await opened(vault);
    expect(first.onDisk, isTrue);
    expect(vault.values[AppDiag.keyName], hasLength(32));
    first.line('profile open refused: SessionLost');
    final bytes = logFile().readAsBytesSync();
    expect(String.fromCharCodes(bytes), isNot(contains('refused')));

    final second = await opened(vault);
    expect(second.entries().map((e) => e.event), [
      'profile open refused: SessionLost',
    ]);
  });

  test('entries written before the log is open wait in memory, scrubbed, '
      'and go to the file with their own time', () async {
    var now = 1000;
    final d = AppDiag(echo: false, nowMs: () => now);
    d.event(DiagLevel.warning, r'failed at C:\Users\ivan\notes.txt', {
      'text': const SafeText('call +7 912 345-67-89'),
      'n': 3,
    });
    expect(d.entries().single.event, 'failed at <path>');
    expect(d.entries().single.fields, {'text': 'call <phone>', 'n': 3});
    now = 5000;
    final vault = MemoryKeyVault();
    await d.open(vault: vault, crypto: crypto, dir: dir, limitKib: 256);
    addTearDown(d.dispose);
    final e = (await opened(vault)).entries().single;
    expect(e.timeMs, 1000);
    expect(e.event, 'failed at <path>');
    expect(e.fields, {'text': 'call <phone>', 'n': 3});
  });

  test('no more than a fixed number of entries wait', () {
    final d = AppDiag(echo: false);
    for (var i = 0; i < AppDiag.maxWaiting + 50; i++) {
      d.event(DiagLevel.info, 'e', {'i': i});
    }
    final e = d.entries();
    expect(e.length, AppDiag.maxWaiting);
    expect(e.first.fields['i'], 50);
  });

  test('a plain string as a value is refused, and nothing is thrown', () {
    final d = AppDiag(echo: false);
    d.event(DiagLevel.info, 'e', {'name': 'holiday.jpg'});
    // Waiting entries are checked by the log when it opens.
    expect(d.entries().single.fields['name'], '<redacted>');
  });

  test('no key but a file: the file starts anew', () async {
    final vault = MemoryKeyVault();
    (await opened(vault)).line('old');
    expect(logFile().lengthSync(), greaterThan(0));
    await vault.delete(AppDiag.keyName);
    final d = await opened(vault);
    expect(d.entries(), isEmpty);
    d.line('new');
    expect((await opened(vault)).entries().map((e) => e.event), ['new']);
  });

  test('the key store fails: the log lives in memory and says so', () async {
    final d = await opened(_BrokenVault());
    expect(d.onDisk, isFalse);
    d.line('still logged');
    expect(d.entries().map((e) => e.event), [
      'diag log in memory only',
      'still logged',
    ]);
    expect(logFile().existsSync(), isFalse);
  });

  test('the setting changes the limit at once', () async {
    final vault = MemoryKeyVault();
    final d = await opened(vault, limitKib: 256);
    for (var i = 0; i < 300; i++) {
      d.event(DiagLevel.info, 'event', {'i': i});
    }
    final before = logFile().lengthSync();
    expect(before, greaterThan(8 * 1024));
    d.setLimitKib(4);
    d.line('after');
    expect(logFile().lengthSync(), lessThanOrEqualTo(4 * 1024));
    expect(d.entries().last.event, 'after');
  });

  test('the setting changes while the log is being opened: the file and '
      'the log take the same limit', () async {
    final gate = Completer<void>();
    final d = AppDiag(echo: false);
    addTearDown(d.dispose);
    final opening = d.open(
      vault: _SlowVault(gate.future),
      crypto: crypto,
      dir: dir,
      limitKib: 1024,
    );
    d.setLimitKib(16);
    gate.complete();
    await opening;
    expect(d.onDisk, isTrue);
    final text = SafeText('word ' * 100);
    for (var i = 0; i < 200; i++) {
      d.event(DiagLevel.info, 'event', {'i': i, 'text': text});
    }
    expect(logFile().lengthSync(), lessThanOrEqualTo(16 * 1024));
  });

  group('the wipe of the local data (LocalDataWiper; its call of `erase`: profile_log_test.dart)', () {
    Future<void> wipe(KeyVault vault) => LocalDataWiper(
      supportDir: tmp.path,
      profiles: MemoryProfilesFile(),
      keys: ProfileKeyStore(vault, crypto),
      closeAll: () async {},
      eraseDiag: () {},
      logOut: (_, _) async {},
    ).wipe();

    test('deletes the log\'s key and ends as «wiped»; the file left on '
        'disk cannot be read and starts anew at the next start', () async {
      final vault = MemoryKeyVault();
      final d = await opened(vault);
      d.line('before the wipe');
      await wipe(vault); // throws WipeIncomplete if a mnemos.* key is left
      expect(vault.values.keys, isNot(contains(AppDiag.keyName)));
      // This run goes on writing with the key it holds…
      d.line('after the wipe');
      // …and the next one has no key for any of it.
      final next = await opened(vault);
      expect(next.entries(), isEmpty);
    });

    test('an unfinished wipe: the log makes no key, so the wipe that is '
        'finished at this start finds none left', () async {
      final vault = MemoryKeyVault();
      await vault.write(AppLock.wipingName, Uint8List.fromList([1]));
      final d = await opened(vault);
      expect(d.onDisk, isFalse);
      expect(vault.values.keys, isNot(contains(AppDiag.keyName)));
      d.line('logged in memory');
      expect(d.entries().last.event, 'logged in memory');
      await wipe(vault);
    });
  });
}

final class _BrokenVault implements KeyVault {
  @override
  Future<Uint8List?> read(String name) async => throw StateError('locked');
  @override
  Future<void> write(String name, Uint8List value) async =>
      throw StateError('locked');
  @override
  Future<void> delete(String name) async {}
  @override
  Future<void> deletePrefix(String prefix) async {}
  @override
  Future<List<String>> names() async => const [];
}

/// A key store that answers only after [gate].
final class _SlowVault implements KeyVault {
  _SlowVault(this.gate);
  final Future<void> gate;
  final _inner = MemoryKeyVault();

  @override
  Future<Uint8List?> read(String name) async {
    await gate;
    return _inner.read(name);
  }

  @override
  Future<void> write(String name, Uint8List value) => _inner.write(name, value);
  @override
  Future<void> delete(String name) => _inner.delete(name);
  @override
  Future<void> deletePrefix(String prefix) => _inner.deletePrefix(prefix);
  @override
  Future<List<String>> names() => _inner.names();
}
