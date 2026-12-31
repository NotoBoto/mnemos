// Wiping the local data after too many wrong tries (requirements 8.5): only
// the app's own profile folders and keys, never anything beside them
// (dispatcher's conditions 16.12.2026).
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/lock/local_data_wiper.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart';

void main() {
  late CryptoPrimitives crypto;
  late Directory root;
  late String support;
  final sep = Platform.pathSeparator;

  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  setUp(() {
    root = Directory.systemTemp.createTempSync('mnemos_wipe');
    support = '${root.path}${sep}app';
    Directory('$support${sep}profiles').createSync(recursive: true);
  });
  tearDown(() => root.deleteSync(recursive: true));

  ProfileRecord rec(String id) => ProfileRecord(
    id: id,
    name: id,
    chatId: -100,
    storageId: Uint8List(16),
    deviceId: Uint8List(16),
  );

  File put(String path, [String text = 'x']) => File(path)
    ..createSync(recursive: true)
    ..writeAsStringSync(text);

  test('the profiles\' folders and keys go, listed or not (V2); whatever '
      'lies beside them stays: other folders, a planted id, the target of a '
      'link', () async {
    // The app's data.
    put('$support${sep}profiles${sep}p-0000000a${sep}db${sep}local.db');
    put(
      '$support${sep}profiles${sep}p-0000000a${sep}tdlib${sep}db${sep}td.binlog',
    );
    put('$support${sep}profiles${sep}p-0000000b${sep}cache${sep}x.bin');
    // Beside them: must stay.
    final secrets = put(
      '${root.path}${sep}mnemos-dev${sep}secrets${sep}telegram.json',
    );
    final tdlibData = put(
      '${root.path}${sep}mnemos-dev${sep}tdlib-data${sep}main${sep}td.binlog',
    );
    final lab = put('${root.path}${sep}lab${sep}data.db');
    final settings = put('$support${sep}settings.json', '{}');
    // A profile the list does not name (a wizard cut short): goes too.
    put('$support${sep}profiles${sep}p-0000000c${sep}local.db');
    final orphan = put('$support${sep}profiles${sep}notes.txt');
    // A link inside a profile that points outside: only the link goes.
    Link('$support${sep}profiles${sep}p-0000000b${sep}out')
        .createSync('${root.path}${sep}mnemos-dev');

    final profilesFile = MemoryProfilesFile();
    await profilesFile.write(
      ProfileList([
        rec('p-0000000a'),
        rec('p-0000000b'),
        // Planted ids: never followed.
        rec('..'),
        rec('p-0000000a$sep..$sep..$sep..${sep}mnemos-dev'),
        rec('C:${sep}Windows'),
      ], defaultId: 'p-0000000a'),
    );
    final vault = MemoryKeyVault();
    final keys = ProfileKeyStore(vault, crypto);
    for (final id in ['p-0000000a', 'p-0000000b', 'p-0000000c']) {
      await vault.write('${ProfileKeyStore.prefix(id)}db', Uint8List(32));
    }
    await vault.write('mnemos-dev.other', Uint8List(4));
    final loggedOut = <String>[];
    var closed = false;

    await LocalDataWiper(
      supportDir: support,
      profiles: profilesFile,
      keys: keys,
      closeAll: () async => closed = true,
      eraseDiag: () {},
      logOut: (id, dir) async {
        expect(dir, endsWith('profiles$sep$id'));
        loggedOut.add(id);
      },
    ).wipe();

    expect(closed, isTrue);
    expect(
      loggedOut,
      unorderedEquals(['p-0000000a', 'p-0000000b', 'p-0000000c']),
    );
    expect(
      Directory('$support${sep}profiles${sep}p-0000000a').existsSync(),
      isFalse,
    );
    expect(
      Directory('$support${sep}profiles${sep}p-0000000b').existsSync(),
      isFalse,
    );
    expect(
      Directory('$support${sep}profiles${sep}p-0000000c').existsSync(),
      isFalse,
    );
    for (final f in [secrets, tdlibData, lab, settings, orphan]) {
      expect(f.existsSync(), isTrue, reason: f.path);
    }
    expect(Directory('${root.path}${sep}mnemos-dev').existsSync(), isTrue);
    expect((await profilesFile.read()).profiles, isEmpty);
    expect(vault.values.keys, {'mnemos-dev.other'});
  });

  test('a logout that fails or hangs does not stop the wipe', () async {
    put('$support${sep}profiles${sep}p-0000000a${sep}db${sep}local.db');
    final profilesFile = MemoryProfilesFile();
    await profilesFile.write(ProfileList([rec('p-0000000a')]));
    await LocalDataWiper(
      supportDir: support,
      profiles: profilesFile,
      keys: ProfileKeyStore(MemoryKeyVault(), crypto),
      closeAll: () async => throw StateError('x'),
      eraseDiag: () {},
      logOut: (_, _) => Completer<void>().future,
      logOutTimeout: const Duration(milliseconds: 10),
    ).wipe();
    expect(
      Directory('$support${sep}profiles${sep}p-0000000a').existsSync(),
      isFalse,
    );
  });

  test('a folder that cannot be deleted: the keys go anyway, the folder is '
      'marked for the next first run, the others go on', () async {
    final busy = Directory('$support${sep}profiles${sep}p-0000000a')
      ..createSync(recursive: true);
    put('$support${sep}profiles${sep}p-0000000b${sep}x.db');
    final profilesFile = MemoryProfilesFile();
    await profilesFile.write(
      ProfileList([rec('p-0000000a'), rec('p-0000000b')]),
    );
    final vault = MemoryKeyVault();
    final keys = ProfileKeyStore(vault, crypto);
    await vault.write(
      '${ProfileKeyStore.prefix('p-0000000a')}db',
      Uint8List(32),
    );
    // An open file: Windows refuses to delete it.
    final held = File('${busy.path}${sep}td.binlog')
        .openSync(mode: FileMode.write);
    try {
      await LocalDataWiper(
        supportDir: support,
        profiles: profilesFile,
        keys: keys,
        closeAll: () async {},
        eraseDiag: () {},
        logOut: (_, _) async {},
      ).wipe();
    } finally {
      held.closeSync();
    }
    expect(vault.values, isEmpty);
    expect(
      Directory('$support${sep}profiles${sep}p-0000000b').existsSync(),
      isFalse,
    );
    expect((await profilesFile.read()).profiles, isEmpty);
    if (Platform.isWindows) {
      expect(
        File('${busy.path}${sep}first-run.unfinished').existsSync(),
        isTrue,
      );
    }
  });

  test('V2: an unreadable profiles.json still wipes the folders and every '
      '`mnemos.*` key; keys but TDLib\'s go before the logout, TDLib\'s '
      'after', () async {
    put('$support${sep}profiles${sep}p-0000000a${sep}tdlib${sep}td.binlog');
    final vault = MemoryKeyVault();
    final keys = ProfileKeyStore(vault, crypto);
    for (final n in ['mk.1', 'mk.current', 'db', 'cache', 'tdlib']) {
      await vault.write(
        '${ProfileKeyStore.prefix('p-0000000a')}$n',
        Uint8List(32),
      );
    }
    // A profile the store alone knows (no folder, not listed).
    await vault.write(
      '${ProfileKeyStore.prefix('p-0000000d')}db',
      Uint8List(32),
    );
    await vault.write('lock.hash', Uint8List(32));
    final seenAtLogout = <String>{};
    final profilesFile = _BrokenProfilesFile();
    await LocalDataWiper(
      supportDir: support,
      profiles: profilesFile,
      keys: keys,
      closeAll: () async {},
      eraseDiag: () {},
      logOut: (id, _) async => seenAtLogout.addAll(await vault.names()),
    ).wipe();
    expect(seenAtLogout, {
      '${ProfileKeyStore.prefix('p-0000000a')}tdlib',
      'lock.hash',
    });
    expect(
      Directory('$support${sep}profiles${sep}p-0000000a').existsSync(),
      isFalse,
    );
    expect(vault.values.keys, {'lock.hash'}, reason: 'the lock\'s own');
    expect(profilesFile.written, isTrue);
  });

  test('V2: a store that cannot be listed: the known names of every found '
      'profile go one by one', () async {
    put('$support${sep}profiles${sep}p-0000000a${sep}x.db');
    final inner = MemoryKeyVault();
    final p = ProfileKeyStore.prefix('p-0000000a');
    for (final n in ['mk.1', 'mk.2', 'mk.current', 'db', 'cache', 'tdlib']) {
      await inner.write('$p$n', Uint8List(32));
    }
    await inner.write('${p}mk.current', Uint8List.fromList('2'.codeUnits));
    await inner.write('${p}lock.hash', Uint8List(32));
    await LocalDataWiper(
      supportDir: support,
      profiles: MemoryProfilesFile(),
      keys: ProfileKeyStore(_UnlistableVault(inner), crypto),
      closeAll: () async {},
      eraseDiag: () {},
      logOut: (_, _) async {},
    ).wipe();
    expect(inner.values, isEmpty);
  });

  test('V2: a key that cannot be deleted: not reported as wiped', () async {
    final inner = MemoryKeyVault();
    await inner.write(
      '${ProfileKeyStore.prefix('p-0000000a')}db',
      Uint8List(32),
    );
    await expectLater(
      LocalDataWiper(
        supportDir: support,
        profiles: MemoryProfilesFile(),
        keys: ProfileKeyStore(_StuckVault(inner), crypto),
        closeAll: () async {},
        eraseDiag: () {},
        logOut: (_, _) async {},
      ).wipe(),
      throwsA(isA<WipeIncomplete>()),
    );
  });

  test('V2: a store that can neither be listed nor delete: not reported as '
      'wiped (review of PR 65)', () async {
    put('$support${sep}profiles${sep}p-0000000a${sep}x.db');
    final inner = MemoryKeyVault();
    await inner.write(
      '${ProfileKeyStore.prefix('p-0000000a')}db',
      Uint8List(32),
    );
    await expectLater(
      LocalDataWiper(
        supportDir: support,
        profiles: MemoryProfilesFile(),
        keys: ProfileKeyStore(_StuckUnlistableVault(inner), crypto),
        closeAll: () async {},
        eraseDiag: () {},
        logOut: (_, _) async {},
      ).wipe(),
      throwsA(isA<WipeIncomplete>()),
    );
  });

  test('profiles root that is a link: nothing is deleted through it', () {
    final elsewhere = Directory('${root.path}${sep}elsewhere')..createSync();
    put('${elsewhere.path}${sep}p-0000000a${sep}keep.db');
    final app2 = '${root.path}${sep}app2';
    Directory(app2).createSync();
    Link('$app2${sep}profiles').createSync(elsewhere.path);
    final w = LocalDataWiper(
      supportDir: app2,
      profiles: MemoryProfilesFile(),
      keys: ProfileKeyStore(MemoryKeyVault(), crypto),
      closeAll: () async {},
      eraseDiag: () {},
      logOut: (_, _) async {},
    );
    expect(w.profileDir('p-0000000a'), isNull);
  });

  test('profileDir: only `p-` and 8 hex digits under <data>/profiles', () {
    final w = LocalDataWiper(
      supportDir: support,
      profiles: MemoryProfilesFile(),
      keys: ProfileKeyStore(MemoryKeyVault(), crypto),
      closeAll: () async {},
      eraseDiag: () {},
      logOut: (_, _) async {},
    );
    expect(w.profileDir('p-0123abcd'), endsWith('profiles${sep}p-0123abcd'));
    for (final bad in [
      '..',
      '.',
      '',
      'p-0123ABCD',
      'p-0123abc',
      'x',
      'p-0123abcd/..',
      '/',
    ]) {
      expect(w.profileDir(bad), isNull, reason: bad);
    }
  });
}

