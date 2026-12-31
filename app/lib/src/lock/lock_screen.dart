// The lock over the whole app (requirements 8.5): while locked, the app's
// own screens are kept but offstage (out of view, input and semantics).

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_core/mnemos_core.dart' show passwordBytes;
import 'package:mnemos_ui/mnemos_ui.dart';

import '../core/core_providers.dart';
import '../first_run/first_run_providers.dart' show profileOpenerProvider;
import '../providers.dart';
import '../security/recovery_key_state.dart'
    show readStoragePasswordsWith, storagePasswordsProvider;
import 'app_lock.dart';
import 'app_lock_screen.dart';
import 'biometric.dart';
import 'lock_providers.dart';
import 'outside_app.dart';
import 'secret_screen.dart';
import '../system_ui.dart';

/// Android: the screen went off (MainActivity's receiver); Windows: the
/// session was locked (Win+L, the runner's WTS notification).
const screenChannel = MethodChannel('io.github.notoboto.mnemos/screen');

/// Android: FLAG_SECURE (no screenshots, a blank app switcher picture);
/// Windows: the window left out of captures (setSecure only).
const windowChannel = MethodChannel('io.github.notoboto.mnemos/window');

/// The system «Назад» while locked: it must not reach the hidden app's
/// router (review). Registered before the router's own back dispatcher
/// ([ensure] from `MnemosApp.build`), so it is asked first.
final class LockBackGuard with WidgetsBindingObserver {
  LockBackGuard._();
  static final instance = LockBackGuard._();
  static bool _added = false;

  static void ensure() {
    if (_added) return;
    _added = true;
    WidgetsBinding.instance.addObserver(instance);
  }

  AppLock? lock;
  final navigatorKey = GlobalKey<NavigatorState>();

  @override
  Future<bool> didPopRoute() async {
    if (lock?.locked != true) return false;
    // A dialog of the lock screen closes; nothing else happens.
    await navigatorKey.currentState?.maybePop();
    return true;
  }
}

/// How long the app may be away before it locks: [setting], or at least
/// [LockGate.outsideGrace] when it left for a system screen of Mnemos (file
/// picker, camera, print). Such a screen is not leaving the app, but it
/// does not turn auto-lock off either (review).
Duration autoLockAfter(Duration setting, {required bool outside}) =>
    outside && setting < LockGate.outsideGrace
    ? LockGate.outsideGrace
    : setting;

class LockGate extends ConsumerStatefulWidget {
  const LockGate({super.key, required this.child});
  final Widget child;

  /// How long a system screen opened by Mnemos may stay open before the
  /// lock counts it as leaving (phone) or idle (PC).
  static const outsideGrace = Duration(minutes: 30);

  @override
  ConsumerState<LockGate> createState() => _LockGateState();
}

class _LockGateState extends ConsumerState<LockGate> {
  late final AppLifecycleListener _life;
  AppLock? _lock;
  Object? _recentsHidden;

  /// The app is leaving the screen while the lock is on: a plain cover is
  /// drawn, so the app switcher's picture shows it (requirements 8.5).
  bool _covered = false;

