/// The first run's state (requirements 1.1, 4.1, 8.4; owner's decisions of
/// 17.12.2026, «В1»: only the Telegram login, then the app). Lives in memory
/// only; the keys it prepares are wiped when it ends.
///
/// After the login the account's storages are looked for: none — a new one
/// is made without a password and without a question (CRYPTO-4.1-f,
/// CRYPTO-4.2-e); one with a password — its password; one without — the
/// second-device screen; a search that did not finish — «Повторить», never
/// a new storage (finding В6).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

import '../core/profile_keys.dart';
import '../core/profiles.dart';
import 'telegram_session.dart';

enum FirstRunStage {
  welcome,
  login,

  /// «Вход выполнен»: a check mark for a moment, then on by itself.
  signedIn,

  /// Several storages, or only ones this device has already, or the
  /// «cannot create a channel» branch.
  storages,

  /// «Не удалось проверить, есть ли у аккаунта хранилище · Повторить»:
  /// nothing is created (finding В6).
  searchFailed,

  /// A storage without a password made on another device: «Откройте
  /// Mnemos на первом устройстве и нажмите «Защитить»» (requirements 4.1).
  secondDevice,

  /// «Первого устройства больше нет»: what it means, then «Начать заново».
  firstDeviceGone,

  /// «Начать заново»: the consequences, the word typed, the old storage
  /// deleted, a new one made.
  startOver,
  unlock,

  /// «Готовим хранилище…» or opening one: «Назад» does nothing.
  working,

  /// A further storage's own login (4d-2): the login screen again, for its
  /// own TDLib client.
  extraLogin,

  /// The profile is written: the app opens.
  done,
}

/// The phases of the header.
enum WizardPhase { intro, login, storage }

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

  /// «Проверить снова»: the storage still has no password.
  stillNoPassword,

  /// «Начать заново»: the channel could not be deleted; nothing changed.
  notDeleted,

  /// A further storage's login was another Telegram account.
  otherAccount,

  /// Telegram asks to wait (FLOOD_WAIT) before the next request: until
  /// [FirstRun.waitUntil], not «no network» (stage 3 review, minor 3).
  wait,
  network,
  other,
}

/// Minimum storage password length (requirements 4).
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

/// What the search after the login leads to.
enum _Route { none, create, unlock }

/// What the login screen ([LoginForm]) works with: the wizard, or a new
/// login of a profile whose session ended (`Relogin`, requirements 8.4).
/// Notifies on every step of [session].
abstract interface class LoginFlow implements Listenable {
  /// The session being logged in; null while it starts.
  TelegramSession? get session;

  /// The login methods in their order on this device.
  List<LoginMethod> get loginMethods;

  /// The card picked on the first login screen; null: the cards.
  LoginMethod? get loginMethod;

  /// The number is typed again over the code step («Изменить») or after
  /// «Аккаунта нет» («Другой номер»).
  bool get changingPhone;

  /// A request runs: the buttons wait.
  bool get busy;
  void chooseLogin(LoginMethod? m);
  void changePhone({bool on = true});

  /// «Начать заново»: the session ends and a new login starts.
  Future<void> restart();
}

