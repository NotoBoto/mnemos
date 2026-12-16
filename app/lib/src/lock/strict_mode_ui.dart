// The strict mode in the app (requirements 8.5): the screen of a locked
// strict profile and the switch in «Замок приложения».

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../core/core_providers.dart';
import '../core/profile_switcher.dart';
import '../core/profiles.dart';
import '../core/strict_mode.dart';
import '../first_run/first_run_providers.dart';
import '../security/key_changes.dart';
import 'app_lock.dart';
import 'lock_providers.dart';
import 'lock_screen.dart' show pauseText;

/// A strict profile is locked: its storage password opens it. Wrong tries
/// count like a wrong PIN (the same pauses and wipe).
class ProfileUnlockScreen extends ConsumerStatefulWidget {
  const ProfileUnlockScreen({super.key, required this.profile});
  final ProfileRecord profile;

  @override
  ConsumerState<ProfileUnlockScreen> createState() =>
      _ProfileUnlockScreenState();
}

class _ProfileUnlockScreenState extends ConsumerState<ProfileUnlockScreen> {
  final _field = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    if (_busy || _field.text.isEmpty) return;
    final l = MnemosL10n.of(context);
    final password = Uint8List.fromList(utf8.encode(_field.text));
    _field.clear();
    setState(() {
      _busy = true;
      _error = null;
    });
    String? error;
    try {
      final lock = await ref.read(appLockProvider.future);
      final r = await lock.checkStorageSecret(
        () => unlockStrictProfile(ref, widget.profile.id, password),
      );
      error = switch (r) {
        Unlocked() || DataWiped() => null,
        WrongSecret(:final failures) => l.lkWrong(failures),
        WaitBeforeTry(:final remaining) => pauseText(l, remaining),
      };
    } on Object {
      password.fillRange(0, password.length, 0);
      error = l.frNetwork;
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
    return Scaffold(
      key: const ValueKey('profile-locked'),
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
              Text(l.pfLockedText, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              TextField(
                key: const ValueKey('profile-unlock-field'),
                controller: _field,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                enabled: !_busy,
                decoration: InputDecoration(
                  labelText: l.pfStorePassword,
                  errorText: _error,
                ),
                onSubmitted: (_) => _open(),
              ),
              const SizedBox(height: 16),
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: FilledButton(
                  key: const ValueKey('profile-unlock'),
                  onPressed: _busy ? null : _open,
                  child: _busy
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Text(l.pfUnlock),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// «Строгий режим» of the current profile, in «Замок приложения».
class StrictModeSection extends ConsumerWidget {
  const StrictModeSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = MnemosL10n.of(context);
    final list = ref.watch(profilesProvider).value;
    final id = list?.defaultId;
    final r = id == null ? null : list!.byId(id);
    if (r == null) return const SizedBox.shrink();
    final changes = ref.watch(keyChangesProvider);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          child: Text(
            l.pfStrictSection(r.name),
            style: Theme.of(context).textTheme.titleSmall,
          ),
        ),
        SwitchListTile(
          key: const ValueKey('pf-strict'),
          secondary: const Icon(Icons.key_off_outlined),
          title: Text(l.pfStrict),
          subtitle: Text(changes == null ? l.pfStrictNotOpen : l.pfStrictText),
          value: r.strict,
          onChanged: changes == null
              ? null
              : (on) => _change(context, ref, r, changes, on: on),
        ),
        if (r.strict && changes != null)
          ListTile(
            key: const ValueKey('pf-lock-now'),
            leading: const Icon(Icons.lock_outline),
            title: Text(l.pfLockNow),
            onTap: () => lockStrictNow(ref),
          ),
      ],
    );
  }

  Future<void> _change(
    BuildContext context,
    WidgetRef ref,
    ProfileRecord r,
    KeyChanges changes, {
    required bool on,
  }) async {
    final l = MnemosL10n.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final password = await showDialog<Uint8List>(
      context: context,
      builder: (_) => _StrictConfirmDialog(on: on),
    );
    if (password == null) return;
    final lock = await ref.read(appLockProvider.future);
    String? error;
    try {
      final res = await lock.checkStorageSecret(
        () => changes.checkPassword(password),
      );
      switch (res) {
        case Unlocked():
          on ? await enableStrict(ref, r) : await disableStrict(ref, r);
        case WrongSecret(:final failures):
          error = l.lkWrong(failures);
        case WaitBeforeTry(:final remaining):
          error = pauseText(l, remaining);
        case DataWiped():
          break;
      }
    } on Object {
      error = l.frNetwork;
    } finally {
      password.fillRange(0, password.length, 0);
    }
    if (error != null) {
      messenger.showSnackBar(SnackBar(content: Text(error)));
    }
  }
}

/// «Заблокировать профиль»: the strict profile closes now; its key is
/// wiped, its work stops until the password.
Future<void> lockStrictNow(WidgetRef ref) async {
  final sessions = await ref.read(sessionsProvider.future);
  final profiles = ref.read(profilesProvider.notifier);
  await sessions.exclusive(() async {
    await closeStrictProfiles(sessions, await profiles.latest());
  });
  ref.invalidate(startupProvider);
}

/// Warns and asks for the storage password ([on]: turning on).
class _StrictConfirmDialog extends StatefulWidget {
  const _StrictConfirmDialog({required this.on});
  final bool on;

  @override
  State<_StrictConfirmDialog> createState() => _StrictConfirmDialogState();
}

class _StrictConfirmDialogState extends State<_StrictConfirmDialog> {
  final _field = TextEditingController();

  @override
  void dispose() {
    _field.dispose();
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
    return AlertDialog(
      title: Text(widget.on ? l.pfStrictOnTitle : l.pfStrictOffTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(widget.on ? l.pfStrictOnText : l.pfStrictOffText),
          const SizedBox(height: 16),
          TextField(
            key: const ValueKey('pf-strict-password'),
            controller: _field,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            autofocus: true,
            decoration: InputDecoration(labelText: l.pfStorePassword),
            onSubmitted: (_) => _ok(),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l.cancel),
        ),
        FilledButton(
          key: const ValueKey('pf-strict-ok'),
          onPressed: _ok,
          child: Text(widget.on ? l.pfStrict : l.pfStrictOffTitle),
        ),
      ],
    );
  }
}