  void _cover(bool on) {
    if (_covered == on) return;
    if (on && _lock?.enabled != true) return;
    setState(() => _covered = on);
  }

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
    final platform = ref.read(platformProvider);
    if (platform == UiPlatform.android || platform == UiPlatform.windows) {
      SecureWindow.instance.sink = (on) => unawaited(
        windowChannel
            .invokeMethod<void>('setSecure', on)
            .catchError((Object _) {}),
      );
    }
    _life = AppLifecycleListener(
      onInactive: () => _cover(true),
      onResume: () => _cover(false),
      onHide: () {
        _cover(true);
        _awayOutside = OutsideApp.active;
        _lock?.wentAway();
      },
      onShow: () {
        final m = ref.read(settingsStoreProvider).value('auto_lock_minutes');
        final after = autoLockAfter(
          Duration(minutes: (m as int?) ?? 1),
          outside: _awayOutside,
        );
        _awayOutside = false;
        _lock?.cameBack(after);
      },
    );
    if (platform == UiPlatform.windows ||
        platform == UiPlatform.linux ||
        platform == UiPlatform.macos) {
      _idle = Timer.periodic(idleTick, (_) => _idleTick());
    }
    screenChannel.setMethodCallHandler((call) async {
      if (call.method == 'off' &&
          ref.read(settingsStoreProvider).value('lock_on_screen_off') == true) {
        _lock?.lock();
      }
      return null;
    });
  }

  /// The wipe needs both the setting and the confirmed N: turning the
  /// setting off or changing N drops the confirmation (review: a later
  /// import must not turn it back on, nor lower N).
  void _checkWipe(SettingsStore store, AppLock lock) {
    final n = lock.wipeArmedLimit;
    if (n == null) return;
    if (store.value('wipe_after_failures') == true &&
        store.value('wipe_attempts') == n) {
      return;
    }
    // Not during the build: the lock and the store notify.
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (lock.wipeArmedLimit == null) return;
      await lock.disarmWipe();
      if (store.value('wipe_after_failures') == true) {
        await store.set('wipe_after_failures', false).catchError((Object _) {});
      }
    });
  }

  bool _resuming = false;

  /// A wipe turned off for a storage without a password comes back on once
  /// every storage has one, and the user is told (owner's decision 1б on
  /// the review of PR 64, В5). Never while the lock is closed: at a start
  /// after a process killed between «Защитить» and this, the wipe comes
  /// back only once the user unlocks, with the hint (owner's decision 3б
  /// of 18.12.2026); until then wrong tries wipe nothing. After «Защитить»
  /// in the same run the app is open, so nothing waits.
  void _wipeBack() {
    final lock = _lock;
    if (lock == null || _resuming || !mounted) return;
    if (lock.wipeSuspendedLimit == null) return _tellWipeBack();
    // The gate's builder calls again when the lock opens.
    if (lock.locked) return;
    _resuming = true;
    unawaited(
      resumeWipeIfAllowed(
            lock,
            ref.read(settingsStoreProvider),
            () => readStoragePasswordsWith(ref.read),
          )
          .catchError((Object e) {
            debugPrint('wipe not turned back on: ${e.runtimeType}');
            return false;
          })
          .whenComplete(() {
            _resuming = false;
            _tellWipeBack();
          }),
    );
  }

  /// «Стирание после N ошибок снова включено», once the app is open; the
  /// notice is kept until then.
  void _tellWipeBack() {
    final lock = _lock;
    final n = lock?.wipeResumedNotice;
    if (lock == null || n == null || lock.locked || !mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.replaceSnackBar(
      SnackBar(
        key: const ValueKey('wipe-resumed'),
        content: Text(MnemosL10n.of(context).wpResumed(n)),
      ),
    );
    unawaited(lock.wipeResumedSeen().catchError((Object _) {}));
  }

  /// PC: locks after `idle_lock_minutes` without mouse or keyboard
  /// (requirements 8.5). Counted in ticks, not by the clock.
  static const idleTick = Duration(seconds: 15);
  bool _awayOutside = false;
  Timer? _idle;
  int _idleTicks = 0;

  void _active() => _idleTicks = 0;

  void _idleTick() {
    final lock = _lock;
    if (lock == null || !lock.enabled || lock.locked) {
      _idleTicks = 0;
      return;
    }
    _idleTicks++;
    final m = ref.read(settingsStoreProvider).value('idle_lock_minutes');
    final minutes = (m as int?) ?? 5;
    // 0 is «Не блокировать».
    if (minutes <= 0) {
      _idleTicks = 0;
      return;
    }
    var limit = Duration(minutes: minutes);
    // A native dialog of Mnemos takes the mouse and keys (review).
    if (OutsideApp.active && limit < LockGate.outsideGrace) {
      limit = LockGate.outsideGrace;
    }
    if (idleTick * _idleTicks >= limit) {
      _idleTicks = 0;
      lock.lock();
    }
  }

  bool _onKey(KeyEvent _) {
    _active();
    return false;
  }

  @override
  void dispose() {
    _idle?.cancel();
    HardwareKeyboard.instance.removeHandler(_onKey);
    _life.dispose();
    screenChannel.setMethodCallHandler(null);
    SecureWindow.instance.sink = null;
    if (LockBackGuard.instance.lock == _lock) {
      LockBackGuard.instance.lock = null;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final store = ref.watch(settingsStoreProvider);
    final async = ref.watch(appLockProvider);
    ref.listen(storagePasswordsProvider, (_, _) => _wipeBack());
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        // «Защита экрана» is a phone setting; screens with secrets are
        // protected on every platform (secret_screen.dart).
        SecureWindow.instance.setting =
            ref.read(platformProvider) == UiPlatform.android &&
            store.value('secure_screen') == true;
        return switch (async) {
          AsyncData(value: final lock) => _gate(store, lock),
          AsyncError() => _LockFailed(
            onRetry: () => ref.invalidate(appLockProvider),
          ),
          // Nothing shown until the lock's state is known.
          _ => ColoredBox(color: Theme.of(context).colorScheme.surface),
        };
      },
    );
  }

  void _applyRecents(bool hidden) {
    if (_recentsHidden == hidden) return;
    _recentsHidden = hidden;
    if (ref.read(platformProvider) != UiPlatform.android) return;
    unawaited(
      windowChannel
          .invokeMethod<void>('setRecentsHidden', hidden)
          .catchError((Object _) {}),
    );
  }

  Widget _gate(SettingsStore store, AppLock lock) {
    _lock = lock;
    // The lock screen is the first screen (the splash goes).
    if (lock.locked) SplashRelease.ready();
    LockBackGuard.instance.lock = lock;
    _checkWipe(store, lock);
    return ListenableBuilder(
      listenable: lock,
      builder: (context, _) {
        _applyRecents(lock.enabled);
        if (lock.wipeSuspendedLimit != null || lock.wipeResumedNotice != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) => _wipeBack());
        }
        return _stack(lock);
      },
    );
  }

  Widget _stack(AppLock lock) {
    final cover = lock.locked || lock.wiped || lock.reset;
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => _active(),
      onPointerHover: (_) => _active(),
      onPointerMove: (_) => _active(),
      onPointerSignal: (_) => _active(),
      child: Stack(
        children: [
          Offstage(
            offstage: cover,
            child: TickerMode(
              enabled: !cover,
              // No focus may stay in the hidden app (keys, shortcuts).
              child: ExcludeFocus(excluding: cover, child: widget.child),
            ),
          ),
          // Its own navigator (the lock screen's dialogs and text selection
          // need one) and its own messenger: the hidden app's snack bars do
          // not show over the lock (review).
          if (_covered && !cover)
            Positioned.fill(
              child: ColoredBox(
                key: const ValueKey('lock-cover'),
                color: Theme.of(context).colorScheme.surface,
                child: Center(
                  child: Icon(
                    Icons.lock_outline,
                    size: 48,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
              ),
            ),
          if (cover)
            ScaffoldMessenger(
              child: Navigator(
                key: LockBackGuard.instance.navigatorKey,
                onGenerateRoute: (_) => MaterialPageRoute<void>(
                  builder: (_) => lock.wiped
                      ? _WipedNotice(lock: lock)
                      : lock.reset
                      ? _ResetNotice(lock: lock)
                      : SecretScreen(child: LockScreen(lock: lock)),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// After «Забыли PIN?»: the lock is off; a new PIN or password now, or
/// later in the settings.
class _ResetNotice extends StatelessWidget {
  const _ResetNotice({required this.lock});
  final AppLock lock;

  Future<void> _set(BuildContext context, LockKind kind) async {
    if (await setLockSecret(context, lock, kind)) lock.resetSeen();
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return Scaffold(
      key: const ValueKey('lock-reset'),
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Icon(
                    Icons.lock_open,
                    size: 48,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  const SizedBox(height: 16),
                  Text(l.lkResetDone, textAlign: TextAlign.center),
                  const SizedBox(height: 24),
                  FilledButton(
                    key: const ValueKey('lock-reset-pin'),
                    onPressed: () => _set(context, LockKind.pin),
                    child: Text(l.alSetPin),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton(
                    key: const ValueKey('lock-reset-password'),
                    onPressed: () => _set(context, LockKind.password),
                    child: Text(l.alSetPassword),
                  ),
                  const SizedBox(height: 8),
                  TextButton(
                    key: const ValueKey('lock-reset-later'),
                    onPressed: lock.resetSeen,
                    child: Text(l.lkResetLater),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// After a wipe: what happened and what is left (requirements 8.5).
class _WipedNotice extends StatelessWidget {
  const _WipedNotice({required this.lock});
  final AppLock lock;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return Scaffold(
      key: const ValueKey('lock-wiped'),
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(l.lkWiped, textAlign: TextAlign.center),
                  const SizedBox(height: 24),
                  FilledButton(
                    key: const ValueKey('lock-wiped-ok'),
                    onPressed: lock.wipeSeen,
                    child: Text(l.frNext),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _LockFailed extends StatelessWidget {
  const _LockFailed({required this.onRetry});
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(l.lkTitle, style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 16),
            FilledButton(onPressed: onRetry, child: Text(l.frRetry)),
          ],
        ),
      ),
    );
  }
}

class LockScreen extends ConsumerStatefulWidget {
  const LockScreen({super.key, required this.lock});
  final AppLock lock;

  @override
  ConsumerState<LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends ConsumerState<LockScreen> {
  final _field = TextEditingController();
  final _focus = FocusNode();
  String? _error;
  Timer? _tick;
  AppLifecycleListener? _life;

  /// The one automatic prompt was shown.
  bool _autoDone = false;

  AppLock get lock => widget.lock;

  @override
  void initState() {
    super.initState();
    _startTick();
    // One automatic prompt per lock screen, when the app is in front (the
    // lock often comes as the screen goes off: the prompt then waits for
    // the return). After «Отмена» or an error the PIN is asked, and the
    // prompt only comes back by the button (no prompt in a loop).
    _life = AppLifecycleListener(onResume: _auto);
    WidgetsBinding.instance.addPostFrameCallback((_) => _auto());
  }

  void _auto() {
    if (!mounted || _autoDone || !lock.bioEnabled || !lock.locked) return;
    // Null: not reported yet (the native side refuses with «not now»
    // anyway if the app is not in front).
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != null && state != AppLifecycleState.resumed) return;
    _autoDone = true;
    _bio();
  }

  Future<void> _bio() async {
    final l = MnemosL10n.of(context);
    if (!lock.bioEnabled || lock.checking || lock.bioPending) return;
    try {
      await lock.unlockByBio((title: l.lkBioPrompt, cancel: l.lkBioUsePin));
    } on BioFailure catch (e) {
      if (kDebugMode) debugPrint('mnemos.bio: ${e.kind.name}');
      if (!mounted) return;
      // Nothing was shown: the next return to the app asks again.
      if (e.kind == BioFailureKind.notNow) {
        _autoDone = false;
        return;
      }
      setState(() {
        _error = switch (e.kind) {
          BioFailureKind.cancel || BioFailureKind.notNow => _error,
          BioFailureKind.lockout => l.lkBioLockout,
          BioFailureKind.invalidated => l.lkBioInvalidated,
          BioFailureKind.unavailable || BioFailureKind.failed => l.lkBioFailed,
        };
      });
      _focus.requestFocus();
    } on Object catch (e) {
      // The type only: never a value.
      if (kDebugMode) debugPrint('mnemos.bio: ${e.runtimeType}');
      if (mounted) setState(() => _error = l.lkBioFailed);
    }
  }

  @override
  void dispose() {
    _life?.dispose();
    _tick?.cancel();
    _field.clear();
    _field.dispose();
    _focus.dispose();
    super.dispose();
  }

  /// Redraws the pause countdown each second while one runs.
  void _startTick() {
    _tick?.cancel();
    if (lock.remainingPause == Duration.zero) return;
    _tick = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) return t.cancel();
      setState(() {});
      if (lock.remainingPause == Duration.zero) {
        t.cancel();
        _error = null;
      }
    });
  }

  Future<void> _submit() async {
    final l = MnemosL10n.of(context);
    if (_field.text.isEmpty || lock.checking) return;
    final secret = Uint8List.fromList(utf8.encode(_field.text));
    _field.clear();
    UnlockResult r;
    try {
      r = await lock.unlock(secret);
    } on Object {
      // A store or wipe failure: the lock stays closed, and says so.
      if (!mounted) return;
      setState(() => _error = l.frOther);
      return;
    }
    if (!mounted) return;
    setState(() {
      _error = switch (r) {
        Unlocked() => null,
        WrongSecret(:final failures) => l.lkWrong(failures),
        WaitBeforeTry() => null,
        DataWiped() => l.lkWiped,
      };
    });
    _startTick();
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final theme = Theme.of(context);
    final pin = lock.kind == LockKind.pin;
    final pause = lock.remainingPause;
    final left = lock.triesBeforeWipe;
    final waiting = pause > Duration.zero;
    return Scaffold(
      key: const ValueKey('lock-screen'),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 360),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Icon(
                    Icons.lock_outline,
                    size: 48,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(height: 16),
                  Text(
                    l.lkTitle,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleLarge,
                  ),
                  const SizedBox(height: 24),
                  // One notice for wrong attempts (designer's review): the
                  // pause is «waiting», not red (requirements 8.1); the wipe
                  // warning goes into it.
                  if (_notice(l, waiting, pause, left) case final n?) ...[
                    n,
                    const SizedBox(height: 16),
                  ],
                  TextField(
                    key: const ValueKey('lock-field'),
                    controller: _field,
                    focusNode: _focus,
                    autofocus: true,
                    obscureText: true,
                    enabled: !waiting && !lock.checking,
                    keyboardType: pin
                        ? TextInputType.number
                        : TextInputType.visiblePassword,
                    inputFormatters: pin
                        ? [FilteringTextInputFormatter.digitsOnly]
                        : null,
                    enableSuggestions: false,
                    autocorrect: false,
                    decoration: InputDecoration(
                      labelText: pin ? l.lkPin : l.lkPassword,
                      border: const OutlineInputBorder(),
                    ),
                    onSubmitted: (_) => _submit(),
                  ),
                  const SizedBox(height: 16),
                  FilledButton(
                    key: const ValueKey('lock-unlock'),
                    onPressed: waiting || lock.checking ? null : _submit,
                    child: lock.checking
                        ? Text(l.lkChecking)
                        : Text(l.lkUnlock),
                  ),
                  if (lock.bioEnabled) ...[
                    const SizedBox(height: 8),
                    OutlinedButton.icon(
                      key: const ValueKey('lock-bio'),
                      onPressed: lock.checking || lock.bioPending ? null : _bio,
                      icon: const Icon(Icons.fingerprint),
                      label: Text(l.lkBio),
                    ),
                  ],
                  const SizedBox(height: 8),
                  TextButton(
                    key: const ValueKey('lock-forgot'),
                    onPressed: () => _forgot(context),
                    child: Text(l.lkForgot),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _forgot(BuildContext context) async {
    await showDialog<bool>(
      context: context,
      builder: (_) => SecretScreen(child: _ForgotDialog(lock: lock)),
    );
    if (mounted) setState(_startTick);
  }

  Widget? _notice(MnemosL10n l, bool waiting, Duration pause, int? left) {
    final wipe = left == null ? null : l.lkWipeWarning(left);
    // The designer's final package: a pause is «waiting» with the tries
    // left; the last try before the wipe is a pause and a risk together.
    if (waiting) {
      final time = _duration(l, pause);
      return SeverityBanner(
        key: const ValueKey('lock-notice'),
        severity: left == 1 ? Severity.risk : Severity.waiting,
        countdown: true,
        text: left == null
            ? l.lkWait(time)
            : left == 1
            ? l.lkRetryLast(time)
            : l.lkRetryLeft(left, time),
      );
    }
    final text = _error ?? wipe;
    if (text == null) return null;
    return SeverityBanner(
      key: const ValueKey('lock-notice'),
      severity: _error != null ? Severity.error : Severity.risk,
      text: wipe != null && text != wipe ? '$text $wipe' : text,
    );
  }

  static String _duration(MnemosL10n l, Duration d) => pauseText(l, d);
}

/// A pause before the next try: «1:30» or «45 с».
String pauseText(MnemosL10n l, Duration d) {
  final m = d.inMinutes;
  final s = d.inSeconds % 60;
  return m > 0 ? '$m:${s.toString().padLeft(2, '0')}' : l.lkSeconds(s);
}

/// «Забыли PIN?»: the storage password of the default profile, checked
/// against its current `keys.bin`.
class _ForgotDialog extends ConsumerStatefulWidget {
  const _ForgotDialog({required this.lock});
  final AppLock lock;

  @override
  ConsumerState<_ForgotDialog> createState() => _ForgotDialogState();
}

class _ForgotDialogState extends ConsumerState<_ForgotDialog> {
  final _field = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _field.clear();
    _field.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    final l = MnemosL10n.of(context);
    if (_field.text.isEmpty || _busy) return;
    // CRYPTO-4.1-a: the storage password, NFKC, then UTF-8.
    final pw = passwordBytes(_field.text);
    _field.clear();
    setState(() {
      _busy = true;
      _error = null;
    });
    String? error;
    try {
      final list = await ref.read(profilesProvider.future);
      final id = list.defaultId;
      final sessions = await ref.read(sessionsProvider.future);
      final open = id == null ? null : sessions[id];
      final record = id == null ? null : list.byId(id);
      // A strict profile is closed under the lock: its password is
      // checked against the channel's keys.bin (review of 4d-3).
      final opener = open == null && (record?.strict ?? false)
          ? await ref.read(profileOpenerProvider.future)
          : null;
      if (open == null && opener == null) {
        error = l.lkForgotUnavailable;
      } else {
        // Counted like a wrong PIN: the same pauses and wipe (review).
        final r = await widget.lock.unlockByStoragePassword(
          () =>
              (open != null
                      ? open.profile.checkPassword(pw)
                      : opener!.checkStrict(record!, pw))
                  .timeout(const Duration(seconds: 30)),
        );
        error = switch (r) {
          Unlocked() || DataWiped() => null,
          WrongSecret() => l.lkForgotWrong,
          WaitBeforeTry(:final remaining) => l.lkWait(
            _LockScreenState._duration(l, remaining),
          ),
        };
      }
    } on Object {
      error = l.lkForgotUnavailable;
    } finally {
      pw.fillRange(0, pw.length, 0);
    }
    if (!mounted) return;
    if (error == null) {
      Navigator.pop(context, true);
      return;
    }
    setState(() {
      _busy = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final list = ref.watch(profilesProvider).value;
    final name = list?.byId(list.defaultId ?? '')?.name ?? '';
    return AlertDialog(
      title: Text(l.lkForgotTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l.lkForgotText(name)),
          const SizedBox(height: 16),
          LiveRegion.field(
            text: _error,
            child: TextField(
              key: const ValueKey('forgot-field'),
              controller: _field,
              obscureText: true,
              autofocus: true,
              enabled: !_busy,
              enableSuggestions: false,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: l.lkStoragePassword,
                border: const OutlineInputBorder(),
                errorText: _error,
                errorMaxLines: 3,
              ),
              onSubmitted: (_) => _check(),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          // Always: a check without a network may take its time.
          onPressed: () => Navigator.pop(context, false),
          child: Text(l.cancel),
        ),
        FilledButton(
          key: const ValueKey('forgot-reset'),
          onPressed: _busy ? null : _check,
          child: Text(_busy ? l.lkChecking : l.lkReset),
        ),
      ],
    );
  }
}
