import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:sqlite3/sqlite3.dart';

import 'disk_channel.dart';
import 'file_io.dart';
import 'mirror_dir.dart';

/// The tdjson library that `tools/fetch_tdlib.sh` installs into the checkout
/// (Windows: `packages/mnemos_tdlib/windows/bin/tdjson.dll`, Linux:
/// `packages/mnemos_tdlib/linux/lib/libtdjson.so`), looked for in [start] and
/// its parents. Null if there is none: then the system library path is used.
/// MNEMOS_TDJSON, when set, wins over it.
String? checkoutTdjson(Directory start, {String? os}) {
  final rel = switch (os ?? Platform.operatingSystem) {
    'windows' => 'packages/mnemos_tdlib/windows/bin/tdjson.dll',
    'linux' => 'packages/mnemos_tdlib/linux/lib/libtdjson.so',
    _ => null,
  };
  if (rel == null) return null;
  var dir = start.absolute;
  while (true) {
    final file = File('${dir.path}/$rel');
    if (file.existsSync()) return file.path;
    final parent = dir.parent;
    if (parent.path == dir.path) return null;
    dir = parent;
  }
}

const usage = '''
Mnemos command-line tool (developer tool, docs/ARCHITECTURE.md section 8).

  mnemos [options] <command> [arguments]

Channel (one of):
  --channel-dir <dir>   channel kept in a folder (demonstration, no network)
  --account <label>     Telegram test account from test_accounts.json

Options:
  --data <dir>          this device's data (database, keys, logs)
  --chat-id <id>        channel of an existing storage (TDLib, first run of
                        another device)

Commands:
  init                  create a storage in an empty channel
  login                 log the account in (TDLib); codes are typed by you
  put <local> [folder]  upload a file or a folder into [folder]
  ls [path]             list a folder
  get <path> <dest>     download a file
  sync                  read the channel and send own operations
  fsck                  integrity check
  snapshot              publish an index snapshot
  mirror <dir>          copy the channel into a mirror folder (12.3); the
                        first run enables the mirror for this device
  restore <dir>         restore the storage from a mirror folder into the
                        given channel (empty), a new epoch (12.6); then
                        use this data folder as usual; --accept-older:
                        also when the mirror holds records of a newer key

TDLib (--account) is MNEMOS_TDJSON, else the copy tools/fetch_tdlib.sh put
into the checkout (found from the current folder up), else the system one.
The storage password comes from MNEMOS_PASSWORD or is asked for; restore
also takes the 24 recovery words from MNEMOS_RECOVERY_KEY.
''';

/// Wrong arguments or state; printed without a stack.
final class CliError implements Exception {
  const CliError(this.message);
  final String message;
  @override
  String toString() => message;
}

final class CliOptions {
  CliOptions({
    required this.command,
    required this.rest,
    required this.dataDir,
    this.channelDir,
    this.account,
    this.chatId,
    this.acceptOlder = false,
  });
  final String command;
  final List<String> rest;
  final String dataDir;
  final String? channelDir;
  final String? account;
  final int? chatId;

  /// `restore`: go on though the state may not be the last (SYNC-12.2-c).
  final bool acceptOlder;
}

String _defaultDataDir(Map<String, String> env, String name) {
  final sep = Platform.pathSeparator;
  final base =
      env['LOCALAPPDATA'] ?? '${env['HOME'] ?? '.'}$sep.local${sep}share';
  return '$base${sep}mnemos-dev${sep}cli-data$sep$name';
}

CliOptions parseArgs(List<String> args, Map<String, String> env) {
  String? channelDir, account, data, chatId;
  var acceptOlder = false;
  final positional = <String>[];
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    String value() {
      if (i + 1 >= args.length) throw CliError('$a needs a value');
      return args[++i];
    }

    switch (a) {
      case '--channel-dir':
        channelDir = value();
      case '--account':
        account = value();
      case '--data':
        data = value();
      case '--chat-id':
        chatId = value();
      case '--accept-older':
        acceptOlder = true;
      case '-h' || '--help':
        throw const CliError(usage);
      default:
        if (a.startsWith('--')) throw CliError('unknown option $a\n\n$usage');
        positional.add(a);
    }
  }
  if (positional.isEmpty) throw const CliError(usage);
  if ((channelDir == null) == (account == null)) {
    throw const CliError('give exactly one of --channel-dir and --account');
  }
  final name = account == null
      ? 'demo'
      : account.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-');
  return CliOptions(
    command: positional.first,
    rest: positional.sublist(1),
    dataDir: data ?? _defaultDataDir(env, name),
    channelDir: channelDir,
    account: account,
    chatId: chatId == null
        ? null
        : int.tryParse(chatId) ?? (throw const CliError('bad --chat-id')),
    acceptOlder: acceptOlder,
  );
}