/// A `profiles.json` that cannot be read.
final class _BrokenProfilesFile implements ProfilesFile {
  bool written = false;
  @override
  Future<ProfileList> read() async => throw const FormatException('broken');
  @override
  Future<void> write(ProfileList list) async => written = true;
}

/// A store whose names cannot be listed (readAll fails).
final class _UnlistableVault implements KeyVault {
  _UnlistableVault(this.inner);
  final MemoryKeyVault inner;
  @override
  Future<Uint8List?> read(String name) => inner.read(name);
  @override
  Future<void> write(String name, Uint8List value) => inner.write(name, value);
  @override
  Future<void> delete(String name) => inner.delete(name);
  @override
  Future<void> deletePrefix(String prefix) => throw StateError('readAll');
  @override
  Future<List<String>> names() => throw StateError('readAll');
}

/// A store that refuses every delete.
final class _StuckVault implements KeyVault {
  _StuckVault(this.inner);
  final MemoryKeyVault inner;
  @override
  Future<Uint8List?> read(String name) => inner.read(name);
  @override
  Future<void> write(String name, Uint8List value) => inner.write(name, value);
  @override
  Future<void> delete(String name) => throw StateError('locked');
  @override
  Future<void> deletePrefix(String prefix) => throw StateError('locked');
  @override
  Future<List<String>> names() => inner.names();
}

/// Neither lists nor deletes.
final class _StuckUnlistableVault implements KeyVault {
  _StuckUnlistableVault(this.inner);
  final MemoryKeyVault inner;
  @override
  Future<Uint8List?> read(String name) => inner.read(name);
  @override
  Future<void> write(String name, Uint8List value) => inner.write(name, value);
  @override
  Future<void> delete(String name) => throw StateError('locked');
  @override
  Future<void> deletePrefix(String prefix) => throw StateError('locked');
  @override
  Future<List<String>> names() => throw StateError('readAll');
}
