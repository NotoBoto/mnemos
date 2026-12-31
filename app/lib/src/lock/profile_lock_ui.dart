// The profile lock in the app (requirements 8.5; notes question 11): the
// screen of a profile closed by its own PIN or password, and its setting
// in «Замок приложения».

import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../core/core_providers.dart';
import '../core/profile_switcher.dart';
import '../core/profiles.dart';
import '../first_run/first_run_providers.dart' show profileOpenerProvider;
import 'app_lock.dart';
import 'app_lock_screen.dart' show NewSecretDialog;
import 'lock_providers.dart';
import 'lock_screen.dart' show pauseText;
import 'profile_lock.dart';
import 'secret_screen.dart';

/// A profile closed by its PIN or password. Wrong tries count like a
/// wrong app PIN; «Забыли?» takes the profile's storage password and turns
/// the profile lock off.
class ProfilePinScreen extends ConsumerStatefulWidget {
  const ProfilePinScreen({
    super.key,
    required this.profile,
    required this.locks,
  });
  final ProfileRecord profile;
  final ProfileLocks locks;

  @override
  ConsumerState<ProfilePinScreen> createState() => _ProfilePinScreenState();
}

class _ProfilePinScreenState extends ConsumerState<ProfilePinScreen> {
  final _field = TextEditingController();
  bool _busy = false;
  bool _forgot = false;
  String? _error;

  @override
  void dispose() {
    _field
      ..clear()
      ..dispose();
    super.dispose();
  }

