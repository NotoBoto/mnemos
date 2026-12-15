/// The first-run wizard's state (requirements 8.4; docs/ARCHITECTURE.md,
/// section 10, «Первый запуск»). Lives in memory only; the password and the
/// recovery key are wiped when the wizard ends.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

import '../core/profile_keys.dart';
import '../core/profiles.dart';
import 'telegram_session.dart';

enum FirstRunStage {
  welcome,
  login,
  security,
  storages,
  password,
  recoveryKey,
  verifyKey,
  unlock,
  working,
  backup,
  mirror,
  done,
}

/// Why the wizard is showing an error (the screens word it).
enum FirstRunProblem {
  /// Telegram does not let the account create a channel (SYNC-13-c):
  /// the user creates one in the official app and picks it.
  cannotCreateChannel,

  /// The picked channel fails SYNC-13-b.
  channelUnfit,

  /// The picked channel already holds Mnemos data (SYNC-13-a).
  channelNotEmpty,
  wrongPassword,
  wrongRecoveryKey,
  wrongWords,
  network,
  other,
}

/// Minimum password length (requirements 8.4, no rules on its make-up).
const minPasswordLength = 12;

/// Writes the finished profile and opens it.
typedef ProfileFinisher = Future<void> Function(
  ProfileRecord record,
  OpenedStorage storage, {
  required bool newStorage,
});

final class FirstRun extends ChangeNotifier {
  FirstRun({
    required this.telegram,
    required this.keys,
    required this.crypto,
    required this.supportDir,
    required this.existing,
    required this.finish,
    this.keysService,
    this.askBackup = true,
    Random? random,
  }) : _random = random ?? Random.secure();

  final TelegramSessions telegram;
  final ProfileKeyStore keys;
  final CryptoPrimitives crypto;

  /// `<support>`: profiles live in `<support>/profiles/<id>`.
  final String supportDir;

  /// The profiles already on the device (for a new id).
  final ProfileList existing;
  final ProfileFinisher finish;

  /// Tests: fast Argon2id parameters.
  final KeysService? keysService;

  /// Photo backup is asked about on phones only.
  final bool askBackup;
  final Random _random;

  FirstRunStage stage = FirstRunStage.welcome;
  FirstRunProblem? problem;
  bool busy = false;

  TelegramSession? _session;
  StreamSubscription<LoginStep>? _steps;
  String? _profileId;
  AccountSecurity? security;
  List<FoundChannel> channels = const [];

  /// The channel the storage goes into or comes from; null: a new channel.
  FoundChannel? target;

  /// Telegram refused to create a channel: only picking one is offered.
  bool restricted = false;

  NewStorage? _draft;

  /// The two words the user must type back (indexes into 0..23).
  List<int> checkWords = const [];

  LoginStep? get loginStep => _session?.step;
  TelegramSession? get session => _session;

  /// The recovery key's words, shown once.
  List<String> get recoveryWords => _draft!.recoveryKey.toWords();

  /// The recovery key's text for the QR code and the file.
  String get recoveryText => recoveryWords.join(' ');

  String _dir(String id) {
    final sep = Platform.pathSeparator;
    return '$supportDir${sep}profiles$sep$id';
  }

  void _go(FirstRunStage s) {
    stage = s;
    problem = null;
    notifyListeners();
  }

  Future<T?> _run<T>(Future<T> Function() f) async {
    busy = true;
    problem = null;
    notifyListeners();
    try {
      return await f();
    } on NetworkError {
      problem = FirstRunProblem.network;
    } on FloodWait {
      problem = FirstRunProblem.network;
    } finally {
      busy = false;
      notifyListeners();
    }
    return null;
  }