final class FirstRun extends ChangeNotifier implements LoginFlow {
  FirstRun({
    required this.telegram,
    required this.keys,
    required this.crypto,
    required this.supportDir,
    required this.existing,
    required this.finish,
    this.keysService,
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

  /// On a PC the QR code is the first way to log in, on a phone the number
  /// (package 1 review, item 1).
  final bool desktop;

  /// The login methods in their order on this device.
  @override
  List<LoginMethod> get loginMethods => desktop
      ? const [LoginMethod.qr, LoginMethod.phone]
      : const [LoginMethod.phone, LoginMethod.qr];

  /// The card picked on the first login screen; null: the cards.
  @override
  LoginMethod? loginMethod;

  /// The number is typed again over the code step («Изменить») or after
  /// «Аккаунта нет» («Другой номер»).
  @override
  bool changingPhone = false;

  @override
  void chooseLogin(LoginMethod? m) {
    loginMethod = m;
    changingPhone = false;
    notifyListeners();
  }

  @override
  void changePhone({bool on = true}) {
    changingPhone = on;
    notifyListeners();
  }

  final Random _random;

  FirstRunStage stage = FirstRunStage.welcome;
  FirstRunProblem? problem;

  /// [FirstRunProblem.wait]: when Telegram takes requests again; null when
  /// it did not say.
  DateTime? waitUntil;
  @override
  bool busy = false;

  TelegramSession? _session;
  StreamSubscription<LoginStep>? _steps;
  String? _profileId;
  List<FoundChannel> get channels => _channels;
  set channels(List<FoundChannel> found) {
    // A storage this device already has (same account, same channel) is
    // not offered again: it is a profile already (4d).
    _channels = [
      for (final c in found)
        if (!_onDevice(c)) c,
    ];
    alreadyHere = found.length - _channels.length;
    _choose();
  }

  /// All found storages with a password are checked (8.4, 4d-2); one
  /// without a password cannot be (requirements 8.4, «Новое устройство»).
  void _choose() {
    chosen = {
      for (final c in _channels)
        if (c.kind == StorageChannelKind.storage && !passwordUnset(c)) c.chatId,
    };
  }

  /// What the `keys.bin` copies of each found storage say (CRYPTO-4.3-g),
  /// read without opening anything.
  final passwordStates = <int, StoragePasswordState>{};

  /// The storage has no password yet: only its first device opens it.
  bool passwordUnset(FoundChannel c) =>
      passwordStates[c.chatId] == StoragePasswordState.unset;

  /// The storages checked on the list: all with a password by default.
  /// Each becomes a profile of its own with its own TDLib client.
  Set<int> chosen = {};

  void toggle(FoundChannel c) {
    if (passwordUnset(c)) return;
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
  /// Telegram login failed (put off too).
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

  /// [_userId], kept from [LoginReady]: the session's own step may have
  /// moved on (a session ended while the storage was made must still be
  /// saved; stage 3 review, minor of «Мастер и профили»).
  int _accountId(TelegramSession session) => _userId ?? session.userId;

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

  /// The channel the storage goes into, comes from, or is asked about on
  /// the second-device screens; null: a new channel.
  FoundChannel? target;

  /// Telegram refused to create a channel: only picking one is offered.
  bool restricted = false;

  /// The list of storages was shown: «Назад» from a storage goes there.
  bool _listShown = false;

  NewStorage? _draft;

  /// A channel this wizard created whose storage is not finished yet: a
  /// retry uses it instead of making another one.
  int? _createdChat;
  bool _disposed = false;

  /// The storage made or opened, until its profile is written.
  OpenedStorage? _opened;
  int? _openedChat;

  /// The storage was created here (not connected).
  bool createdHere = true;

  /// «Начать заново» kept a channel the account does not own: the screen
  /// says how to delete it in Telegram.
  FoundChannel? keptChannel;

  /// The channel of «Начать заново» holds messages of the user: it stays,
  /// only the messages of Mnemos go, and the screen says so (owner's
  /// decision 5б of 18.12.2026). Read when that screen opens.
  bool startOverKeepsChannel = false;

  /// Where the wizard is, for the header.
  WizardPlace get place => switch (stage) {
    FirstRunStage.welcome => (phase: WizardPhase.intro, step: 0, of: 0),
    FirstRunStage.login ||
    FirstRunStage.extraLogin ||
    FirstRunStage.signedIn => (phase: WizardPhase.login, step: 0, of: 0),
    _ => (phase: WizardPhase.storage, step: 0, of: 0),
  };

  /// A channel was made here but its storage is not finished: leaving
  /// says it stays in Telegram (designer's package check).
  bool get leavesChannel => _createdChat != null;

  LoginStep? get loginStep => session?.step;

  /// The session the login screen works with: a further storage's own
  /// client while it logs in.
  @override
  TelegramSession? get session =>
      stage == FirstRunStage.extraLogin ? _extra : _session;

  String _dir(String id) {
    final sep = Platform.pathSeparator;
    return '$supportDir${sep}profiles$sep$id';
  }

  /// Marks a profile folder as an unfinished first run: only such folders
  /// are removed by [cleanupOrphans] (a lost `profiles.json` must not
  /// wipe real profiles).
  static const unfinishedMarker = 'first-run.unfinished';

  /// Written next to [unfinishedMarker] once the storage's `keys.bin` is
  /// published: the profile is finished at the next start, its MK is never
  /// removed ([finishInterrupted]; CRYPTO_SPEC.md 10).
  static const publishedMarker = 'first-run.published';

  /// `<support>/created-storages`: `storage_id`s of storages without a
  /// password this device made in a channel it created itself (hex, one
  /// per line), written before their `keys.bin` is published. Only such a
  /// storage, left empty and without its MK, is recreated silently: the
  /// channel deleted and made again (CRYPTO_SPEC.md 10). Never a channel of
  /// the user (review of PR 64, В3: [createdInPlaceFile]). An id leaves the
  /// file once its profile is written, or its channel deleted (В2).
  static const createdStoragesFile = 'created-storages';

  /// `<support>/created-in-place`: the same for a storage made in a channel
  /// the user made (Telegram refused to create one, [useChannel]) or an
  /// unfinished channel finished: left empty and without its MK, it is
  /// rebuilt in that channel — its `keys.bin` copies deleted, the channel
  /// kept (review of PR 64, В3; INVARIANTS.md #38).
  static const createdInPlaceFile = 'created-in-place';

  /// `<support>/started-over`: chat ids «Начать заново» began to delete
  /// (one per line), written right before the first deletion, after every
  /// check. A process killed while it deleted only the messages of Mnemos
  /// in a channel of the user (owner's decision 5б) leaves its journal
  /// and files there: the next search deletes the rest, once no `keys.bin`
  /// copy is in the channel (ПР-14). An id leaves the file once done.
  static const startedOverFile = 'started-over';

  /// `<support>/created-channels`: channels this device created for a
  /// storage, one per line as `<chat_id> <user_id> <test|main>` (the
  /// account and its servers: a line of another account is never read as
  /// this one's), written right after Telegram made the
  /// channel, before anything else: a process killed before the storage's
  /// id reaches [createdStoragesFile] (or before its notice is sent) leaves
  /// an empty channel that only this record names (review A of PR 97, В2).
  /// The next search gives such a channel the notice of Mnemos, so it is an
  /// unfinished one: finished silently or offered with «Достроить» and
  /// «Удалить» (requirements 8.4), never left silently in Telegram. An id
  /// leaves the file once a listed profile holds its channel, or the
  /// channel is deleted.
  static const createdChannelsFile = 'created-channels';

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
    } on FloodWait catch (e) {
      _waitFor(e);
    } on Object {
      // Anything else (a TDLib error, a key store failure, a search cut
      // short): the step stays and says so; nothing is left hanging.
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

  /// A pause asked by Telegram: shown as a wait with its end, never as «no
  /// network» (stage 3 review, minor 3).
  void _waitFor(FloodWait e) {
    problem = FirstRunProblem.wait;
    waitUntil = e.seconds > 0
        ? clock.now().add(Duration(seconds: e.seconds))
        : null;
  }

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
        // Ended after a storage was written: the rest wait for later, the
        // wizard's session cannot open them (review of 4d-2).
        if (step is LoginEnded &&
            _written &&
            stage == FirstRunStage.unlock &&
            !busy) {
          deferred.addAll(_queue);
          _queue = [];
          unawaited(_end());
          return;
        }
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

  /// «Вход выполнен» for a moment, then the storages of the account.
  Future<void> _afterLogin() async {
    final session = _session;
    _go(FirstRunStage.signedIn);
    await Future<void>.delayed(signedInPause);
    // Left meanwhile («Прервать»): nothing more (review).
    if (_session != session || session == null) return;
    if (stage != FirstRunStage.signedIn) return;
    await _search(session);
  }

  /// Searches, reads what each storage says about its password, and goes
  /// on. A failure of any of it: [FirstRunStage.searchFailed], nothing is
  /// created.
  Future<void> _search(TelegramSession session) async {
    bool gone() => _session != session;
    final route = await _run(() async {
      final found = await session.findChannels();
      if (gone()) return _Route.none;
      channels = found;
      await _finishStartedOver(session);
      if (gone()) return _Route.none;
      await _resumeCreated(session);
      if (gone()) return _Route.none;
      await _noticeCreatedChannels(session);
      if (gone()) return _Route.none;
      final (recreate, rebuild) = await _classify(session);
      if (gone()) return _Route.none;
      // Ours, empty, without its MK: recreated silently (CRYPTO_SPEC.md 10).
      for (final (c, id) in recreate) {
        await session.deleteStorage(c);
        await _forgetCreated({id});
        await _forgetCreatedChannels(session, {c.chatId});
        _channels = [
          for (final o in _channels)
            if (o.chatId != c.chatId) o,
        ];
      }
      // The same in a channel of the user: rebuilt there, never deleted
      // (review of PR 64, В3).
      for (final (c, id) in rebuild) {
        await _clearKeysCopies(await session.channel(c.chatId));
        await _forgetCreated({id});
        _rebuiltChat = c.chatId;
        _channels = [
          for (final o in _channels)
            o.chatId != c.chatId
                ? o
                : FoundChannel(
                    chatId: o.chatId,
                    title: o.title,
                    kind: StorageChannelKind.unfinished,
                    isOwner: o.isOwner,
                    check: o.check,
                  ),
        ];
        passwordStates.remove(c.chatId);
      }
      return _route();
    });
    if (gone()) return;
    switch (route) {
      case null:
        // The search did not finish (В6).
        stage = FirstRunStage.searchFailed;
        notifyListeners();
      case _Route.create:
        await _create();
      case _Route.unlock:
        _unlockAll([target!]);
      case _Route.none:
        break;
    }
  }

  /// ПР-14: a `keys.bin` of this run's draft was sent into the channel it
  /// made, but the pin or the answer failed: the storage is published (its
  /// MK is here), finished as such, never shown as another device's.
  Future<void> _resumeCreated(TelegramSession session) async {
    final chat = _createdChat;
    final draft = _draft;
    if (_published != null || chat == null || draft == null) return;
    final ChannelBackend backend;
    try {
      backend = await session.channel(chat);
    } on ChannelNotFound {
      // Deleted in Telegram meanwhile: a new one is made when needed.
      _createdChat = null;
      return;
    }
    final s = await resumeCreatedStorage(
      crypto: crypto,
      channel: backend,
      prepared: draft,
    );
    crashPoint('first_run.resume.found');
    if (s != null) _published = (s, chat);
  }

  /// The account of [session] as [createdChannelsFile] names it.
  String _account(TelegramSession session) =>
      '${_accountId(session)} ${session.testDc ? 'test' : 'main'}';

  /// The lines of [createdChannelsFile]; unreadable: none.
  Future<List<String>> _createdChannelLines() async {
    final f = File('$supportDir${Platform.pathSeparator}$createdChannelsFile');
    try {
      if (!f.existsSync()) return [];
      return [
        for (final l in await f.readAsLines())
          if (l.trim().isNotEmpty) l.trim(),
      ];
    } on FileSystemException {
      return [];
    }
  }

  /// The chat id of a [createdChannelsFile] line of [session]'s account.
  int? _createdChannelOf(String line, TelegramSession session) {
    final parts = line.split(' ');
    if (parts.length != 3) return null;
    if ('${parts[1]} ${parts[2]}' != _account(session)) return null;
    return int.tryParse(parts[0]);
  }

  /// Removes [ids] of [session]'s account from [createdChannelsFile]; the
  /// lines of other accounts stay. A failure leaves them.
  Future<void> _forgetCreatedChannels(
    TelegramSession session,
    Set<int> ids,
  ) async {
    final f = File('$supportDir${Platform.pathSeparator}$createdChannelsFile');
    try {
      final lines = await _createdChannelLines();
      final left = [
        for (final l in lines)
          if (!ids.contains(_createdChannelOf(l, session))) l,
      ];
      if (left.length == lines.length) return;
      if (left.isEmpty) {
        if (f.existsSync()) await f.delete();
        return;
      }
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString('${left.join('\n')}\n', flush: true);
      await tmp.rename(f.path);
    } on FileSystemException {
      // Kept: the next search checks the channel again.
    }
  }

  /// Review A of PR 97, В2, В4, В5: the channels of [createdChannelsFile]
  /// of this account. One a listed profile holds, or gone from Telegram,
  /// leaves the file. One this account owns that holds only service
  /// messages of Telegram and perhaps the notice of Mnemos (a process
  /// killed right after Telegram made it, or before the notice was sent or
  /// pinned) gets the notice pinned — sent first if it is not there — as
  /// [createStorage] would have: it is an unfinished channel now, finished
  /// silently or offered on the list ([StorageChannelKind.unfinished]),
  /// never left silently. One with anything else (content of the user, or
  /// other data) is never touched and leaves the file (CRYPTO_SPEC.md 10;
  /// review of PR 64, В2). The channel of this run is finished by
  /// [_create] itself.
  Future<void> _noticeCreatedChannels(TelegramSession session) async {
    final ids = {
      for (final l in await _createdChannelLines())
        ?_createdChannelOf(l, session),
    };
    if (ids.isEmpty) return;
    final held = {for (final p in existing.profiles) p.chatId};
    final done = <int>{...ids.intersection(held)};
    for (final id in ids.difference(held)) {
      if (id == _createdChat) continue;
      final c = _channels.where((c) => c.chatId == id).firstOrNull;
      if (c == null) {
        if (await session.isChatGone(id)) done.add(id);
        continue;
      }
      if (c.kind != StorageChannelKind.other || !c.isOwner) continue;
      final backend = await session.channel(id);
      ChannelEntry? notice;
      var other = false;
      await for (final e in readWholeChannel(backend)) {
        if (e.text == storageNotice) {
          notice ??= e;
        } else if (!e.service) {
          other = true;
          break;
        }
      }
      if (other) {
        done.add(id);
        continue;
      }
      final pin = notice?.id ?? (await backend.sendText(storageNotice)).id;
      await backend.setPinned(pin, pinned: true);
      _channels = [
        for (final o in _channels)
          o.chatId != id
              ? o
              : FoundChannel(
                  chatId: o.chatId,
                  title: o.title,
                  kind: StorageChannelKind.unfinished,
                  isOwner: o.isOwner,
                  check: o.check,
                ),
      ];
    }
    if (done.isNotEmpty) await _forgetCreatedChannels(session, done);
  }

  /// What the `keys.bin` copies of [chatId] say, only those of its storage
  /// counted (CRYPTO-4.3-g).
  Future<StoragePasswordState> _passwordState(
    TelegramSession session,
    int chatId,
  ) async {
    final backend = await session.channel(chatId);
    return storagePasswordState(
      channel: backend,
      storageId: await channelStorageId(backend),
    );
  }

  /// Fills [passwordStates]; returns the storages to recreate silently
  /// (a channel this device created: deleted and made again) and those to
  /// rebuild in their channel (a channel of the user, review of PR 64, В3),
  /// each with its `storage_id` in hex.
  Future<(List<(FoundChannel, String)>, List<(FoundChannel, String)>)>
  _classify(TelegramSession session) async {
    passwordStates.clear();
    final made = await _createdStorages(createdStoragesFile);
    final inPlace = await _createdStorages(createdInPlaceFile);
    final recreate = <(FoundChannel, String)>[];
    final rebuild = <(FoundChannel, String)>[];
    for (final c in _channels) {
      if (c.kind != StorageChannelKind.storage) continue;
      final state = await _passwordState(session, c.chatId);
      passwordStates[c.chatId] = state;
      // Only «unset» may be recreated; «unknown» (a copy it cannot read,
      // perhaps a newer format with a password) never (CRYPTO-4.3-g).
      if (state != StoragePasswordState.unset) continue;
      // The channel this run made: its MK is on the device, it is finished
      // ([_published]), never recreated (CRYPTO_SPEC.md 10).
      if (c.chatId == _createdChat) continue;
      if (!c.isOwner && c.check.holdsWrites) continue;
      final id = await emptyStorageWithoutPassword(
        await session.channel(c.chatId),
      );
      if (id == null) continue;
      final hex = hexOf(id);
      if (c.isOwner && made.contains(hex)) {
        recreate.add((c, hex));
      } else if (inPlace.contains(hex)) {
        rebuild.add((c, hex));
      }
    }
    _choose();
    return (recreate, rebuild);
  }

  /// A channel of the user whose storage is rebuilt in it ([_classify]):
  /// finished silently like an unfinished channel of this account.
  int? _rebuiltChat;

  /// Unpins and deletes every `keys.bin` copy of [channel]: an empty
  /// storage without a password whose MK is gone nowhere
  /// ([emptyStorageWithoutPassword] said so right before), so the notice is
  /// all that stays and [createStorage] with `reuseNotice` finishes it.
  Future<void> _clearKeysCopies(ChannelBackend channel) async {
    final ids = [
      await for (final e in readWholeChannel(channel))
        if (e.fileName == keysFileName) e.id,
    ];
    for (final id in ids) {
      await channel.setPinned(id, pinned: false);
    }
    for (var i = 0; i < ids.length; i += StorageChannel.batch) {
      await channel.deleteMessages(
        ids.sublist(
          i,
          i + StorageChannel.batch < ids.length
              ? i + StorageChannel.batch
              : ids.length,
        ),
      );
    }
  }

  /// Where the search leads (requirements 8.4, «После входа»).
  _Route _route() {
    // This run published a storage already (its marker or profile was not
    // written): it is finished, not offered on a list.
    if (_published != null) {
      target = null;
      createdHere = true;
      return _Route.create;
    }
    final storages = [
      for (final c in _channels)
        if (c.kind == StorageChannelKind.storage) c,
    ];
    if (storages.isEmpty) {
      // Only storages already on this device: the list says so.
      if (alreadyHere > 0) {
        _showList();
        return _Route.none;
      }
      // An unfinished channel of this account is finished silently
      // (requirements 8.4: «молча достраивает»).
      final unfinished = [
        for (final c in _channels)
          if (c.kind == StorageChannelKind.unfinished &&
              (c.isOwner || c.chatId == _rebuiltChat))
            c,
      ];
      // A storage rebuilt in a channel of the user first (review of PR 64,
      // В3).
      target =
          unfinished.where((c) => c.chatId == _rebuiltChat).firstOrNull ??
          unfinished.firstOrNull;
      createdHere = true;
      return _Route.create;
    }
    if (storages.length == 1 && alreadyHere == 0) {
      target = storages.single;
      if (passwordUnset(storages.single)) {
        _go(FirstRunStage.secondDevice);
        return _Route.none;
      }
      return _Route.unlock;
    }
    _showList();
    return _Route.none;
  }

  void _showList() {
    _listShown = true;
    _go(FirstRunStage.storages);
  }

  /// «Повторить» after a search that did not finish, «Обновить список».
  Future<void> findStorages() async {
    final s = _session;
    if (s == null || busy) return;
    await _search(s);
  }

  /// «Создать новое хранилище» (a small link on the list and the password
  /// screen; requirements 8.4): nothing is deleted.
  Future<void> createNew() async {
    if (busy) return;
    target = null;
    _queue = [];
    queueTotal = 0;
    createdHere = true;
    await _create();
  }

  /// A new storage in a channel the user made (the «cannot create»
  /// branch).
  Future<void> useChannel(FoundChannel c) async {
    final session = _session;
    if (session == null || busy) return;
    // Asked again right before the channel is used: it may have got a
    // post, a public name or other rights since the list was shown
    // (SYNC-13-a, SYNC-13-b; stage 3 review, В4 and a minor of «Мастер и
    // профили»).
    NewStorageCheck? now;
    if (c.kind == StorageChannelKind.other) {
      busy = true;
      notifyListeners();
      try {
        now = await session.checkForNewStorage(c.chatId);
      } on Object catch (e) {
        debugPrint('channel check: ${e.runtimeType}');
        busy = false;
        if (e is FloodWait) {
          _waitFor(e);
        } else {
          problem = FirstRunProblem.network;
        }
        notifyListeners();
        return;
      }
      busy = false;
      if (_session != session) return;
      if (now == null || now.isPublic || !now.isEmpty) {
        problem = now == null || now.isPublic
            ? FirstRunProblem.cannotCreateChannel
            : FirstRunProblem.channelNotEmpty;
        _channels = [
          for (final o in _channels)
            if (o.chatId != c.chatId) o,
        ];
        notifyListeners();
        return;
      }
      c = _withCheck(c, now.check);
    }
    if (c.check.holdsWrites) {
      problem = FirstRunProblem.channelUnfit;
      notifyListeners();
      return;
    }
    target = c;
    createdHere = true;
    await _create();
  }

  /// The «cannot create» branch offers only channels of the user that may
  /// hold a new storage (SYNC-13-a, owner's decision of 17.12.2026 on
  /// finding В4 of the stage 3 review): a public one or one holding
  /// anything but Telegram service messages is not listed, as the list
  /// says («Пустые каналы…»). Settings are those of now (SYNC-13-b).
  Future<void> _offerOnlyFit(TelegramSession session) async {
    final kept = <FoundChannel>[];
    for (final c in _channels) {
      if (c.kind != StorageChannelKind.other) {
        kept.add(c);
        continue;
      }
      final now = await session.checkForNewStorage(c.chatId);
      if (now == null || now.isPublic || !now.isEmpty) continue;
      kept.add(_withCheck(c, now.check));
    }
    _channels = kept;
  }

  static FoundChannel _withCheck(FoundChannel c, ChannelCheck check) =>
      FoundChannel(
        chatId: c.chatId,
        title: c.title,
        kind: c.kind,
        isOwner: check.isOwner,
        check: check,
      );

  /// A storage on the list: the password, or the second-device screen for
  /// one without a password.
  void connect(FoundChannel c) {
    if (passwordUnset(c)) {
      target = c;
      _go(FirstRunStage.secondDevice);
      return;
    }
    _unlockAll([c]);
  }

  /// «Подключить»: every checked storage, one password screen after
  /// another (4d-2).
  void connectChosen() {
    _unlockAll([
      for (final c in channels)
        if (c.kind == StorageChannelKind.storage &&
            chosen.contains(c.chatId) &&
            !passwordUnset(c))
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

  /// The next checked storage, or the app when all are done; nothing
  /// connected at all: the list again.
  void _nextStorage() {
    if (_queue.isNotEmpty) {
      target = _queue.first;
      _go(FirstRunStage.unlock);
    } else if (_written) {
      unawaited(_end());
    } else {
      deferred.clear();
      queueTotal = 0;
      target = null;
      _showList();
    }
  }

  /// «Подключить позже»: this storage waits; «Добавить профиль» connects
  /// it later.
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
    final route = await _run(() async {
      try {
        await _session!.deleteUnfinished(c);
        crashPoint('first_run.delete_unfinished.deleted');
        await _forgetCreatedChannels(_session!, {c.chatId});
      } on StateError {
        problem = FirstRunProblem.channelNotEmpty;
        return false;
      }
      return true;
    });
    if (route == true) await findStorages();
  }

  // ------------------------------------------------- the second device

  /// «Проверить снова»: the `keys.bin` copies read again; a password set
  /// meanwhile — its screen.
  Future<void> checkAgain() async {
    final t = target;
    if (t == null || busy) return;
    final state = await _run(() => _passwordState(_session!, t.chatId));
    if (state == null) return;
    passwordStates[t.chatId] = state;
    _choose();
    // A copy it cannot read may hold the password: its screen, as for one
    // with a password (CRYPTO-4.3-g).
    if (state == StoragePasswordState.set ||
        state == StoragePasswordState.unknown) {
      _unlockAll([t]);
    } else {
      problem = FirstRunProblem.stillNoPassword;
      notifyListeners();
    }
  }

  /// «Первого устройства больше нет».
  void firstDeviceGone() => _go(FirstRunStage.firstDeviceGone);

  /// The explanation read: the screen of «Начать заново». For a channel
  /// the account owns, whether it holds messages of the user is read
  /// first: the screen then says that only the messages of Mnemos go
  /// ([startOverKeepsChannel]; owner's decision 5б). A failure stays here.
  Future<void> toStartOver() async {
    final t = target;
    if (t == null || busy) return;
    if (!t.isOwner) {
      startOverKeepsChannel = false;
      return _go(FirstRunStage.startOver);
    }
    final keeps = await _run(
      () async => holdsUserMessages(await _session!.channel(t.chatId)),
    );
    if (keeps == null || stage != FirstRunStage.firstDeviceGone) return;
    startOverKeepsChannel = keeps;
    _go(FirstRunStage.startOver);
  }

  /// «Удалить и начать заново» (requirements 4.1, question 3 «б»): every
  /// `keys.bin` copy is read again right before; a password found means
  /// nothing is deleted and its screen opens. Otherwise the channel is
  /// deleted (the account owns it), or only the messages of Mnemos in it
  /// (it holds messages of the user, owner's decision 5б), or it is kept
  /// (the account does not own it; the screen said how to delete it in
  /// Telegram), and a new storage is made the usual way, in a new channel.
  /// The screen asks for the typed word before it calls this.
  Future<void> startOver() async {
    final t = target;
    if (t == null || busy || stage != FirstRunStage.startOver) return;
    final route = await _run(() async {
      final session = _session!;
      // ПР-14, decision 5б: a deletion of the messages of Mnemos cut short
      // (its answer lost) goes on — its keys.bin copies are gone, so the
      // checks below could no longer pass. While a keys.bin copy is there
      // (none was deleted yet), everything below runs again.
      if (_deleteAsked.contains(t.chatId)) {
        try {
          if (await session.finishStorageDeletion(t.chatId)) {
            return await _startedOver(t);
          }
        } on StateError {
          // The account no longer owns it (a deleted channel kept by
          // TDLib, «left»): the checks below say what it is.
        } on ChannelNotFound {
          if (!await _deletedHere(session, t.chatId)) rethrow;
          return _startedOver(t);
        }
      }
      // Review of PR 64, minor 2: a `deleteChat` whose answer was lost
      // (the channel is gone, the call failed) is retried: the channel
      // counts as deleted only when this screen asked Telegram to delete
      // it (every check passed, `deleteChat` sent) and the chat ITSELF is
      // gone — a message not found (a copy deleted by «Защитить» on the
      // first device) is ChannelNotFound too and never counts.
      final StoragePasswordState state;
      try {
        state = await _passwordState(session, t.chatId);
      } on ChannelNotFound {
        if (!await _deletedHere(session, t.chatId)) rethrow;
        return _startedOver(t);
      }
      passwordStates[t.chatId] = state;
      // Deleted ONLY when every copy has pw_unset (CRYPTO-4.3-g,
      // requirements 4.1). A copy it cannot read (a newer format) may hold
      // the password: its screen, as for «set». No copy at all: nothing is
      // deleted.
      if (state == StoragePasswordState.set ||
          state == StoragePasswordState.unknown) {
        return _Route.unlock;
      }
      if (state != StoragePasswordState.unset) {
        problem = FirstRunProblem.notDeleted;
        return _Route.none;
      }
      if (t.isOwner) {
        try {
          // The last check reads every keys.bin copy, pinned and in the
          // history, of any storage, right before `deleteChat`: a password
          // set meanwhile on the first device (its copy sent, not pinned
          // yet) stops it (StorageFinder.deleteStorage; review of PR 64,
          // В1). Marked as asked only once every check passed.
          await session.deleteStorage(
            t,
            keepChannel: startOverKeepsChannel,
            beforeDelete: () async {
              await _askedToDelete(t.chatId);
              crashPoint('first_run.start_over.asked');
            },
          );
          crashPoint('first_run.start_over.deleted');
        } on StateError {
          problem = FirstRunProblem.notDeleted;
          return _Route.none;
        } on ChannelNotFound {
          // Deleted by an earlier try whose answer was lost, or by this
          // one; anything else (a copy not found) is not a deletion.
          if (!await _deletedHere(session, t.chatId)) rethrow;
        }
      } else {
        keptChannel = t;
      }
      return _startedOver(t);
    });
    switch (route) {
      case _Route.unlock:
        _choose();
        _unlockAll([t]);
      case _Route.create:
        target = null;
        createdHere = true;
        await _create();
      case _Route.none || null:
        break;
    }
  }

  /// Channels «Начать заново» asked Telegram to delete (minor 2): marked
  /// right before the first deletion, after every check passed.
  final _deleteAsked = <int>{};

  /// Marks [chatId] as asked to delete, here and in [startedOverFile]
  /// (for a process killed meanwhile). A failure to write deletes nothing.
  Future<void> _askedToDelete(int chatId) async {
    _deleteAsked.add(chatId);
    final f = File('$supportDir${Platform.pathSeparator}$startedOverFile');
    await f.writeAsString('$chatId\n', mode: FileMode.append, flush: true);
  }

  /// The chat ids of [startedOverFile].
  Future<Set<int>> _startedOverChats() => _chatsIn(startedOverFile);

  /// The chat ids of [name] ([startedOverFile]).
  Future<Set<int>> _chatsIn(String name) async {
    final f = File('$supportDir${Platform.pathSeparator}$name');
    try {
      if (!f.existsSync()) return {};
      return {for (final l in await f.readAsLines()) ?int.tryParse(l.trim())};
    } on FileSystemException {
      return {};
    }
  }

  /// Removes [chatId] from [startedOverFile]. A failure leaves it: the
  /// next search deletes nothing while a keys.bin copy is there.
  Future<void> _forgetStartedOver(int chatId) =>
      _forgetChats(startedOverFile, {chatId});

  /// Removes [ids] from [name]. A failure leaves them.
  Future<void> _forgetChats(String name, Set<int> ids) async {
    final f = File('$supportDir${Platform.pathSeparator}$name');
    try {
      final all = await _chatsIn(name);
      final left = all.difference(ids);
      if (left.length == all.length) return;
      if (left.isEmpty) {
        if (f.existsSync()) await f.delete();
        return;
      }
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString('${left.join('\n')}\n', flush: true);
      await tmp.rename(f.path);
    } on FileSystemException {
      // Kept: see above.
    }
  }

  /// ПР-14, decision 5б: «Начать заново» in a channel of the user cut
  /// short by a killed process. Its channel, still the account's and no
  /// longer a storage (its keys.bin copies gone), loses the rest of the
  /// messages of Mnemos and leaves the list; a channel still a storage, or
  /// gone, is left as it is. A network failure keeps the mark (the search
  /// fails and is retried).
  Future<void> _finishStartedOver(TelegramSession session) async {
    for (final id in await _startedOverChats()) {
      final c = _channels.where((c) => c.chatId == id).firstOrNull;
      if (c != null && c.isOwner && c.kind != StorageChannelKind.storage) {
        try {
          if (await session.finishStorageDeletion(id)) {
            _channels = [
              for (final o in _channels)
                if (o.chatId != id) o,
            ];
          }
        } on StateError {
          // Not the account's to delete in: left as it is.
        } on ChannelNotFound {
          // Gone meanwhile.
        }
      }
      await _forgetStartedOver(id);
    }
  }

  /// Whether [chatId] was deleted by «Начать заново»: `deleteChat` was
  /// asked and the chat itself is gone (minor 2).
  Future<bool> _deletedHere(TelegramSession session, int chatId) async =>
      _deleteAsked.contains(chatId) && await session.isChatGone(chatId);

  /// The old storage of «Начать заново» is gone (or kept): a new one next.
  Future<_Route> _startedOver(FoundChannel t) async {
    await _forgetStartedOver(t.chatId);
    crashPoint('first_run.start_over.forgotten');
    final session = _session;
    if (session != null) await _forgetCreatedChannels(session, {t.chatId});
    // The channel this run made is gone (or kept): never reused.
    if (_createdChat == t.chatId) _createdChat = null;
    if (_rebuiltChat == t.chatId) _rebuiltChat = null;
    _channels = [
      for (final o in _channels)
        if (o.chatId != t.chatId) o,
    ];
    return _Route.create;
  }

  // ------------------------------------------------------------ create

  /// The storage ids of [name] ([createdStoragesFile] or
  /// [createdInPlaceFile]). A storage a listed profile holds is never
  /// recreated: its id is dropped from the file (a profile finished by
  /// [finishInterrupted]; review of PR 64, В2).
  Future<Set<String>> _createdStorages(String name) async {
    final f = File('$supportDir${Platform.pathSeparator}$name');
    if (!f.existsSync()) return {};
    final Set<String> ids;
    try {
      ids = {
        for (final l in await f.readAsLines())
          if (l.trim().isNotEmpty) l.trim(),
      };
    } on FileSystemException {
      return {};
    }
    final held = {for (final p in existing.profiles) hexOf(p.storageId)};
    final ready = ids.intersection(held);
    if (ready.isNotEmpty) await _forgetCreated(ready);
    return ids.difference(ready);
  }

  /// Removes [ids] from [createdStoragesFile] and [createdInPlaceFile]:
  /// the profile is written, or the channel deleted or rebuilt (review of
  /// PR 64, В2). A failure leaves them: the next check of the channel
  /// still has to find it empty and without its MK.
  Future<void> _forgetCreated(Set<String> ids) async {
    final sep = Platform.pathSeparator;
    for (final name in const [createdStoragesFile, createdInPlaceFile]) {
      final f = File('$supportDir$sep$name');
      try {
        if (!f.existsSync()) continue;
        final lines = await f.readAsLines();
        final left = [
          for (final l in lines)
            if (l.trim().isNotEmpty && !ids.contains(l.trim())) l.trim(),
        ];
        if (left.length == lines.length) continue;
        if (left.isEmpty) {
          await f.delete();
        } else {
          final tmp = File('${f.path}.tmp');
          await tmp.writeAsString('${left.join('\n')}\n', flush: true);
          await tmp.rename(f.path);
        }
      } on FileSystemException {
        // Kept: see above.
      }
    }
  }

  /// A new storage without a password: keys first, MK on the device, then
  /// `keys.bin` into the channel (CRYPTO_SPEC.md 10, CRYPTO-4.1-f). The
  /// recovery key is never shown (CRYPTO-4.2-e): wiped with the draft.
  /// Crash points `first_run.create.*` and, in [_persist],
  /// `first_run.persist.*`; the invariant after a kill and the start-up
  /// path (app/test/first_run/first_run_crash_test.dart): a published
  /// storage is listed with its MK, or (its marker not written yet) named
  /// in [createdStoragesFile] or [createdInPlaceFile] for the next run to
  /// remake (it holds nothing yet); an unlisted profile leaves no MK and
  /// no folder.
  Future<void> _create() async {
    if (stage == FirstRunStage.working) return;
    final back = stage;
    _go(FirstRunStage.working);
    final opened = await _run(() async {
      final session = _session!;
      final id = _profileId!;
      // keys.bin is published, its marker was not written: only the marker
      // (the MK is stored already; nothing is made twice).
      final done = _published;
      if (done != null) {
        await _markPublished(id, done.$1, done.$2, session);
        _published = null;
        return done;
      }
      final draft = _draft ??= prepareStorage(
        crypto: crypto,
        keysService: keysService,
      );
      var t = target;
      // SYNC-13-d, asked again right before the storage is built: a
      // channel this run did not make (an unfinished one finished
      // silently, a storage rebuilt in a channel of the user, one the user
      // chose) may have got a public name since. A public one is never
      // used: keys.bin there is read by anyone. A new channel is made
      // instead (review of PR 102, finding 2).
      if (t != null && t.chatId != _createdChat) {
        final now = await session.checkForNewStorage(t.chatId);
        if (now == null || now.isPublic) {
          final gone = t.chatId;
          if (_rebuiltChat == gone) _rebuiltChat = null;
          _channels = [
            for (final o in _channels)
              if (o.chatId != gone) o,
          ];
          t = target = null;
        }
      }
      int chatId;
      if (t == null && _createdChat != null) {
        chatId = _createdChat!;
      } else if (t == null) {
        try {
          chatId = await session.createChannel();
          _createdChat = chatId;
          // В2: named on the device before anything else, for a process
          // killed before the storage's id is listed.
          await File('$supportDir${Platform.pathSeparator}$createdChannelsFile')
              .writeAsString(
                '$chatId ${_account(session)}\n',
                mode: FileMode.append,
                flush: true,
              );
          crashPoint('first_run.create.channel_made');
        } on AccountRestricted {
          restricted = true;
          channels = await session.findChannels();
          await _classify(session);
          await _offerOnlyFit(session);
          _listShown = true;
          stage = FirstRunStage.storages;
          problem = FirstRunProblem.cannotCreateChannel;
          return null;
        }
      } else {
        chatId = t.chatId;
      }
      final backend = await session.channel(chatId);
      // ПР-14: keys.bin was sent there by an earlier try (the pin or the
      // answer failed): finished, not sent twice.
      final resumed = chatId == _createdChat
          ? await resumeCreatedStorage(
              crypto: crypto,
              channel: backend,
              prepared: draft,
            )
          : null;
      if (resumed != null) {
        _published = (resumed, chatId);
        await _markPublished(id, resumed, chatId, session);
        _published = null;
        return (resumed, chatId);
      }
      // The only copy of MK, before anything names it in the channel; a
      // failure here publishes nothing.
      await keys.saveMasters(id, draft.keyRing, strict: false);
      crashPoint('first_run.create.masters_saved');
      final sep = Platform.pathSeparator;
      // Only the channel this run created may be deleted and made again;
      // a channel of the user is rebuilt in place (review of PR 64, В3).
      final list = chatId == _createdChat
          ? createdStoragesFile
          : createdInPlaceFile;
      await File('$supportDir$sep$list').writeAsString(
        '${hexOf(draft.keysFile.storageId)}\n',
        mode: FileMode.append,
        flush: true,
      );
      crashPoint('first_run.create.listed_created');
      try {
        // CRYPTO-4.1-f (CRYPTO_SPEC.md 10): the MK is in the system store
        // (saveMasters above) before keys.bin names it in the channel.
        final s = await createStorage(
          crypto: crypto,
          channel: backend,
          prepared: draft,
          reuseNotice:
              t?.kind == StorageChannelKind.unfinished ||
              chatId == _createdChat,
        );
        crashPoint('first_run.create.published');
        _published = (s, chatId);
        await _markPublished(id, s, chatId, session);
        crashPoint('first_run.create.marked');
        _published = null;
        return (s, chatId);
      } on StateError {
        _listShown = true;
        stage = FirstRunStage.storages;
        problem = FirstRunProblem.channelNotEmpty;
        return null;
      }
    });
    if (opened == null) {
      if (stage == FirstRunStage.working) {
        // A failure before the list: the search screen offers «Повторить»
        // (the draft and the channel made are reused).
        stage = back == FirstRunStage.signedIn
            ? FirstRunStage.searchFailed
            : back;
      }
      notifyListeners();
      return;
    }
    await _hold(opened.$1, opened.$2);
  }

  /// A storage this run published whose [publishedMarker] is not written
  /// yet: a retry writes the marker and finishes it.
  (OpenedStorage, int)? _published;

  /// The profile of a published storage, for [finishInterrupted].
  Future<void> _markPublished(
    String id,
    OpenedStorage s,
    int chatId,
    TelegramSession session,
  ) async {
    final sep = Platform.pathSeparator;
    await File('${_dir(id)}$sep$publishedMarker').writeAsString(
      jsonEncode({
        'chat_id': chatId,
        'storage_id': hexOf(s.storageId),
        'user_id': _accountId(session),
        'test_dc': session.testDc,
        'keys_hash': hexOf(s.keysHash),
        'key_version': s.keys.currentVersion,
        'flags': s.flags,
      }),
      flush: true,
    );
  }

  /// The storage is there: the profile is written at once (keys, then
  /// `profiles.json`); more checked storages next, else the app.
  Future<void> _hold(OpenedStorage s, int chatId, {String? name}) async {
    _openedName = name;
    _opened = s;
    _openedChat = chatId;
    // The recovery key is not needed any more: never shown (CRYPTO-4.2-e).
    _dropDraft(keepRing: true);
    final ok = await _persist();
    if (!ok) {
      problem = FirstRunProblem.other;
      notifyListeners();
      return;
    }
    // More storages checked: their passwords next (4d-2).
    if (_queue.isNotEmpty) return _nextStorage();
    await _end();
  }

  /// «Повторить» when writing the profile failed.
  Future<void> retryWrite() async {
    if (busy || _written || _opened == null) return;
    if (!await _persist()) {
      problem = FirstRunProblem.other;
      notifyListeners();
      return;
    }
    if (_queue.isNotEmpty) return _nextStorage();
    await _end();
  }

  /// The wizard's session is closed (the profile opens its own client in
  /// the same folder), then the app.
  Future<void> _end() async {
    await _closeSession();
    _go(FirstRunStage.done);
  }

  /// The name of the storage being written (its channel's title).
  String? _openedName;

  /// The profile is in `profiles.json`: the storage is this device's.
  bool get profileWritten => _written;
  bool _written = false;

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
    // A further storage: a profile of its own with its own client, logged
    // in by an ordinary login (never confirmed in code: the user's
    // decision of 17.12.2026, notes question 10).
    return _tracked(_beginExtraLogin(opened, t));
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

  /// A further storage logs in by itself (notes, question 10):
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

  /// ARCHITECTURE.md 10: keys to the system store first, `profiles.json`
  /// last; a crash before that leaves an orphan [cleanupOrphans] removes,
  /// or (its `keys.bin` published) [finishInterrupted] finishes. The
  /// profile is opened by the app when the wizard is left (the start-up
  /// path); the wizard's session is closed before that.
  Future<bool> _persist() async {
    final s = _opened;
    final session = _session;
    final id = _profileId;
    if (s == null || session == null || id == null) return false;
    busy = true;
    notifyListeners();
    try {
      // A new storage's MK is stored already, before its keys.bin.
      if (!createdHere) await keys.saveMasters(id, s.keys, strict: false);
      await keys.databaseKey(id, create: true);
      crashPoint('first_run.persist.db_key');
      final record = ProfileRecord(
        id: id,
        name: _openedName ?? 'Mnemos',
        chatId: _openedChat!,
        storageId: s.storageId,
        deviceId: crypto.randomBytes(16),
        userId: _accountId(session),
        testDc: session.testDc,
      );
      await finish(record, s, newStorage: createdHere);
      crashPoint('first_run.persist.listed');
    } on Object {
      // Not listed: the profile does not exist yet; a retry writes it.
      busy = false;
      notifyListeners();
      return false;
    }
    busy = false;
    _written = true;
    _profileId = null;
    final chat = _openedChat;
    _createdChat = null;
    _rebuiltChat = null;
    // The profile holds the MK now: never recreated (review of PR 64, В2).
    if (createdHere) await _forgetCreated({hexOf(s.storageId)});
    if (chat != null) await _forgetCreatedChannels(session, {chat});
    crashPoint('first_run.persist.forgotten');
    _opened = null;
    _openedChat = null;
    s.keys.dispose();
    final sep = Platform.pathSeparator;
    for (final m in const [publishedMarker, unfinishedMarker]) {
      try {
        await File('${_dir(id)}$sep$m').delete();
      } on FileSystemException {
        // Gone already.
      }
    }
    notifyListeners();
    return true;
  }

  /// A storage is being made (the draft exists): a failure says «Не удалось
  /// создать хранилище», not «проверить».
  bool get creating => _draft != null || _createdChat != null;

  /// Wipes the prepared keys. [keepRing]: the ring became the opened
  /// storage's and is wiped with it.
  void _dropDraft({bool keepRing = false}) {
    final d = _draft;
    _draft = null;
    if (d == null) return;
    d.recoveryKey.dispose();
    if (!keepRing) d.keyRing.dispose();
  }

  /// The system «Назад»: one step back. While a storage is being made or
  /// written («Готовим хранилище…») it does nothing; once it is ready there
  /// is no way back.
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
      case FirstRunStage.searchFailed:
        return WizardBack.confirmLeave;
      case FirstRunStage.secondDevice:
        if (!_listShown) return WizardBack.confirmLeave;
        target = null;
        _go(FirstRunStage.storages);
      case FirstRunStage.firstDeviceGone:
        _go(FirstRunStage.secondDevice);
      case FirstRunStage.startOver:
        _go(FirstRunStage.firstDeviceGone);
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
        if (!_listShown) return WizardBack.confirmLeave;
        _queue = [];
        queueTotal = 0;
        deferred.clear();
        _go(FirstRunStage.storages);
      case FirstRunStage.working:
      case FirstRunStage.done:
        return WizardBack.ignored;
    }
    return WizardBack.stepped;
  }

  /// «Начать заново» on the login screen, «Войти другим аккаунтом»: the
  /// session is logged out and a new login starts.
  @override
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

  /// The wizard is left before the end: the session is logged out and
  /// everything of the unfinished profile removed — but never a profile
  /// folder whose storage was published ([finishInterrupted] finishes it).
  Future<void> abandon() async {
    // A written profile is the user's storage: never logged out or removed
    // here; only the wizard's session is closed.
    _leaving = true;
    // Gone at once, before any wait: a search or creation in flight sees
    // it and makes nothing more ([_search]).
    final s = _session;
    _session = null;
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
      await _steps?.cancel();
      _steps = null;
      try {
        await s?.close();
      } on Object {
        // The profile's own client takes over the folder anyway.
      }
      return;
    }
    final id = _profileId;
    final sep = Platform.pathSeparator;
    final published =
        id != null && File('${_dir(id)}$sep$publishedMarker').existsSync();
    await _steps?.cancel();
    _steps = null;
    // Its ring is the draft's: wiped with it below.
    _published = null;
    // A published storage keeps its session: the profile is finished at
    // the next start with it.
    if (s != null) {
      await s.close(logOut: s.step is LoginReady && !published);
    }
    _dropDraft();
    _opened?.keys.dispose();
    _opened = null;
    _openedChat = null;
    _createdChat = null;
    _rebuiltChat = null;
    _deleteAsked.clear();
    createdHere = true;
    restricted = false;
    _listShown = false;
    target = null;
    keptChannel = null;
    startOverKeepsChannel = false;
    channels = const [];
    passwordStates.clear();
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
    if (id != null && !published) {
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
/// not list. Unmarked folders are never touched, and neither is a folder
/// whose storage was published ([FirstRun.publishedMarker]): its MK may be
/// the only copy (CRYPTO_SPEC.md 10); [finishInterrupted] lists it.
///
/// Its TDLib session is logged out of Telegram first ([telegram]), or it
/// stays in the account's devices as a dead «Mnemos» (stage 3 review, В8).
/// When that is not known (no network), the folder and its keys are kept,
/// still marked, for the next start; [wait]: for each step of a session.
Future<void> cleanupOrphans(
  String supportDir,
  ProfileList list,
  ProfileKeyStore keys, {
  required TelegramSessions telegram,
  Duration wait = const Duration(seconds: 5),
}) async {
  final sep = Platform.pathSeparator;
  final root = Directory('$supportDir${sep}profiles');
  if (!root.existsSync()) return;
  for (final e in root.listSync()) {
    if (e is! Directory) continue;
    final id = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (list.byId(id) != null) continue;
    if (!File('${e.path}$sep${FirstRun.unfinishedMarker}').existsSync()) {
      continue;
    }
    if (File('${e.path}$sep${FirstRun.publishedMarker}').existsSync()) {
      continue;
    }
    if (!await _logOutOrphan(e.path, id, keys, telegram, wait)) continue;
    crashPoint('first_run.cleanup.logged_out');
    await keys.deleteAll(id);
    await e.delete(recursive: true);
  }
}

/// Whether no session of the orphan [id] is left on the account: logged
/// out now, or it never logged in (stage 3 review, В8).
Future<bool> _logOutOrphan(
  String profileDir,
  String id,
  ProfileKeyStore keys,
  TelegramSessions telegram,
  Duration wait,
) async {
  final dir = '$profileDir${Platform.pathSeparator}tdlib';
  // Killed before TDLib started: no session.
  if (!Directory(dir).existsSync()) return true;
  final Uint8List key;
  try {
    key = await keys.tdlibKey(id);
  } on ProfileKeyMissing {
    // Without its key the session can never be opened, so never logged
    // out either: kept, the folder would stay forever.
    return true;
  } on Object catch (e) {
    // The key store cannot be read now: the next start tries again.
    debugPrint('orphan key: ${e.runtimeType}');
    return false;
  }
  TelegramSession? s;
  var closed = false;
  try {
    s = await telegram.start(dir, key);
    if (s.step is LoginStarting) {
      await s.steps.firstWhere((x) => x is! LoginStarting).timeout(wait);
    }
    switch (s.step) {
      // Logged in, or an earlier logout of it still running (TDLib goes on
      // with it after a restart): done once TDLib closes.
      case LoginReady() || LoginEnded():
        closed = true;
        return await s.logOut(timeout: wait);
      // Never logged in, or the account is one the build never works with
      // (its session is dropped without a request to it, INVARIANTS.md
      // #22).
      case LoginPhone() ||
          LoginCode() ||
          LoginPassword() ||
          LoginQr() ||
          LoginNeedsRegistration() ||
          LoginNeedsOfficialApp() ||
          LoginRefused():
        return true;
      // Not known (no network, TDLib not answering).
      case LoginStarting() || LoginCheckFailed() || LoginClosed():
        return false;
    }
  } on Object catch (e) {
    debugPrint('orphan logout: ${e.runtimeType}');
    return false;
  } finally {
    key.fillRange(0, key.length, 0);
    if (s != null && !closed) await s.close();
  }
}

/// ARCHITECTURE.md 10, CRYPTO_SPEC.md 10: a first run killed after its
/// storage's `keys.bin` was published, before the profile was listed. The
/// profile is finished from [FirstRun.publishedMarker] (its MK and TDLib
/// session are in place) and handed to [put]. Returns how many.
Future<int> finishInterrupted(
  String supportDir,
  ProfileList list,
  ProfileKeyStore keys,
  CryptoPrimitives crypto,
  Future<void> Function(ProfileRecord record) put,
) async {
  final sep = Platform.pathSeparator;
  final root = Directory('$supportDir${sep}profiles');
  if (!root.existsSync()) return 0;
  var n = 0;
  for (final e in root.listSync()) {
    if (e is! Directory) continue;
    final id = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (list.byId(id) != null) continue;
    final marker = File('${e.path}$sep${FirstRun.publishedMarker}');
    if (!marker.existsSync()) continue;
    // No MK of it in the key store at all (a support folder restored from
    // an old copy, the key store cleared): its key exists nowhere, nothing
    // is lost with the folder, and it would block the wipe forever (review
    // of PR 64, В7). A key store that cannot be read keeps it.
    try {
      if (!await keys.hasAnyMaster(id)) {
        await keys.deleteAll(id);
        await e.delete(recursive: true);
        continue;
      }
    } on Object catch (err) {
      debugPrint('first run of $id not finished: ${err.runtimeType}');
      continue;
    }
    final ProfileRecord record;
    try {
      final j = jsonDecode(await marker.readAsString()) as Map;
      final ring = await keys.loadMasters(id);
      if (ring == null) continue;
      ring.dispose();
      await keys.databaseKey(id, create: true);
      record = ProfileRecord(
        id: id,
        name: 'Mnemos',
        chatId: j['chat_id'] as int,
        storageId: hexDecode(j['storage_id'] as String),
        deviceId: crypto.randomBytes(16),
        userId: j['user_id'] as int,
        testDc: j['test_dc'] == true,
        loginKeys: AcceptedKeys(
          hash: hexDecode(j['keys_hash'] as String),
          keyVersion: j['key_version'] as int,
          flags: j['flags'] as int,
        ),
      );
    } on Object {
      // Unreadable: kept as it is (never its MK removed); the wipe stays
      // off and the settings say why (StoragePasswords.damagedSetup).
      debugPrint('first run of $id not finished: unreadable marker');
      continue;
    }
    await put(record);
    for (final m in const [
      FirstRun.publishedMarker,
      FirstRun.unfinishedMarker,
    ]) {
      try {
        await File('${e.path}$sep$m').delete();
      } on FileSystemException {
        // Gone already.
      }
    }
    n++;
  }
  return n;
}
