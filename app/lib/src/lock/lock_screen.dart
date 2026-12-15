// The lock over the whole app (requirements 8.5): while locked, the app's
// own screens are kept but offstage (out of view, input and semantics).

import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../core/core_providers.dart';
import '../providers.dart';
import 'app_lock.dart';
import 'lock_providers.dart';

/// Android: the screen went off (MainActivity's receiver).
const screenChannel = MethodChannel('io.github.notoboto.mnemos/screen');

/// Android: FLAG_SECURE (no screenshots, a blank app switcher picture).
const windowChannel = MethodChannel('io.github.notoboto.mnemos/window');

class LockGate extends ConsumerStatefulWidget {
  const LockGate({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<LockGate> createState() => _LockGateState();
}

class _LockGateState extends ConsumerState<LockGate> {
  late final AppLifecycleListener _life;
  AppLock? _lock;
  Object? _secure;
  Object? _recentsHidden;

  @override
  void initState() {
    super.initState();
    _life = AppLifecycleListener(
      onHide: () => _lock?.wentAway(),
      onShow: () {
        final m = ref.read(settingsStoreProvider).value('auto_lock_minutes');
        _lock?.cameBack(Duration(minutes: (m as int?) ?? 5));
      },
    );
    screenChannel.setMethodCallHandler((call) async {
      if (call.method == 'off' &&
          ref.read(settingsStoreProvider).value('lock_on_screen_off') == true) {
        _lock?.lock();
      }
      return null;
    });
  }

  @override
  void dispose() {
    _life.dispose();
    screenChannel.setMethodCallHandler(null);
    super.dispose();
  }

  void _applySecure(bool on) {
    if (_secure == on) return;
    _secure = on;
    if (ref.read(platformProvider) != UiPlatform.android) return;
    unawaited(
      windowChannel
          .invokeMethod<void>('setSecure', on)
          .catchError((Object _) {}),
    );
  }

  @override
  Widget build(BuildContext context) {
    final store = ref.watch(settingsStoreProvider);
    final async = ref.watch(appLockProvider);
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        _applySecure(store.value('secure_screen') == true);
        return switch (async) {
          AsyncData(value: final lock) => _gate(lock),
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

  Widget _gate(AppLock lock) {
    _lock = lock;
    return ListenableBuilder(
      listenable: lock,
      builder: (context, _) {
        _applyRecents(lock.enabled);
        return _stack(lock);
      },
    );
  }

  Widget _stack(AppLock lock) {
    return Stack(
      children: [
        Offstage(
          offstage: lock.locked,
          child: TickerMode(enabled: !lock.locked, child: widget.child),
        ),
        // Its own navigator: the lock screen's dialogs and text
        // selection need one, and the app's navigator stays hidden.
        if (lock.locked)
          Navigator(
            key: const ValueKey('lock-navigator'),
            onGenerateRoute: (_) =>
                MaterialPageRoute<void>(builder: (_) => LockScreen(lock: lock)),
          ),
      ],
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

  AppLock get lock => widget.lock;

  @override
  void initState() {
    super.initState();
    _startTick();
  }

  @override
  void dispose() {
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
    final r = await lock.unlock(secret);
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
                      errorText: waiting
                          ? l.lkWait(_duration(l, pause))
                          : _error,
                      errorMaxLines: 4,
                    ),
                    onSubmitted: (_) => _submit(),
                  ),
                  if (left != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      l.lkWipeWarning(left),
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                  ],
                  const SizedBox(height: 16),
                  FilledButton(
                    key: const ValueKey('lock-unlock'),
                    onPressed: waiting || lock.checking ? null : _submit,
                    child: lock.checking
                        ? Text(l.lkChecking)
                        : Text(l.lkUnlock),
                  ),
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
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => const _ForgotDialog(),
    );
    if (ok == true) {
      await lock.unlockByStoragePassword();
      await lock.remove();
    }
  }

  static String _duration(MnemosL10n l, Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return m > 0 ? '$m:${s.toString().padLeft(2, '0')}' : l.lkSeconds(s);
  }
}

/// «Забыли PIN?»: the storage password of the default profile, checked
/// against its current `keys.bin`.
class _ForgotDialog extends ConsumerStatefulWidget {
  const _ForgotDialog();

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
    final pw = Uint8List.fromList(utf8.encode(_field.text));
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
      if (open == null) {
        error = l.lkForgotUnavailable;
      } else if (!await open.profile.checkPassword(pw)) {
        error = l.lkForgotWrong;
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
          TextField(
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
        ],
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context, false),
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
