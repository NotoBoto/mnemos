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

/// The steps in the order of the four phases (requirements 8.4, designer's
/// review of package 1): «Знакомство», «Вход в Telegram», «Хранилище»,
/// «Настройка · можно пропустить», then the final screen.
enum FirstRunStage {
  welcome,
  login,

  /// «Вход выполнен»: a check mark for a moment, then on by itself.
  signedIn,
  storages,
  password,
  recoveryKey,
  verifyKey,
  unlock,
  working,

  /// «Безопасность аккаунта»: the first step of «Настройка»; the storage
  /// exists already, the profile is written when it is left.
  security,

  /// «Защитите приложение»: a PIN or app password, or skip.
  protect,
  backup,
  mirror,

  /// «Хранилище готово»: what is done and what is left for later.
  ready,
  done,
}

/// The four phases of the wizard.
enum WizardPhase { intro, login, storage, setup }

/// Where the wizard is: the phase and, inside it, the step of [of] (0: the
/// phase has no numbered steps).
typedef WizardPlace = ({WizardPhase phase, int step, int of});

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

/// How to log in (8.4): the cards of the first login screen.
enum LoginMethod { phone, qr }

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
    this.desktop = false,
    this.signedInPause = const Duration(milliseconds: 1200),
    Random? random,
  }) : _random = random ?? Random.secure();

  /// How long «Вход выполнен» stays (designer: 1–1.5 s).
  final Duration signedInPause;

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

  /// On a PC the QR code is the first way to log in, on a phone the number
  /// (package 1 review, item 1).
  final bool desktop;

  /// The login methods in their order on this device.
  List<LoginMethod> get loginMethods => desktop
      ? const [LoginMethod.qr, LoginMethod.phone]
      : const [LoginMethod.phone, LoginMethod.qr];

  /// The card picked on the first login screen; null: the cards.
  LoginMethod? loginMethod;

  /// The number is typed again over the code step («Изменить») or after
  /// «Аккаунта нет» («Другой номер»).
  bool changingPhone = false;

  void chooseLogin(LoginMethod? m) {
    loginMethod = m;
    changingPhone = false;
    notifyListeners();
  }

  void changePhone({bool on = true}) {
    changingPhone = on;
    notifyListeners();
  }

  final Random _random;

  FirstRunStage stage = FirstRunStage.welcome;
  FirstRunProblem? problem;
  bool busy = false;

  TelegramSession? _session;
  StreamSubscription<LoginStep>? _steps;
  String? _profileId;
  AccountSecurity? security;
  List<FoundChannel> get channels => _channels;
  set channels(List<FoundChannel> found) {
    // A storage this device already has (same account, same channel) is
    // not offered again: it is a profile already (4d).
    _channels = [
      for (final c in found)
        if (!_onDevice(c)) c,
    ];
    alreadyHere = found.length - _channels.length;
  }

  List<FoundChannel> _channels = const [];

  /// Storages of this account found but already on this device.
  int alreadyHere = 0;

  /// The account the wizard logged in with (from [LoginReady]).
  int? _userId;

  bool _onDevice(FoundChannel c) {
    final user = _userId;
    final testDc = _session?.testDc;
    return existing.profiles.any(
      (p) =>
          p.chatId == c.chatId &&
          p.testDc == testDc &&
          // An unknown account (an old record) counts as this one: never
          // two profiles on one channel by mistake (review of 4d-1).
          (p.userId == 0 || p.userId == user),
    );
  }

  /// Profiles exist already: the wizard adds one (4d). Leaving it returns
  /// to the app; the new profile becomes the current one.
  bool get adding => existing.profiles.isNotEmpty;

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

  /// The storage made or opened, waiting for «Безопасность аккаунта» to be
  /// left before the profile is written (the wizard's session is still
  /// needed there).
  OpenedStorage? _opened;
  int? _openedChat;

  /// The storage was created here (not connected).
  bool createdHere = true;

  /// What the «Настройка» steps chose, for the final screen.
  bool? backupOn;
  bool? mirrorOn;
  bool? lockOn;

  /// Where the wizard is, for the header.
  WizardPlace get place {
    final setupSteps = askBackup ? 4 : 3;
    return switch (stage) {
      FirstRunStage.welcome => (phase: WizardPhase.intro, step: 0, of: 0),
      FirstRunStage.login ||
      FirstRunStage.signedIn => (phase: WizardPhase.login, step: 0, of: 0),
      // The list comes before the choice: no step number yet (review).
      FirstRunStage.storages => (phase: WizardPhase.storage, step: 0, of: 0),
      FirstRunStage.password => (phase: WizardPhase.storage, step: 1, of: 4),
      FirstRunStage.recoveryKey => (phase: WizardPhase.storage, step: 2, of: 4),
      FirstRunStage.verifyKey => (phase: WizardPhase.storage, step: 3, of: 4),
      FirstRunStage.unlock => (phase: WizardPhase.storage, step: 2, of: 2),
      FirstRunStage.working => (
        phase: WizardPhase.storage,
        step: createdHere ? 4 : 2,
        of: createdHere ? 4 : 2,
      ),
      FirstRunStage.security => (
        phase: WizardPhase.setup,
        step: 1,
        of: setupSteps,
      ),
      FirstRunStage.protect => (
        phase: WizardPhase.setup,
        step: 2,
        of: setupSteps,
      ),
      FirstRunStage.backup => (phase: WizardPhase.setup, step: 3, of: 4),
      FirstRunStage.mirror => (
        phase: WizardPhase.setup,
        step: setupSteps,
        of: setupSteps,
      ),
      FirstRunStage.ready ||
      FirstRunStage.done => (phase: WizardPhase.setup, step: 0, of: 0),
    };
  }

  /// A channel was made here but its storage is not finished: leaving
  /// says it stays in Telegram (designer's package check).
  bool get leavesChannel => _createdChat != null;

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
      // Ended in Telegram while a request ran: the login screen now
      // (review of D4), not a retry on a dead session.
      if (_ended && !_written) {
        stage = FirstRunStage.login;
        problem = null;
      }
      notifyListeners();
    }
    return null;
  }

  /// The session was ended in Telegram ([LoginEnded]).
  bool _ended = false;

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
          _userId = step.userId;
          unawaited(_afterLogin());
        }
        // A step answered: the number is not being changed any more.
        if (step is! LoginPhone) changingPhone = false;
        // Ended in Telegram before the profile exists: the login screen
        // says so and starts over (8.4).
        if (step is LoginEnded && !_written) {
          _ended = true;
          // A running request ends first ([_run]).
          if (!busy) {
            _go(FirstRunStage.login);
            return;
          }
        }
        notifyListeners();
      });
      _go(FirstRunStage.login);
    });
  }

  /// «Вход выполнен» for a moment, then the storages of the account: none
  /// found — a new one at once.
  Future<void> _afterLogin() async {
    final session = _session;
    _go(FirstRunStage.signedIn);
    await Future<void>.delayed(signedInPause);
    // Left meanwhile («Прервать»): nothing more (review).
    bool gone() => _session != session || session == null;
    if (gone() || stage != FirstRunStage.signedIn) return;
    await _run(() async {
      try {
        security = await session!.security();
      } on Object {
        // Asked again when the storage is there.
      }
      final found = await session!.findChannels();
      if (gone()) return;
      channels = found;
      // Nothing at all: a new storage at once. Only storages already on
      // this device: the list says so (review of 4d-1).
      if (channels.isEmpty && alreadyHere == 0) {
        _listSkipped = true;
        createNew();
      } else {
        _go(FirstRunStage.storages);
      }
    });
    // A failed search: the list with «Обновить список».
    if (!gone() && stage == FirstRunStage.signedIn) {
      stage = FirstRunStage.storages;
      notifyListeners();
    }
  }

  /// The longest TTL was asked for: if Telegram kept less (365 when it
  /// refuses 730), the offer is not shown again.
  bool get ttlLengthened => _ttlLengthened;
  bool _ttlLengthened = false;

  /// Sets the longest account TTL (only on the user's tap, rule 23).
  Future<void> lengthenTtl() async {
    await _run(() async {
      final days = await _session!.lengthenTtl(current: security?.ttlDays ?? 0);
      _ttlLengthened = true;
      security = AccountSecurity(
        ttlDays: days,
        hasPassword: security?.hasPassword ?? false,
      );
    });
  }

  /// Nothing was found after the login: the list was not shown.
  bool _listSkipped = false;

  /// The storages of the account again («Обновить список»).
  Future<void> findStorages() async {
    await _run(() async {
      _listSkipped = false;
      channels = await _session!.findChannels();
      _go(FirstRunStage.storages);
    });
  }

  /// A new storage in a new channel.
  void createNew() {
    target = null;
    createdHere = true;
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
    createdHere = false;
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
    await _hold(opened.$1, opened.$2);
  }

  /// The storage is there: the profile is written at once (keys, then
  /// `profiles.json`; a killed app opens it at the next start), the
  /// wizard's session stays open for «Безопасность аккаунта» (review).
  Future<void> _hold(OpenedStorage s, int chatId) async {
    _opened = s;
    _openedChat = chatId;
    // The recovery key is not needed any more (review).
    _dropDraft(keepRing: true);
    if (security == null) {
      try {
        security = await _session?.security();
      } on Object {
        // The step shows what it has.
      }
    }
    final ok = await _persist();
    _go(FirstRunStage.security);
    if (!ok) {
      problem = FirstRunProblem.other;
      notifyListeners();
    }
  }

  /// The profile is in `profiles.json`: the storage is this device's.
  bool get profileWritten => _written;
  bool _written = false;

  /// «Безопасность аккаунта» left: the wizard's session is closed (the
  /// profile opens its own client), then the rest of «Настройка».
  Future<void> afterSecurity() => _leaveSecurity(FirstRunStage.protect);

  /// «Закончить позже»: what is skipped stays for the settings; the final
  /// screen next.
  Future<void> finishLater() async {
    if (stage == FirstRunStage.security) {
      return _leaveSecurity(FirstRunStage.ready);
    }
    _go(FirstRunStage.ready);
  }

  Future<void> _leaveSecurity(FirstRunStage next) async {
    if (busy) return;
    if (!_written && !await _persist()) {
      problem = FirstRunProblem.other;
      notifyListeners();
      return;
    }
    await _closeSession();
    _go(next);
  }

  Future<void> _closeSession() async {
    await _steps?.cancel();
    _steps = null;
    final session = _session;
    _session = null;
    try {
      await session?.close();
    } on Object {
      // The profile's own client takes over the folder anyway.
    }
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
    await _hold(opened, t.chatId);
  }

  /// ARCHITECTURE.md 10: keys to the system store first, `profiles.json`
  /// last; a crash before that leaves an orphan [cleanupOrphans] removes.
  /// The profile is opened by the app when the wizard is left (the
  /// start-up path); the wizard's session is closed before that.
  Future<bool> _persist() async {
    final s = _opened;
    final session = _session;
    final id = _profileId;
    if (s == null || session == null || id == null) return false;
    busy = true;
    notifyListeners();
    try {
      await keys.saveMasters(id, s.keys, strict: false);
      await keys.databaseKey(id, create: true);
      final record = ProfileRecord(
        id: id,
        name: 'Mnemos',
        chatId: _openedChat!,
        storageId: s.storageId,
        deviceId: crypto.randomBytes(16),
        userId: session.userId,
        testDc: session.testDc,
      );
      await finish(record, s, newStorage: createdHere);
    } on Object {
      // Not listed: the profile does not exist yet; a retry writes it.
      busy = false;
      notifyListeners();
      return false;
    }
    busy = false;
    _written = true;
    _profileId = null;
    _createdChat = null;
    _opened = null;
    _openedChat = null;
    s.keys.dispose();
    try {
      await File('${_dir(id)}${Platform.pathSeparator}$unfinishedMarker')
          .delete();
    } on FileSystemException {
      // Gone already.
    }
    notifyListeners();
    return true;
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

  /// «Защитите приложение» left ([on]: a lock was set).
  void afterProtect({required bool on}) {
    lockOn = on;
    _go(askBackup ? FirstRunStage.backup : FirstRunStage.mirror);
  }

  void afterBackup({required bool on}) {
    backupOn = on;
    _go(FirstRunStage.mirror);
  }

  void afterMirror({required bool on}) {
    mirrorOn = on;
    _go(FirstRunStage.ready);
  }

  /// «Открыть Mnemos» on the final screen.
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
        // The number again, or the cards again: one step inside the login.
        if (changingPhone) {
          changePhone(on: false);
          return WizardBack.stepped;
        }
        if (loginMethod == LoginMethod.phone && loginStep is LoginPhone) {
          chooseLogin(null);
          return WizardBack.stepped;
        }
        return WizardBack.confirmLeave;
      case FirstRunStage.signedIn:
      case FirstRunStage.storages:
        return WizardBack.confirmLeave;
      case FirstRunStage.password:
      case FirstRunStage.unlock:
        // Nothing found: the password was the first step after the login.
        if (_listSkipped) return WizardBack.confirmLeave;
        _go(FirstRunStage.storages);
      case FirstRunStage.recoveryKey:
        // The key was shown once: going back means a new one.
        _dropDraft();
        checkWords = const [];
        _go(FirstRunStage.password);
      case FirstRunStage.verifyKey:
        _go(FirstRunStage.recoveryKey);
      case FirstRunStage.mirror:
        _go(askBackup ? FirstRunStage.backup : FirstRunStage.protect);
      case FirstRunStage.backup:
        _go(FirstRunStage.protect);
      case FirstRunStage.working:
      case FirstRunStage.security:
      case FirstRunStage.protect:
      case FirstRunStage.ready:
      case FirstRunStage.done:
        return WizardBack.ignored;
    }
    return WizardBack.stepped;
  }

  /// The wizard is left before the end: the session is logged out and
  /// everything of the unfinished profile removed.
  /// «Начать заново» on the login screen: a new session from the start.
  Future<void> restart() async {
    // Closing TDLib takes seconds: a second tap is not a second session
    // (review of D4).
    if (_restarting) return;
    _restarting = true;
    busy = true;
    notifyListeners();
    try {
      await abandon();
      busy = false;
      await begin();
    } finally {
      _restarting = false;
      busy = false;
      notifyListeners();
    }
  }

  bool _restarting = false;

  Future<void> abandon() async {
    // A written profile is the user's storage: never logged out or removed
    // here; only the wizard's session is closed.
    if (_written) {
      await _closeSession();
      return;
    }
    final s = _session;
    final id = _profileId;
    await _steps?.cancel();
    _session = null;
    if (s != null) await s.close(logOut: s.step is LoginReady);
    _dropDraft();
    _opened?.keys.dispose();
    _opened = null;
    _openedChat = null;
    _createdChat = null;
    createdHere = true;
    restricted = false;
    _listSkipped = false;
    target = null;
    channels = const [];
    security = null;
    _ttlLengthened = false;
    checkWords = const [];
    alreadyHere = 0;
    _userId = null;
    loginMethod = null;
    changingPhone = false;
    _ended = false;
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
    _opened?.keys.dispose();
    _opened = null;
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
