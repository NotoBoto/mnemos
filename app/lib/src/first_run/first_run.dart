/// The first-run wizard's state (requirements 8.4; docs/ARCHITECTURE.md,
/// section 10, «Первый запуск»). Lives in memory only; the password and the
/// recovery key are wiped when the wizard ends.
library;

import 'dart:async';
import 'dart:convert';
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

  /// «Защитите приложение»: a PIN or app password, or skip.
  protect,
  done,
}

/// What the system «Назад» did in the wizard.
enum WizardBack {
  /// Nothing behind: the system takes it (the app closes).
  exitApp,

  /// Leaving undoes the login: the screen asks first.
  confirmLeave,

  /// Went one step back.
  stepped,

  /// Nothing happens: a write runs, or the storage is ready already.
  ignored,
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

  /// A channel this wizard created whose storage is not finished yet: a
  /// retry uses it instead of making another one.
  int? _createdChat;
  bool _disposed = false;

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

  /// Marks a profile folder as an unfinished first run: only such folders
  /// are removed by [cleanupOrphans] (a lost `profiles.json` must not
  /// wipe real profiles).
  static const unfinishedMarker = 'first-run.unfinished';

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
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
    } on Object {
      // Anything else (a TDLib error, a key store failure): the step
      // stays and says so; nothing is left hanging.
      problem = FirstRunProblem.other;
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
      await File('${_dir(id)}$sep$unfinishedMarker').writeAsString('');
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
  Future<void> useChannel(FoundChannel c) async {
    if (c.check.holdsWrites) {
      problem = FirstRunProblem.channelUnfit;
      notifyListeners();
      return;
    }
    target = c;
    // After «cannot create»: the key is already shown and checked.
    if (_draft != null && restricted) return _create();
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
  Future<void> setPassword(Uint8List password) async {
    if (busy) return;
    final long =
        utf8.decode(password, allowMalformed: true).runes.length >=
        minPasswordLength;
    if (!long) {
      password.fillRange(0, password.length, 0);
      return;
    }
    // Argon2id takes a while: the spinner first.
    busy = true;
    notifyListeners();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    _dropDraft();
    try {
      _draft = prepareStorage(
        crypto: crypto,
        password: password,
        keysService: keysService,
      );
    } finally {
      password.fillRange(0, password.length, 0);
      busy = false;
    }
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
    await _create();
  }

  Future<void> _create() async {
    if (stage == FirstRunStage.working) return;
    final back = stage;
    _go(FirstRunStage.working);
    final opened = await _run(() async {
      final t = target;
      int chatId;
      if (t == null && _createdChat != null) {
        chatId = _createdChat!;
      } else if (t == null) {
        try {
          chatId = await _session!.createChannel();
          _createdChat = chatId;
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
          reuseNotice:
              t?.kind == StorageChannelKind.unfinished ||
              chatId == _createdChat,
        );
        return (s, chatId);
      } on StateError {
        stage = FirstRunStage.storages;
        problem = FirstRunProblem.channelNotEmpty;
        return null;
      }
    });
    if (opened == null) {
      if (stage == FirstRunStage.working) stage = back;
      notifyListeners();
      return;
    }
    await _finish(opened.$1, opened.$2, newStorage: true, back: back);
  }

  /// Opens an existing storage with the password or the 24 words.
  Future<void> unlock({Uint8List? password, List<String>? words}) async {
    if (busy || stage == FirstRunStage.working) return;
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
    _go(FirstRunStage.working);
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
    if (opened == null) {
      stage = FirstRunStage.unlock;
      notifyListeners();
      return;
    }
    await _finish(
      opened,
      t.chatId,
      newStorage: false,
      back: FirstRunStage.unlock,
    );
  }

  /// ARCHITECTURE.md 10: keys to the system store first, `profiles.json`
  /// last; a crash before that leaves an orphan [cleanupOrphans] removes.
  /// The profile is opened by the app afterwards (the start-up path).
  Future<void> _finish(
    OpenedStorage s,
    int chatId, {
    required bool newStorage,
    required FirstRunStage back,
  }) async {
    final id = _profileId!;
    final session = _session!;
    busy = true;
    notifyListeners();
    try {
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
      _steps = null;
      await session.close();
      _session = null;
      await finish(record, s, newStorage: newStorage);
    } on Object {
      // Not listed: the profile does not exist yet. A closed session
      // cannot go on; [abandon] cleans up.
      busy = false;
      stage = back;
      problem = FirstRunProblem.other;
      notifyListeners();
      s.keys.dispose();
      return;
    }
    busy = false;
    _profileId = null;
    _createdChat = null;
    _dropDraft(keepRing: true);
    s.keys.dispose();
    try {
      await File('${_dir(id)}${Platform.pathSeparator}$unfinishedMarker')
          .delete();
    } on FileSystemException {
      // Gone already.
    }
    _go(askBackup ? FirstRunStage.backup : FirstRunStage.mirror);
  }

  /// Wipes the prepared keys. [keepRing]: the ring became the opened
  /// storage's and is wiped with it.
  void _dropDraft({bool keepRing = false}) {
    final d = _draft;
    _draft = null;
    if (d == null) return;
    d.recoveryKey.dispose();
    if (!keepRing) d.keyRing.dispose();
  }

  void toMirror() => _go(FirstRunStage.mirror);
  void toProtect() => _go(FirstRunStage.protect);
  void done() => _go(FirstRunStage.done);

  /// The system «Назад»: one step back. While the profile or the channel
  /// is being written (busy, «Работаю…») it does nothing, like the hidden
  /// «Прервать» button; once the storage is ready there is no way back.
  WizardBack back() {
    if (busy) return WizardBack.ignored;
    switch (stage) {
      case FirstRunStage.welcome:
        return WizardBack.exitApp;
      case FirstRunStage.login:
      case FirstRunStage.security:
        return WizardBack.confirmLeave;
      case FirstRunStage.storages:
        // After «cannot create» the key is made already: only leaving.
        if (_draft != null) return WizardBack.confirmLeave;
        _go(FirstRunStage.security);
      case FirstRunStage.password:
      case FirstRunStage.unlock:
        _go(FirstRunStage.storages);
      case FirstRunStage.recoveryKey:
        // The key was shown once: going back means a new one.
        _dropDraft();
        checkWords = const [];
        _go(FirstRunStage.password);
      case FirstRunStage.verifyKey:
        _go(FirstRunStage.recoveryKey);
      case FirstRunStage.mirror:
        if (!askBackup) return WizardBack.ignored;
        _go(FirstRunStage.backup);
      case FirstRunStage.protect:
        _go(FirstRunStage.mirror);
      case FirstRunStage.working:
      case FirstRunStage.backup:
      case FirstRunStage.done:
        return WizardBack.ignored;
    }
    return WizardBack.stepped;
  }

  /// The wizard is left before the end: the session is logged out and
  /// everything of the unfinished profile removed.
  Future<void> abandon() async {
    final s = _session;
    final id = _profileId;
    await _steps?.cancel();
    _session = null;
    if (s != null) await s.close(logOut: s.step is LoginReady);
    _dropDraft();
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
    _disposed = true;
    unawaited(_steps?.cancel());
    _dropDraft();
    super.dispose();
  }
}

/// Removes what an interrupted first run left: profile folders marked
/// [FirstRun.unfinishedMarker] (and their keys) that `profiles.json` does
/// not list. Unmarked folders are never touched.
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
    final marker = File(
      '${e.path}${Platform.pathSeparator}${FirstRun.unfinishedMarker}',
    );
    if (!marker.existsSync()) continue;
    await keys.deleteAll(id);
    await e.delete(recursive: true);
  }
}