  Future<void> _open() async {
    if (_busy || _field.text.isEmpty) return;
    final l = MnemosL10n.of(context);
    final id = widget.profile.id;
    final secret = Uint8List.fromList(utf8.encode(_field.text));
    _field.clear();
    final forgot = _forgot;
    setState(() {
      _busy = true;
      _error = null;
    });
    String? error;
    try {
      final lock = await ref.read(appLockProvider.future);
      final sessions = await ref.read(sessionsProvider.future);
      final opener = await ref.read(profileOpenerProvider.future);
      final r = await lock.checkStorageSecret(() {
        if (!forgot) {
          return widget.locks.matches(id, Uint8List.fromList(secret));
        }
        // Checked by the open profile, or else against the channel's
        // keys.bin (the profile could not open: review).
        final open = sessions[id];
        final Future<bool> check;
        if (open != null) {
          check = open.profile.checkPassword(Uint8List.fromList(secret));
        } else if (opener != null) {
          check = opener.checkStrict(
            widget.profile,
            Uint8List.fromList(secret),
          );
        } else {
          throw StateError('the profile is not open');
        }
        return check.timeout(const Duration(seconds: 30));
      });
      switch (r) {
        case Unlocked():
          if (forgot) {
            // Forgotten: the lock goes; a new one in «Замок приложения».
            await widget.locks.remove(id);
          }
          widget.locks.opened(id);
        case WrongSecret(:final failures):
          error = forgot ? l.lkForgotWrong : l.lkWrong(failures);
        case WaitBeforeTry(:final remaining):
          error = l.lkWait(pauseText(l, remaining));
        case DataWiped():
          break;
      }
    } on Object {
      error = forgot ? l.lkForgotUnavailable : l.frNetwork;
    } finally {
      secret.fillRange(0, secret.length, 0);
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final pin = widget.locks.kindOf(widget.profile.id) == LockKind.pin;
    final field = TextField(
      key: const ValueKey('profile-pin-field'),
      controller: _field,
      obscureText: true,
      autocorrect: false,
      enableSuggestions: false,
      autofocus: true,
      enabled: !_busy,
      keyboardType: pin && !_forgot ? TextInputType.number : null,
      inputFormatters: pin && !_forgot
          ? [FilteringTextInputFormatter.digitsOnly]
          : null,
      decoration: InputDecoration(
        labelText: _forgot
            ? l.pfStorePassword
            : (pin ? l.pfLockPinField : l.pfLockPasswordField),
        errorText: _error,
        errorMaxLines: 3,
      ),
      onSubmitted: (_) => _open(),
    );
    return SecretScreen(
      child: Scaffold(
        key: const ValueKey('profile-pin'),
        appBar: AppBar(actions: const [ProfileAvatar()]),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: ListView(
              shrinkWrap: true,
              padding: const EdgeInsets.all(24),
              children: [
                const Icon(Icons.lock_outline, size: 48),
                const SizedBox(height: 16),
                Semantics(
                  header: true,
                  child: Text(
                    l.pfLockedTitle(widget.profile.name),
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  _forgot ? l.pfLockForgotText : l.pfLockScreenText,
                  textAlign: TextAlign.center,
                ),
                // Counted with the app lock: the wipe is said here too.
                if (ref.watch(appLockProvider).value?.triesBeforeWipe
                    case final left?) ...[
                  const SizedBox(height: 8),
                  Text(
                    key: const ValueKey('profile-pin-wipe'),
                    l.lkWipeWarning(left),
                    textAlign: TextAlign.center,
                  ),
                ],
                const SizedBox(height: 16),
                LiveRegion.field(text: _error, child: field),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton(
                    key: const ValueKey('profile-pin-forgot'),
                    onPressed: _busy
                        ? null
                        : () => setState(() {
                            _forgot = !_forgot;
                            _field.clear();
                            _error = null;
                          }),
                    child: Text(_forgot ? l.pfLockUseOwn : l.lkForgot),
                  ),
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: FilledButton(
                    key: const ValueKey('profile-pin-open'),
                    onPressed: _busy ? null : _open,
                    child: _busy
                        ? SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              semanticsLabel: l.pfUnlocking,
                            ),
                          )
                        : Text(l.pfUnlock),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// «Замок профиля» of the current profile, in «Замок приложения». Not for
/// a strict profile: its storage password asks already.
class ProfileLockTile extends ConsumerWidget {
  const ProfileLockTile({super.key, required this.profile});
  final ProfileRecord profile;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = MnemosL10n.of(context);
    final locks = ref.watch(profileLocksProvider).value;
    if (locks == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: locks,
      builder: (context, _) {
        final kind = locks.kindOf(profile.id);
        final strict = profile.strict;
        return ListTile(
          key: const ValueKey('pf-lock'),
          leading: const Icon(Icons.pin_outlined),
          title: Text(l.pfLock),
          subtitle: Text(
            strict
                ? l.pfLockStrict
                : switch (kind) {
                    null => l.pfLockOffText,
                    LockKind.pin => l.pfLockOnPin,
                    LockKind.password => l.pfLockOnPassword,
                  },
          ),
          enabled: !strict,
          onTap: strict
              ? null
              : () => kind == null
                    ? _turnOn(context, locks)
                    : _turnOff(context, ref, locks, kind),
        );
      },
    );
  }

  Future<void> _turnOn(BuildContext context, ProfileLocks locks) async {
    final l = MnemosL10n.of(context);
    final kind = await showDialog<LockKind>(
      context: context,
      builder: (c) => SimpleDialog(
        title: Text(l.pfLockChoose(profile.name)),
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Text(l.pfLockText),
          ),
          SimpleDialogOption(
            key: const ValueKey('pf-lock-pin'),
            onPressed: () => Navigator.pop(c, LockKind.pin),
            child: Text(l.alSetPin),
          ),
          SimpleDialogOption(
            key: const ValueKey('pf-lock-password'),
            onPressed: () => Navigator.pop(c, LockKind.password),
            child: Text(l.pfLockSetPassword),
          ),
        ],
      ),
    );
    if (kind == null || !context.mounted) return;
    final secret = await showDialog<Uint8List>(
      context: context,
      builder: (_) => SecretScreen(child: NewSecretDialog(kind: kind)),
    );
    if (secret == null || !context.mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    try {
      await locks.set(profile.id, kind, secret);
    } on Object {
      messenger.replaceSnackBar(SnackBar(content: Text(l.pfLockFailed)));
    }
  }

  /// Off: the current PIN or password first (counted).
  Future<void> _turnOff(
    BuildContext context,
    WidgetRef ref,
    ProfileLocks locks,
    LockKind kind,
  ) async {
    final l = MnemosL10n.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final secret = await showDialog<Uint8List>(
      context: context,
      builder: (_) => SecretScreen(child: _CurrentSecretDialog(kind: kind)),
    );
    if (secret == null) return;
    final lock = await ref.read(appLockProvider.future);
    String? error;
    try {
      final r = await lock.checkStorageSecret(
        () => locks.matches(profile.id, Uint8List.fromList(secret)),
      );
      switch (r) {
        case Unlocked():
          await locks.remove(profile.id);
        case WrongSecret(:final failures):
          error = l.lkWrong(failures);
        case WaitBeforeTry(:final remaining):
          error = l.lkWait(pauseText(l, remaining));
        case DataWiped():
          break;
      }
    } on Object {
      error = l.pfLockFailed;
    } finally {
      secret.fillRange(0, secret.length, 0);
    }
    if (error != null) {
      messenger.replaceSnackBar(SnackBar(content: Text(error)));
    }
  }
}

/// The current profile PIN or password, before turning the lock off.
class _CurrentSecretDialog extends StatefulWidget {
  const _CurrentSecretDialog({required this.kind});
  final LockKind kind;

  @override
  State<_CurrentSecretDialog> createState() => _CurrentSecretDialogState();
}

class _CurrentSecretDialogState extends State<_CurrentSecretDialog> {
  final _field = TextEditingController();

  @override
  void dispose() {
    _field
      ..clear()
      ..dispose();
    super.dispose();
  }

  void _ok() {
    if (_field.text.isEmpty) return;
    final bytes = Uint8List.fromList(utf8.encode(_field.text));
    _field.clear();
    Navigator.pop(context, bytes);
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final pin = widget.kind == LockKind.pin;
    return AlertDialog(
      title: Text(l.pfLockOffTitle),
      content: TextField(
        key: const ValueKey('pf-lock-current'),
        controller: _field,
        obscureText: true,
        autofocus: true,
        autocorrect: false,
        enableSuggestions: false,
        keyboardType: pin ? TextInputType.number : null,
        inputFormatters: pin ? [FilteringTextInputFormatter.digitsOnly] : null,
        decoration: InputDecoration(
          labelText: pin ? l.pfLockPinField : l.pfLockPasswordField,
        ),
        onSubmitted: (_) => _ok(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l.cancel),
        ),
        FilledButton(
          key: const ValueKey('pf-lock-current-ok'),
          onPressed: _ok,
          child: Text(l.pfLockOff),
        ),
      ],
    );
  }
}