/// `state.json` of a data folder: which storage, which device, which chat.
final class _State {
  _State(this.file);
  final File file;
  Uint8List? storageId;
  Uint8List? deviceId;
  int? chatId;
  Uint8List? mirrorId;

  bool get initialised => storageId != null;

  void load() {
    if (!file.existsSync()) return;
    final j = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    storageId = hexDecode(j['storage_id'] as String);
    deviceId = hexDecode(j['device_id'] as String);
    chatId = j['chat_id'] as int?;
    final m = j['mirror_id'] as String?;
    mirrorId = m == null ? null : hexDecode(m);
  }

  void save() {
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(
      jsonEncode({
        'storage_id': hexOf(storageId!),
        'device_id': hexOf(deviceId!),
        'chat_id': ?chatId,
        if (mirrorId != null) 'mirror_id': hexOf(mirrorId!),
      }),
      flush: true,
    );
  }
}

/// Questions the tool asks on the terminal.
abstract interface class CliPrompts implements LoginPrompts {
  Future<String> storagePassword();
}

final class TerminalPrompts implements CliPrompts {
  const TerminalPrompts();

  String _read(String prompt, {bool secret = false}) {
    stdout.write(prompt);
    final echo = stdin.hasTerminal && secret;
    if (echo) stdin.echoMode = false;
    try {
      return stdin.readLineSync(encoding: utf8)?.trim() ?? '';
    } finally {
      if (echo) {
        stdin.echoMode = true;
        stdout.writeln();
      }
    }
  }

  @override
  Future<String> storagePassword() async =>
      _read('Storage password: ', secret: true);

  @override
  Future<String> phoneNumber() async =>
      _read('Phone number (international format): ');

  @override
  Future<String> code() async => _read('Login code: ');

  @override
  Future<String> password(String hint) async => _read(
    hint.isEmpty ? 'Cloud password: ' : 'Cloud password (hint: $hint): ',
    secret: true,
  );
}

/// Runs one command. Returns the exit code.
Future<int> runCli(
  List<String> args, {
  StringSink? out,
  StringSink? err,
  Map<String, String>? environment,
  CliPrompts prompts = const TerminalPrompts(),
  KeysService Function(CryptoPrimitives)? keysService,
}) async {
  final o = out ?? stdout;
  final e = err ?? stderr;
  final env = environment ?? Platform.environment;
  try {
    final opts = parseArgs(args, env);
    await _Run(opts, env, o, prompts, keysService).run();
    return 0;
  } on CliError catch (x) {
    e.writeln(x.message);
    return 64;
  } on AccountRefused catch (x) {
    e.writeln('account refused: ${x.message}');
    return 65;
  } on ChannelException catch (x) {
    e.writeln('channel error: ${scrubText(x.toString())}');
    return 69;
  } on WrongPasswordException {
    e.writeln('wrong storage password');
    return 65;
  }
}

final class _Run {
  _Run(this.opts, this.env, this.out, this.prompts, this.keysServiceOf);

  final CliOptions opts;
  final Map<String, String> env;
  final StringSink out;
  final CliPrompts prompts;
  final KeysService Function(CryptoPrimitives)? keysServiceOf;
  final _sep = Platform.pathSeparator;

  late final CryptoPrimitives crypto;
  late final _State state = _State(File('${opts.dataDir}${_sep}state.json'));
  TdJson? _td;