  /// Welcome → login: a new profile id, its folder and TDLib key.
  Future<void> begin() async {
    await _run(() async {
      final id = existing.newId(
        (n) => Uint8List.fromList([
          for (var i = 0; i < n; i++) _random.nextInt(256),
        ]),
      );
      _profileId = id;
      final sep = Platform.pathSeparator;
      final dir = '${_dir(id)}${sep}tdlib';
      await Directory(dir).create(recursive: true);
      final key = await keys.tdlibKey(id, create: true);
      final s = await telegram.start(dir, key);
      _session = s;
      _steps = s.steps.listen((step) {
        if (step is LoginReady) {
          unawaited(_afterLogin());
        }
        notifyListeners();
      });
      _go(FirstRunStage.login);
    });
  }

  Future<void> _afterLogin() async {
    await _run(() async {
      security = await _session!.security();
      _go(FirstRunStage.security);
    });
  }

  /// Sets the longest account TTL (only on the user's tap, rule 23).
  Future<void> lengthenTtl() async {
    await _run(() async {
      final days = await _session!.lengthenTtl();
      security = AccountSecurity(
        ttlDays: days,
        hasPassword: security?.hasPassword ?? false,
      );
    });
  }

  /// Security → the storages of the account.
  Future<void> findStorages() async {
    await _run(() async {
      channels = await _session!.findChannels();
      _go(FirstRunStage.storages);
    });
  }

  /// A new storage in a new channel.
  void createNew() {
    target = null;
    _go(FirstRunStage.password);
  }

  /// A new storage in a channel the user made (the «cannot create»
  /// branch), or the end of an unfinished one.
  void useChannel(FoundChannel c) {
    if (c.check.holdsWrites) {
      problem = FirstRunProblem.channelUnfit;
      notifyListeners();
      return;
    }
    target = c;
    _go(FirstRunStage.password);
  }

  /// An existing storage: the password or the recovery key next.
  void connect(FoundChannel c) {
    target = c;
    _go(FirstRunStage.unlock);
  }

  /// Deletes an unfinished channel of this account (rule 38) and searches
  /// again.
  Future<void> deleteUnfinished(FoundChannel c) async {
    await _run(() async {
      try {
        await _session!.deleteUnfinished(c);
      } on StateError {
        problem = FirstRunProblem.channelNotEmpty;
        return;
      }
      channels = await _session!.findChannels();
      notifyListeners();
    });
  }

  /// Password → the recovery key (made now, before the channel).
  void setPassword(Uint8List password) {
    if (String.fromCharCodes(password).runes.length < minPasswordLength) {
      return;
    }
    _draft = prepareStorage(
      crypto: crypto,
      password: password,
      keysService: keysService,
    );
    password.fillRange(0, password.length, 0);
    final a = _random.nextInt(24);
    var b = _random.nextInt(23);
    if (b >= a) b++;
    checkWords = a < b ? [a, b] : [b, a];
    _go(FirstRunStage.recoveryKey);
  }

  void toVerify() => _go(FirstRunStage.verifyKey);
  void backToKey() => _go(FirstRunStage.recoveryKey);

  /// Checks the two words, then creates the storage.
  Future<void> verifyAndCreate(String first, String second) async {
    final words = recoveryWords;
    bool same(String typed, int i) =>
        typed.trim().toLowerCase() == words[i].toLowerCase();
    if (!same(first, checkWords[0]) || !same(second, checkWords[1])) {
      problem = FirstRunProblem.wrongWords;
      notifyListeners();
      return;
    }
    _go(FirstRunStage.working);
    final opened = await _run(() async {
      final t = target;
      int chatId;
      if (t == null) {
        try {
          chatId = await _session!.createChannel();
        } on AccountRestricted {
          restricted = true;
          channels = await _session!.findChannels();
          stage = FirstRunStage.storages;
          problem = FirstRunProblem.cannotCreateChannel;
          return null;
        }
      } else {
        chatId = t.chatId;
      }
      final backend = await _session!.channel(chatId);
      try {
        final s = await createStorage(
          crypto: crypto,
          channel: backend,
          prepared: _draft,
          reuseNotice: t?.kind == StorageChannelKind.unfinished,
        );
        return (s, chatId);
      } on StateError {
        stage = FirstRunStage.storages;
        problem = FirstRunProblem.channelNotEmpty;
        return null;
      }
    });
    if (opened == null) {
      if (stage == FirstRunStage.working) stage = FirstRunStage.verifyKey;
      notifyListeners();
      return;
    }
    await _finish(opened.$1, opened.$2, newStorage: true);
  }

