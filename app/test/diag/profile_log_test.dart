// The logs of the profiles in «Сообщить об ошибке» (requirements 8.6;
// INVARIANTS.md #25; docs/ARCHITECTURE.md, section 6), the way the app
// goes: its own providers, a profile over the channel in memory.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/core/sessions.dart';
import 'package:mnemos/src/diag/app_diag.dart';
import 'package:mnemos/src/diag/app_diag_store.dart';
import 'package:mnemos/src/diag/diag_providers.dart';
import 'package:mnemos/src/diag/profile_log.dart';
import 'package:mnemos/src/diag/report.dart';
import 'package:mnemos/src/first_run/first_run_providers.dart';
import 'package:mnemos/src/lock/app_lock.dart';
import 'package:mnemos/src/lock/lock_providers.dart';
import 'package:mnemos/src/lock/profile_lock.dart';
import 'package:mnemos/src/providers.dart';
import 'package:mnemos/src/testing/test_backend.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:sqlite3/common.dart' show CommonDatabase;

import '../support.dart' show fakeReportInfo;

final _sep = Platform.pathSeparator;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late MemoryKeyVault vault;
  late SettingsStore settings;
  late AppDiag diag;
  late ProviderContainer container;
  late CommonDatabase db;

  /// The app started on [tmp] and [vault], its profile open.
  Future<void> start() async {
    settings = SettingsStore(MemorySettingsFile());
    await settings.load();
    diag = AppDiag(echo: false);
    container = ProviderContainer(
      overrides: [
        settingsStoreProvider.overrideWithValue(settings),
        supportDirProvider.overrideWithValue(tmp.path),
        keyVaultProvider.overrideWithValue(vault),
        profilesFileProvider.overrideWithValue(
          JsonProfilesFile('${tmp.path}${_sep}profiles.json'),
        ),
        appDiagProvider.overrideWithValue(diag),
        ...testBackendOverrides(),
      ],
    );
    await diag.open(
      vault: vault,
      crypto: await container.read(cryptoProvider.future),
      dir: '${tmp.path}${_sep}diag',
      limitKib: 256,
    );
    container.listen(startupProvider, (_, _) {});
    await container.read(
      startupProvider.future,
    ); // seeds the profile and opens it
  }

  Future<OpenProfile> opened() async =>
      (await container.read(sessionsProvider.future)).open.single;

  String report() => buildReport(
    fakeReportInfo,
    diag,
    container.read(profileLogsProvider)(),
  ).text('');

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('mnemos-plog-');
    vault = MemoryKeyVault();
    await start();
    db = (await opened()).profile.config.db;
  });
  tearDown(() async {
    await (await container.read(sessionsProvider.future)).closeAll();
    container.dispose();
    diag.dispose();
    db.close(); // the core leaves it open; Windows deletes no open file
    tmp.deleteSync(recursive: true);
  });

  File logOf(OpenProfile o) =>
      File('${tmp.path}${_sep}profiles$_sep${o.record.id}$_sep$profileLogName');

  test('the core\'s events of an open profile are in the report; names, '
      'hidden or not, paths and ids are not', () async {
    final o = await opened();
    final p = o.profile;
    p.putFile('asset-1', 'Отпуск/holiday.jpg');
    p.engine.enqueue([
      KnownOp('node.set', {'node_id': p.mkdirs('Тайник'), 'hidden': true}),
    ], nowMs: 1);
    p.putFile('asset-2', 'Тайник/secret plan.pdf');
    // As the host logs a failed task (`Profile._spawn`).
    p.log!.error(
      'task failed',
      FileSystemException(
        'Cannot open file',
        '${tmp.path}/Тайник/Anna\'s secret plan.pdf',
      ),
      StackTrace.fromString('#0  f (file:///C:/Mes Docs/holiday.dart:7:3)'),
      {'task': const SafeText('sync')},
    );
    diag.line('app event');

    final r = report();
    expect(r, contains('app event'));
    expect('[profile 1] upload queued'.allMatches(r), hasLength(2));
    expect(r, contains('[profile 1] task failed'));
    for (final lure in [
      'Отпуск', 'holiday', 'Тайник', 'secret', 'plan', 'Anna', 'Docs', //
      'asset', tmp.path, o.record.id, o.record.name, '${o.record.chatId}',
    ]) {
      expect(r, isNot(contains(lure)), reason: 'lure «$lure»');
    }
    // Sealed on the disk.
    expect(
      String.fromCharCodes(logOf(o).readAsBytesSync()),
      isNot(contains('upload')),
    );
  });

  test('entries of all logs go by time; each profile has its number', () async {
    final crypto = await container.read(cryptoProvider.future);
    var now = 0;
    DiagLog log() => DiagLog(
      crypto: crypto,
      key: crypto.randomKey(),
      store: MemoryDiagStore(),
      nowMs: () => now,
    );
    final app = AppDiag(echo: false, nowMs: () => now);
    final (a, b) = (log(), log());
    now = 1;
    b.info('one');
    now = 2;
    app.line('two');
    a.info('three');
    now = 3;
    app.line('four');
    expect(
      [
        for (final e in buildReport(fakeReportInfo, app, [a, b]).entries)
          e.split(' info ').last,
      ],
      ['[profile 2] one', 'two', '[profile 1] three', 'four'],
    );
    a.dispose();
    b.dispose();
  });

  test('the log is read again after a restart; a closed profile\'s log is '
      'neither shown nor written', () async {
    final o = await opened();
    o.profile.log!.info('before the restart');
    final sessions = await container.read(sessionsProvider.future);
    await sessions.closeProfile(o.record.id);
    final size = logOf(o).lengthSync();
    o.profile.log!.info('late');
    expect(logOf(o).lengthSync(), size);
    expect(report(), isNot(contains('[profile')));

    final again = (await openProfileLog(
      keys: await container.read(profileKeysProvider.future),
      dir: logOf(o).parent.path,
      id: o.record.id,
      limitKib: 256,
    ))!;
    expect(again.entries().map((e) => e.event), contains('before the restart'));
    again.dispose();
  });

  test('a profile behind its own lock, or whose lock is not known, is not in '
      'the report', () async {
    final o = await opened();
    o.profile.log!.info('profile event');
    final locks = await container.read(profileLocksProvider.future);
    await locks.set(
      o.record.id,
      LockKind.pin,
      Uint8List.fromList('246810'.codeUnits),
    );
    expect(report(), contains('profile event'), reason: 'open behind its lock');
    locks.lockAll();
    expect(report(), isNot(contains('[profile')));
    container.invalidate(profileLocksProvider);
    await container.read(profileLocksProvider.future);
    expect(report(), isNot(contains('[profile')), reason: 'not read yet');
  });

  test('a log still open after its folder was deleted does not bring the '
      'folder back', () async {
    final dir = Directory('${tmp.path}${_sep}profiles${_sep}p-0000000f')
      ..createSync(recursive: true);
    final log = (await openProfileLog(
      keys: await container.read(profileKeysProvider.future),
      dir: dir.path,
      id: 'p-0000000f',
      limitKib: 256,
    ))!..info('before');
    addTearDown(log.dispose);
    dir.deleteSync(recursive: true);
    log.info('after the wipe');
    expect(dir.existsSync(), isFalse);
  });

  test('a log that fails to open leaves the opening alone', () async {
    final sessions = ProfileSessions(
      host: await container.read(coreHostProvider.future),
      settings: settings,
      onAccountState: (_) {},
      openLog: (_) async => throw StateError('no key store'),
    );
    addTearDown(sessions.dispose);
    final o = await opened();
    await (await container.read(sessionsProvider.future))
        .closeProfile(o.record.id);
    final config = await (await container.read(profileOpenerProvider.future))!
        .config(o.record, unattended: false);
    addTearDown(config.db.close);
    final p = await sessions.openProfile(o.record, config, isDefault: false);
    expect(p.log, isNull);
    await sessions.closeAll();
  });

  test('«Размер журнала ошибок» reaches an open profile\'s log', () async {
    final o = await opened();
    await settings.set('diag_log_kib', 256);
    expect(o.profile.log!.limitBytes, 256 * 1024 * 3 ~/ 4);
    expect((o.profile.log!.store as AppDiagStore).maxFileBytes, 256 * 1024);
  });

  test('the wipe of the local data takes every log with it, and the rest of '
      'the run writes none', () async {
    final o = await opened();
    final log = o.profile.log!..info('profile event');
    diag.line('app event');
    final dir = Directory('${tmp.path}${_sep}diag');
    for (final name in AppDiag.filesOnDisk.skip(1)) {
      File('${dir.path}$_sep$name').writeAsStringSync('1');
    }
    expect(dir.listSync(), hasLength(AppDiag.filesOnDisk.length));

    await (await container.read(localDataWiperProvider.future)).wipe();
    log.info('late');
    diag.line('after the wipe');

    expect(dir.listSync(), isEmpty);
    expect(logOf(o).existsSync(), isFalse);
    expect(diag.onDisk, isFalse);
    expect(diag.entries().map((e) => e.event), ['after the wipe']);
    expect(vault.values.keys.where((n) => n.startsWith('mnemos.')), isEmpty);
  });

  test('no log and no new key while a wipe is unfinished', () async {
    final keys = await container.read(profileKeysProvider.future);
    await vault.write(AppLock.wipingName, keys.crypto.randomBytes(1));
    final before = vault.values.length;
    expect(
      await openProfileLog(keys: keys, dir: tmp.path, id: 'p-1', limitKib: 1),
      isNull,
    );
    expect(vault.values, hasLength(before));
  });
}