  Future<void> run() async {
    const known = {
      'init',
      'login',
      'put',
      'ls',
      'get',
      'sync',
      'fsck',
      'snapshot',
      'mirror',
      'restore',
    };
    if (!known.contains(opts.command)) {
      throw CliError('unknown command ${opts.command}\n\n$usage');
    }
    if (opts.command == 'login') return _login();
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
    state.load();
    // Without state.json, any command but init joins the storage of the
    // channel as a new device.
    if ((opts.command == 'init' || opts.command == 'restore') &&
        state.initialised) {
      throw const CliError('this data folder already has a storage');
    }
    final backend = await _openBackend();
    try {
      if (opts.command == 'restore') {
        await _restore(backend);
      } else {
        await _withProfile(backend);
      }
    } finally {
      await backend.close();
      await _td?.dispose();
    }
  }

  // ------------------------------------------------------------- backend

  Future<TdClient> _tdClient({bool login = false}) async {
    final config = devSessionConfig(opts.account!, environment: env);
    final td = _td = TdJson.open(
      libraryPath: env[tdjsonPathVariable] ?? checkoutTdjson(Directory.current),
    );
    final client = await td.createClient();
    try {
      final id = await authorize(
        client,
        config,
        prompts: login ? prompts : null,
        login: login,
        // Test accounts on the normal servers: only by hand, never in CI
        // (MNEMOS_LIVE_PRODUCTION=1; INVARIANTS.md #22, docs/LIVE_TESTS.md).
        allowProduction: liveProductionAllowed(env),
      );
      if (login) out.writeln('logged in; user id $id');
    } catch (_) {
      if (!client.isClosed) await client.close();
      await td.dispose();
      _td = null;
      rethrow;
    }
    return client;
  }

  Future<void> _login() async {
    if (opts.account == null) {
      throw const CliError('login needs --account');
    }
    final client = await _tdClient(login: true);
    await client.close();
    await _td?.dispose();
  }

  Future<ChannelBackend> _openBackend() async {
    if (opts.channelDir != null) {
      return DiskChannelBackend.open(Directory(opts.channelDir!));
    }
    final client = await _tdClient();
    var chatId = state.chatId ?? opts.chatId;
    final resumed = opts.command == 'restore' ? _restoreChat() : null;
    if (resumed != null) {
      chatId = resumed; // the channel of an interrupted restore
    } else if (opts.command == 'init' || opts.command == 'restore') {
      chatId = await createStorageChannel(client, 'Mnemos');
      if (opts.command == 'restore') {
        Directory(opts.dataDir).createSync(recursive: true);
        _restoreFile.writeAsStringSync(jsonEncode({'chat_id': chatId}));
      }
    }
    if (chatId == null) throw const CliError('no channel: give --chat-id');
    state.chatId = chatId;
    final temp = Directory('${opts.dataDir}${_sep}upload-tmp');
    await TdlibChannelBackend.clearTemp(temp);
    return TdlibChannelBackend.open(client, chatId: chatId, tempDir: temp);
  }

  /// Which channel this is (SYNC-12.6-a): the chat id, or for a channel
  /// folder a number derived from its path.
  int _channelRef() {
    final dir = opts.channelDir;
    if (dir == null) return state.chatId!;
    final h = crypto.blake2b(
      Uint8List.fromList(utf8.encode(Directory(dir).absolute.path)),
    );
    var v = 0;
    for (var i = 0; i < 6; i++) {
      v = (v << 8) | h[i];
    }
    return v;
  }

  // ------------------------------------------------------------- restore

  /// Kept from the creation of the new channel until the restore is done:
  /// a rerun after a crash goes on in the same channel.
  File get _restoreFile => File('${opts.dataDir}${_sep}restore.json');

  int? _restoreChat() {
    final f = _restoreFile;
    if (!f.existsSync()) return null;
    return (jsonDecode(f.readAsStringSync()) as Map)['chat_id'] as int?;
  }

