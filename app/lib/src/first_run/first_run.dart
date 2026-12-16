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

  /// A further storage's own login (4d-2): the login screen again, for its
  /// own TDLib client.
  extraLogin,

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

  /// A further storage's login was another Telegram account.
  otherAccount,
  network,
  other,
}

/// Minimum password length (requirements 8.4, no rules on its make-up).
const minPasswordLength = 12;

/// Writes the finished profile and opens it. [makeCurrent]: the first
/// storage of the wizard becomes the current profile; the others found
/// with it are only listed (4d-2).
typedef ProfileFinisher = Future<void> Function(
  ProfileRecord record,
  OpenedStorage storage, {
  required bool newStorage,
  bool makeCurrent,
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
    this.autoConfirmExtraLogin = false,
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
    // All found storages are checked (requirements 8.4, 4d-2).
    chosen = {
      for (final c in _channels)
        if (c.kind == StorageChannelKind.storage) c.chatId,
    };
  }

  /// The storages checked on the list: all by default. Each becomes a
  /// profile of its own with its own TDLib client (STAGE_03, 4d).
  Set<int> chosen = {};

  void toggle(FoundChannel c) {
    if (!chosen.remove(c.chatId)) chosen.add(c.chatId);
    notifyListeners();
  }

  /// The checked storages still to unlock; [target] is the first.
  List<FoundChannel> _queue = [];

  /// How many were checked, for «N из M» over the password.
  int queueTotal = 0;

  /// The place of [target] among the checked ones (1-based).
  int get queuePlace => queueTotal - _queue.length + 1;

  /// Storages connected, put off («Подключить позже») and those whose own
  /// Telegram login failed (put off too), for the final screen.
  final connected = <FoundChannel>[];
  final deferred = <FoundChannel>[];
  final failed = <FoundChannel>[];

  /// The wizard is being left: a further storage's work stops at its next
  /// step and removes what it made (review of 4d-2).
  bool _leaving = false;

  /// A further storage's work in flight; [abandon] waits for it.
  Future<void>? _extraWork;

  void _checkLeft() {
    if (_leaving) throw StateError('the wizard was left');
  }

  Future<T> _tracked<T>(Future<T> f) {
    _extraWork = f.then((_) {}, onError: (_) {});
    return f;
  }

  /// The login of a further storage's own TDLib client, while it runs.
  TelegramSession? _extra;
  String? _extraId;

  /// Profile ids made by this wizard (a new id is never one of them).
  final _madeIds = <String>{};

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
      FirstRunStage.extraLogin ||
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

  LoginStep? get loginStep => session?.step;

  /// The session the login screen works with: a further storage's own
  /// client while it logs in.
  TelegramSession? get session =>
      stage == FirstRunStage.extraLogin ? _extra : _session;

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
      final id = _newId();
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
        // Ended after a storage was written: the rest wait for later, the
        // wizard's session cannot open them (review of 4d-2).
        if (step is LoginEnded &&
            _written &&
            stage == FirstRunStage.unlock &&
            !busy) {
          deferred.addAll(_queue);
          _queue = [];
          _go(FirstRunStage.security);
          return;
        }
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

  String _newId() {
    String id;
    do {
      id = existing.newId(
        (n) => Uint8List.fromList([
          for (var i = 0; i < n; i++) _random.nextInt(256),
        ]),
      );
    } while (_madeIds.contains(id));
    _madeIds.add(id);
    return id;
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
  void connect(FoundChannel c) => _unlockAll([c]);

  /// «Подключить»: every checked storage, one password screen after
  /// another (4d-2).
  void connectChosen() {
    _unlockAll([
      for (final c in channels)
        if (c.kind == StorageChannelKind.storage && chosen.contains(c.chatId))
          c,
    ]);
  }

  void _unlockAll(List<FoundChannel> list) {
    if (list.isEmpty || busy) return;
    _queue = List.of(list);
    queueTotal = list.length;
    connected.clear();
    deferred.clear();
    failed.clear();
    createdHere = false;
    target = _queue.first;
    _go(FirstRunStage.unlock);
  }

  /// The next checked storage, or «Безопасность аккаунта» when all are
  /// done; nothing connected at all: the list again.
  void _nextStorage() {
    if (_queue.isNotEmpty) {
      target = _queue.first;
      _go(FirstRunStage.unlock);
    } else if (_written) {
      _go(FirstRunStage.security);
    } else {
      deferred.clear();
      queueTotal = 0;
      target = null;
      _go(FirstRunStage.storages);
    }
  }

  /// «Подключить позже»: this storage waits; the final screen says so and
  /// «Добавить профиль» connects it later.
  Future<void> later() async {
    if (busy) return;
    if (stage == FirstRunStage.extraLogin) {
      final t = _extraTarget;
      _extraOpened?.keys.dispose();
      _extraOpened = null;
      _extraTarget = null;
      busy = true;
      notifyListeners();
      await _dropExtra();
      busy = false;
      if (t != null) deferred.add(t);
      return _nextStorage();
    }
    if (stage != FirstRunStage.unlock) return;
    final t = target;
    if (t == null) return;
    _queue.remove(t);
    deferred.add(t);
    _nextStorage();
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
  Future<void> _hold(OpenedStorage s, int chatId, {String? name}) async {
    _openedName = name;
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
    // More storages checked: their passwords next (4d-2). A failed write is
    // retried when «Безопасность аккаунта» is left; the rest wait.
    if (ok && _queue.isNotEmpty) return _nextStorage();
    deferred.addAll(_queue);
    _queue = [];
    _go(FirstRunStage.security);
    if (!ok) {
      problem = FirstRunProblem.other;
      notifyListeners();
    }
  }

  /// The name of the storage being written (its channel's title).
  String? _openedName;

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
    _queue.remove(t);
    if (!_written) {
      connected.add(t);
      return _hold(opened, t.chatId, name: t.title);
    }
    // A further storage: a profile of its own with its own client.
    if (!autoConfirmExtraLogin) {
      return _tracked(_beginExtraLogin(opened, t));
    }
    busy = true;
    notifyListeners();
    final ok = await _tracked(_addExtraAuto(opened, t));
    if (_leaving) return;
    busy = false;
    (ok ? connected : failed).add(t);
    _nextStorage();
  }

  /// A further storage's own client: a new profile id, its folder (marked
  /// unfinished) and TDLib key, the client started. Null: it failed and
  /// nothing is left.
  Future<TelegramSession?> _startExtra() async {
    final id = _newId();
    _extraId = id;
    final sep = Platform.pathSeparator;
    try {
      final dir = '${_dir(id)}${sep}tdlib';
      await Directory(dir).create(recursive: true);
      await File('${_dir(id)}$sep$unfinishedMarker').writeAsString('');
      final key = await keys.tdlibKey(id, create: true);
      try {
        _extra = await telegram.start(dir, key);
      } finally {
        key.fillRange(0, key.length, 0);
      }
      _checkLeft();
      return _extra;
    } on Object {
      await _dropExtra();
      return null;
    }
  }

  /// The further storage's client is logged in: it is closed (the profile
  /// opens its own client in this folder when switched to), then keys and
  /// the record are written like the first's, without making it current.
  Future<void> _writeExtra(
    TelegramSession extra,
    OpenedStorage s,
    FoundChannel t,
  ) async {
    final id = _extraId!;
    final sep = Platform.pathSeparator;
    await _extraSteps?.cancel();
    _extraSteps = null;
    // The client stays open until the profile is listed: a failure before
    // logs it out ([_dropExtra]), no session is left without data (review
    // of 4d-2).
    _checkLeft();
    await keys.saveMasters(id, s.keys, strict: false);
    await keys.databaseKey(id, create: true);
    _checkLeft();
    await finish(
      ProfileRecord(
        id: id,
        name: t.title,
        chatId: t.chatId,
        storageId: s.storageId,
        deviceId: crypto.randomBytes(16),
        userId: _userId ?? 0,
        testDc: _session?.testDc ?? extra.testDc,
      ),
      s,
      newStorage: false,
      makeCurrent: false,
    );
    _extraId = null;
    _extra = null;
    try {
      await extra.close();
    } on Object {
      // Listed: the profile opens the folder itself later.
    }
    try {
      await File('${_dir(id)}$sep$unfinishedMarker').delete();
    } on FileSystemException {
      // Gone already.
    }
  }

  /// By default (notes, question 10) a further storage logs in by itself:
  /// the login screen again, for this storage's own client (a QR code or
  /// the number), with «Подключить позже».
  Future<void> _beginExtraLogin(OpenedStorage s, FoundChannel t) async {
    _go(FirstRunStage.working);
    final extra = await _startExtra();
    if (extra == null || _leaving) {
      s.keys.dispose();
      if (_leaving) return;
      failed.add(t);
      return _nextStorage();
    }
    _extraOpened = s;
    _extraTarget = t;
    loginMethod = null;
    changingPhone = false;
    _extraSteps = extra.steps.listen((step) {
      if (step is! LoginPhone) changingPhone = false;
      if (step is LoginReady) {
        unawaited(_tracked(_extraLoggedIn(extra, step)));
        return;
      }
      notifyListeners();
    });
    _go(FirstRunStage.extraLogin);
  }

  /// The storage being logged in for ([FirstRunStage.extraLogin]).
  FoundChannel? get extraTarget => _extraTarget;
  FoundChannel? _extraTarget;
  OpenedStorage? _extraOpened;
  StreamSubscription<LoginStep>? _extraSteps;

  /// The further login is done. Another account: refused, nothing kept.
  Future<void> _extraLoggedIn(TelegramSession extra, LoginReady r) async {
    if (_extra != extra) return;
    final s = _extraOpened!;
    final t = _extraTarget!;
    _extraOpened = null;
    _extraTarget = null;
    busy = true;
    _go(FirstRunStage.working);
    var ok = false;
    try {
      if (r.userId == _userId) {
        await _writeExtra(extra, s, t);
        ok = true;
      } else {
        problem = FirstRunProblem.otherAccount;
      }
    } on Object {
      // Put off below.
    } finally {
      s.keys.dispose();
    }
    if (!ok) await _dropExtra();
    busy = false;
    if (_leaving) return;
    final p = problem;
    (ok ? connected : failed).add(t);
    _nextStorage();
    if (p != null) {
      problem = p;
      notifyListeners();
    }
  }

  /// The further storage's login starts again («Начать заново»).
  Future<void> _restartExtra() async {
    final s = _extraOpened;
    final t = _extraTarget;
    if (s == null || t == null) return;
    _extraOpened = null;
    _extraTarget = null;
    await _dropExtra();
    await _beginExtraLogin(s, t);
  }

  /// Off by default: a further storage's client logged in by a QR link
  /// the wizard's session confirms by itself (no second login). Confirming
  /// a login in code is what phishing does with sessions: on only after
  /// the user's decision (notes, question 10).
  final bool autoConfirmExtraLogin;

  /// [autoConfirmExtraLogin]: the client is logged in by a QR link the
  /// wizard's session confirms. Any failure removes what was made: the
  /// storage is put off and connected later with «Добавить профиль».
  Future<bool> _addExtraAuto(OpenedStorage s, FoundChannel t) async {
    final session = _session;
    try {
      if (session == null) return false;
      final extra = await _startExtra();
      if (extra == null) return false;
      await _loginExtra(session, extra);
      await _writeExtra(extra, s, t);
      return true;
    } on Object {
      await _dropExtra();
      return false;
    } finally {
      s.keys.dispose();
    }
  }

  /// Removes a further storage's unfinished login: its session logs out,
  /// its folder and keys go.
  Future<void> _dropExtra() async {
    final extra = _extra;
    final id = _extraId;
    _extra = null;
    _extraId = null;
    await _extraSteps?.cancel();
    _extraSteps = null;
    if (extra != null) {
      try {
        // Always logged out: a half-done login (a confirmed QR waiting for
        // the cloud password) must not stay in the account (review).
        await extra.close(logOut: true);
      } on Object {
        // Closing anyway.
      }
    }
    if (id != null) {
      try {
        await keys.deleteAll(id);
        final d = Directory(_dir(id));
        if (d.existsSync()) await d.delete(recursive: true);
      } on Object {
        // An orphan left: cleanupOrphans removes it (it is marked).
      }
    }
  }

  /// How long a further automatic login may take in all.
  static const extraLoginStep = Duration(seconds: 60);

  /// [extra] asks for a QR login, [session] (logged in already) confirms
  /// the link: the same account, no code. Anything else throws.
  Future<void> _loginExtra(
    TelegramSession session,
    TelegramSession extra,
  ) async {
    // One limit for the whole login; an end on the way fails at once
    // (review of 4d-2).
    final deadline = DateTime.now().add(extraLoginStep);
    bool ended(LoginStep s) =>
        s is LoginClosed ||
        s is LoginRefused ||
        s is LoginEnded ||
        s is LoginPassword ||
        s is LoginNeedsOfficialApp ||
        s is LoginCheckFailed;
    Future<LoginStep> until(bool Function(LoginStep) ok) async {
      final got = Completer<LoginStep>();
      void see(LoginStep s) {
        if (got.isCompleted) return;
        if (ok(s)) {
          got.complete(s);
        } else if (ended(s)) {
          got.completeError(StateError('the further login ended in $s'));
        }
      }

      final sub = extra.steps.listen(see);
      try {
        see(extra.step);
        return await got.future.timeout(deadline.difference(DateTime.now()));
      } finally {
        await sub.cancel();
      }
    }

    await until((s) => s is LoginPhone);
    await extra.requestQr();
    final qr = await until((s) => s is LoginQr) as LoginQr;
    await session.confirmQr(qr.link);
    final done = await until(
      (s) => s is! LoginQr && s is! LoginPhone && s is! LoginStarting,
    );
    if (done is! LoginReady || done.userId != _userId) {
      throw StateError('the further login ended in $done');
    }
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
        name: _openedName ?? 'Mnemos',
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
      case FirstRunStage.extraLogin:
        if (changingPhone) {
          changePhone(on: false);
          return WizardBack.stepped;
        }
        if (loginMethod != null && loginStep is LoginPhone) {
          chooseLogin(null);
          return WizardBack.stepped;
        }
        // Back from the further login: this storage waits.
        unawaited(later());
      case FirstRunStage.unlock:
        // A storage of this run is written already: the others are put off
        // with «Подключить позже», not by going back (4d-2).
        if (_written) return WizardBack.ignored;
        _queue = [];
        queueTotal = 0;
        deferred.clear();
        _go(FirstRunStage.storages);
      case FirstRunStage.password:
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
    if (stage == FirstRunStage.extraLogin) return _restartExtra();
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
    _leaving = true;
    try {
      await _extraWork;
    } finally {
      _extraWork = null;
    }
    _extraOpened?.keys.dispose();
    _extraOpened = null;
    _extraTarget = null;
    await _dropExtra();
    _leaving = false;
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
    chosen = {};
    _queue = [];
    queueTotal = 0;
    connected.clear();
    deferred.clear();
    failed.clear();
    _openedName = null;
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
    unawaited(_extraSteps?.cancel());
    _extraOpened?.keys.dispose();
    _extraOpened = null;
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