  /// Opens an existing storage with the password or the 24 words.
  Future<void> unlock({Uint8List? password, List<String>? words}) async {
    RecoveryKey? rk;
    if (words != null) {
      try {
        rk = RecoveryKey.fromWords(crypto, words);
      } on Object {
        problem = FirstRunProblem.wrongRecoveryKey;
        notifyListeners();
        return;
      }
    }
    final t = target!;
    final opened = await _run(() async {
      final backend = await _session!.channel(t.chatId);
      try {
        return await openStorage(
          crypto: crypto,
          channel: backend,
          password: password,
          recoveryKey: rk,
          keysService: keysService,
        );
      } on WrongPasswordException {
        problem = FirstRunProblem.wrongPassword;
      } on WrongRecoveryKeyException {
        problem = FirstRunProblem.wrongRecoveryKey;
      } finally {
        password?.fillRange(0, password.length, 0);
        rk?.dispose();
      }
      return null;
    });
    if (opened != null) await _finish(opened, t.chatId, newStorage: false);
  }

  /// ARCHITECTURE.md 10: keys to the system store first, `profiles.json` last; a crash
  /// before that leaves an orphan [cleanupOrphans] removes.
  Future<void> _finish(
    OpenedStorage s,
    int chatId, {
    required bool newStorage,
  }) async {
    final id = _profileId!;
    final session = _session!;
    await keys.saveMasters(id, s.keys, strict: false);
    await keys.databaseKey(id, create: true);
    final record = ProfileRecord(
      id: id,
      name: 'Mnemos',
      chatId: chatId,
      storageId: s.storageId,
      deviceId: crypto.randomBytes(16),
      userId: session.userId,
      testDc: session.testDc,
    );
    // One TDLib client per folder: the profile opens its own.
    await _steps?.cancel();
    await session.close();
    _session = null;
    _draft?.recoveryKey.dispose();
    _draft = null;
    try {
      await finish(record, s, newStorage: newStorage);
    } finally {
      s.keys.dispose();
    }
    _go(askBackup ? FirstRunStage.backup : FirstRunStage.mirror);
  }

  void toMirror() => _go(FirstRunStage.mirror);
  void done() => _go(FirstRunStage.done);

  /// The wizard is left before the end: the session is logged out and
  /// everything of the unfinished profile removed.
  Future<void> abandon() async {
    final s = _session;
    final id = _profileId;
    await _steps?.cancel();
    if (s != null) await s.close(logOut: s.step is LoginReady);
    _session = null;
    _draft?.recoveryKey.dispose();
    _draft = null;
    if (id != null) {
      await keys.deleteAll(id);
      final d = Directory(_dir(id));
      if (d.existsSync()) await d.delete(recursive: true);
    }
    _profileId = null;
    _go(FirstRunStage.welcome);
  }

  @override
  void dispose() {
    unawaited(_steps?.cancel());
    _draft?.recoveryKey.dispose();
    super.dispose();
  }
}

/// Removes what an interrupted first run left: profile folders (and their
/// keys) that `profiles.json` does not list.
Future<void> cleanupOrphans(
  String supportDir,
  ProfileList list,
  ProfileKeyStore keys,
) async {
  final root = Directory('$supportDir${Platform.pathSeparator}profiles');
  if (!root.existsSync()) return;
  for (final e in root.listSync()) {
    if (e is! Directory) continue;
    final id = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (list.byId(id) != null) continue;
    await keys.deleteAll(id);
    await e.delete(recursive: true);
  }
}