  /// 12.6: the state from the mirror folder, then the switch into
  /// [backend] (an empty channel). The new epoch starts there.
  Future<void> _restore(ChannelBackend backend) async {
    if (opts.rest.length != 1) throw const CliError('restore <mirror dir>');
    final dir = Directory(opts.rest.first);
    if (!dir.existsSync()) throw const CliError('no such mirror folder');
    // Empty, or holding an interrupted restore (it starts with keys.bin):
    // the switch finds what it already wrote and goes on.
    final first = await backend.history(limit: 1);
    if (first.isNotEmpty && first.first.fileName != keysFileName) {
      throw const CliError('the channel is not empty');
    }
    final ks = keysServiceOf?.call(crypto) ?? KeysService(crypto);
    final store = DiskMirrorStore(DirMirrorFileSystem(dir));
    final words = env['MNEMOS_RECOVERY_KEY'];
    final RecoveryKey? rk = (words != null && words.trim().isNotEmpty)
        ? RecoveryKey.fromWords(crypto, words.trim().split(RegExp(r'\s+')))
        : null;
    final password = rk == null ? await _password() : null;
    final (OpenedStorage, Uint8List) opened;
    try {
      opened = await openMirrorStorage(
        crypto: crypto,
        store: store,
        password: password,
        recoveryKey: rk,
        keysService: ks,
      );
    } on StateError {
      throw const CliError('no readable keys.bin in the mirror folder');
    } finally {
      password?.fillRange(0, password.length, 0);
      rk?.dispose();
    }
    final (st, keysBin) = opened;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final contents = await readMirror(
      crypto: crypto,
      keys: st.keys,
      store: store,
      lastKnownDate: nowMs ~/ 1000,
    );
    final view = MirrorView(store, contents);
    state
      ..storageId = st.storageId
      ..deviceId = crypto.randomBytes(16);
    Directory(opts.dataDir).createSync(recursive: true);
    final dbFile = File('${opts.dataDir}${_sep}profile.db');
    if (dbFile.existsSync()) dbFile.deleteSync(); // an interrupted restore
    final db = _openDb();
    SyncEngine? engine;
    var done = false;
    try {
      engine = SyncEngine(
        db: db,
        crypto: crypto,
        keys: st.keys,
        storageId: st.storageId,
        deviceId: state.deviceId!,
        blockLoader: mirrorBlockLoader(crypto, view),
      );
      final restored = await restoreFromMirror(
        engine: engine,
        view: view,
        sqlite: sqlite3,
      );
      if (restored.mayBeOlder) {
        final warning =
            '${restored.newerKeyMissing ? 'the mirror holds records this key '
                      'does not open' : 'journal records in the mirror are '
                      'missing or damaged'}; '
            'the restored state may not be the last one'
            '${restored.recordsMissing ? ', files purged by the trash term '
                      'stay in the trash, their term starts again' : ''}';
        if (!opts.acceptOlder) {
          throw CliError('$warning (go on with --accept-older)');
        }
        out.writeln('warning: $warning');
      }
      final r = await ChannelSwitch(
        engine: engine,
        view: view,
        sqlite: sqlite3,
        newChannel: backend,
        newChannelRef: _channelRef(),
        keysBin: keysBin,
        fromMirrorChannel: false,
        appVersion: '0.0.1',
        nowMs: () => DateTime.now().millisecondsSinceEpoch,
      ).run();
      state.save();
      done = true;
      out
        ..writeln(
          'restored from the mirror'
          '${restored.emergency ? ' (emergency map)' : ''}',
        )
        ..writeln('new epoch: ${r.epoch}')
        ..writeln('parts uploaded: ${r.uploadedParts}')
        ..writeln(
          'objects missing or damaged in the mirror: ${r.outsideMirror}',
        );
      if (restored.emergency) {
        out.writeln(
          'warning: the map of the mirror was not complete'
          '${restored.approximate ? ': dates are approximate, and files '
                    'purged by the trash term may be back' : ', the copies '
                    'were used; check your important files'}',
        );
      }
    } finally {
      engine?.dispose(); // its prepared statements keep the file open
      st.keys.dispose();
      db.close();
      if (done) {
        if (_restoreFile.existsSync()) _restoreFile.deleteSync();
      } else if (dbFile.existsSync()) {
        dbFile.deleteSync(); // a rerun starts from the mirror again
      }
    }
  }

  // ------------------------------------------------------------- profile

  Future<Uint8List> _password() async {
    final fromEnv = env['MNEMOS_PASSWORD'];
    final p = (fromEnv != null && fromEnv.isNotEmpty)
        ? fromEnv
        : await prompts.storagePassword();
    if (p.isEmpty) throw const CliError('empty password');
    return Uint8List.fromList(utf8.encode(p));
  }

  /// A random key kept in a file of the data folder (developer tool: the
  /// app keeps its keys in the system key store, stage 3b).
  Uint8List _keyFile(String name) {
    final f = File('${opts.dataDir}$_sep$name');
    if (f.existsSync()) return hexDecode(f.readAsStringSync().trim());
    final k = crypto.randomBytes(32);
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(hexOf(k), flush: true);
    return k;
  }

  Database _openDb() {
    final db = sqlite3.open('${opts.dataDir}${_sep}profile.db');
    db.execute('PRAGMA key = "x\'${hexOf(_keyFile('db.key'))}\'"');
    db.select('SELECT count(*) FROM sqlite_master'); // Fails on a wrong key.
    return db;
  }

  Future<void> _withProfile(ChannelBackend backend) async {
    final ks = keysServiceOf?.call(crypto) ?? KeysService(crypto);
    final password = await _password();
    final OpenedStorage opened;
    if (opts.command == 'init') {
      opened = await createStorage(
        crypto: crypto,
        channel: backend,
        password: password,
        keysService: ks,
      );
      state
        ..storageId = opened.storageId
        ..deviceId = crypto.randomBytes(16)
        ..save();
      final words = opened.recoveryKey!.toWords();
      opened.recoveryKey!.dispose();
      out
        ..writeln('storage created')
        ..writeln('recovery key (write it down, it is shown once):')
        ..writeln('  ${words.sublist(0, 12).join(' ')}')
        ..writeln('  ${words.sublist(12).join(' ')}');
    } else {
      opened = await openStorage(
        crypto: crypto,
        channel: backend,
        password: password,
        keysService: ks,
      );
      if (!state.initialised) {
        state
          ..storageId = opened.storageId
          ..deviceId = crypto.randomBytes(16)
          ..save();
        out.writeln('joined the storage as a new device');
      } else if (hexOf(opened.storageId) != hexOf(state.storageId!)) {
        opened.keys.dispose();
        throw const CliError('the channel holds another storage');
      }
    }
    password.fillRange(0, password.length, 0);

    final db = _openDb();
    final host = CoreHost(crypto: crypto);
    final diagKey = crypto.secureCopy(_keyFile('diag.key'));
    final log = DiagLog(
      crypto: crypto,
      key: diagKey,
      store: FileDiagStore(File('${opts.dataDir}${_sep}diag.log')),
      nowMs: () => DateTime.now().millisecondsSinceEpoch,
    );
    final errors = <String>[];
    final sub = host.events.listen((ev) {
      if (ev is HostError) errors.add(ev.kind);
      // SYNC-13-c: writes wait on this device; reading goes on.
      if (ev is AccountStateChanged && ev.status != AccountStatus.ok) {
        errors.add('Telegram account ${ev.status.name}: writes wait here');
      }
      if (ev is SyncStopped) errors.add('sync stopped: ${ev.reason}');
      if (ev is ChannelOutdated) {
        errors.add('the storage moved to a newer channel; use that one');
      }
      if (ev is ChannelMoved) {
        out.writeln('moved to the channel of epoch ${ev.epoch}');
        for (final f in ev.notMoved) {
          out.writeln('not moved (no local file): ${f.name ?? '?'}');
        }
      }
    });
    try {
      final profile = await host.openProfile(
        ProfileConfig(
          id: 'cli',
          db: db,
          sqlite: sqlite3,
          backend: backend,
          keys: opened.keys,
          storageId: opened.storageId,
          deviceId: state.deviceId!,
          deviceName: 'mnemos_cli',
          channelRef: _channelRef(),
          platform: Platform.operatingSystem,
          appVersion: '0.0.1',
          sources: (key) {
            final f = File(key);
            return f.existsSync() ? FileSource(f) : null;
          },
          sinks: (key, {required resumeAt}) =>
              FileSink.open(key, resumeAt: resumeAt),
          // A one-shot command: no reason to wait for more operations.
          batchDelay: Duration.zero,
          // The command is the user's explicit request (INVARIANTS.md #31).
          policy: const TransferPolicy(
            backupWifiOnly: false,
            maintenanceWifiOnly: false,
          ),
          log: log,
        ),
      );
      await _command(profile);
      await profile.flush();
      while (!profile.isIdle) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    } finally {
      await sub.cancel();
      await host.dispose();
      log.dispose();
      diagKey.dispose();
      db.close();
    }
    if (errors.isNotEmpty) {
      throw CliError('finished with errors: ${errors.toSet().join(', ')}');
    }
  }

  // ------------------------------------------------------------ commands

  Future<void> _command(Profile p) async {
    final args = opts.rest;
    switch (opts.command) {
      case 'init':
        await p.flush();
        out.writeln('device registered');
      case 'sync':
        await p.sync();
        out.writeln('synced; ${p.list('').length} items at the top');
      case 'ls':
        await p.sync();
        final path = args.isEmpty ? '' : args.first;
        for (final n in p.list(path)) {
          out.writeln(
            n.isFolder ? '${n.name}/' : '${n.name}\t${n.size ?? '?'} B',
          );
        }
      case 'put':
        if (args.isEmpty) throw const CliError('put <local> [folder]');
        await p.sync();
        final queued = _queueUploads(
          p,
          args[0],
          args.length > 1 ? args[1] : '',
        );
        final done = await p.runTransfers();
        out.writeln('uploaded $done of $queued files');
        if (done != queued) throw const CliError('some uploads failed');
      case 'get':
        if (args.length != 2) throw const CliError('get <path> <dest>');
        await p.sync();
        final node = p.stat(args[0]);
        if (node == null || node.isFolder) {
          throw const CliError('no such file in the storage');
        }
        var dest = File(args[1]).absolute.path;
        if (Directory(dest).existsSync()) dest = '$dest$_sep${node.name}';
        p.download(args[0], dest);
        final done = await p.runTransfers();
        if (done == 0) throw const CliError('download failed');
        out.writeln('saved ${node.size} B');
      case 'fsck':
        final r = await p.fsck();
        out
          ..writeln('damaged objects: ${r.damaged}')
          ..writeln('adopted objects: ${r.adopted}')
          ..writeln('leftover parts: ${r.leftoverParts}')
          ..writeln('stale keys files: ${r.staleKeys}')
          ..writeln('keys.bin pinned: ${r.keysPinned}')
          ..writeln('snapshot pinned: ${r.snapshotPinned}')
          ..writeln('sequence gaps: ${r.seqGaps}')
          ..writeln('rollback: ${r.rollback}');
      case 'snapshot':
        await p.snapshotNow();
        out.writeln('snapshot published');
      case 'mirror':
        if (args.length != 1) throw const CliError('mirror <dir>');
        final dir = Directory(args.first)..createSync(recursive: true);
        await p.sync();
        var mid = state.mirrorId;
        if (mid == null) {
          mid = await p.setMirror(kind: MirrorKinds.disk, enabled: true);
          state
            ..mirrorId = mid
            ..save();
        }
        final run = await p.runMirror(
          mid,
          DiskMirrorStore(DirMirrorFileSystem(dir), source: p.backend),
          forceSeen: true,
        );
        out
          ..writeln('copied ${run.copied} messages up to ${run.upto}')
          ..writeln(
            'removed ${run.removed} copies'
            '${run.removeFailed > 0 ? ', ${run.removeFailed} failed' : ''}',
          );
    }
  }

  int _queueUploads(Profile p, String local, String folder) {
    final type = FileSystemEntity.typeSync(local);
    String join(String a, String b) => a.isEmpty ? b : '$a/$b';
    if (type == FileSystemEntityType.file) {
      final f = File(local).absolute;
      p.putFile(
        f.path,
        join(folder, f.uri.pathSegments.last),
        mtimeMs: f.lastModifiedSync().millisecondsSinceEpoch,
      );
      return 1;
    }
    if (type != FileSystemEntityType.directory) {
      throw const CliError('no such local file or folder');
    }
    final root = Directory(local).absolute;
    final rootName = root.uri.pathSegments.where((s) => s.isNotEmpty).last;
    var n = 0;
    // SYNC-4.5-f: one folder is one queue batch; its small files may share
    // a container.
    final batch = p.newUploadBatch();
    final files =
        root
            .listSync(recursive: true, followLinks: false)
            .whereType<File>()
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    for (final f in files) {
      final rel = f.path
          .substring(root.path.length)
          .replaceAll(r'\', '/')
          .replaceFirst(RegExp('^/+'), '');
      p.putFile(
        f.path,
        join(join(folder, rootName), rel),
        mtimeMs: f.lastModifiedSync().millisecondsSinceEpoch,
        batch: batch,
      );
      n++;
    }
    return n;
  }
}
