// «Замок приложения» (category «Безопасность»): set, change or turn off
// the PIN or app password; lock now. Also the dialog that asks for a new
// secret, shared with the first-run step «Защитите приложение».

import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../providers.dart';
import 'app_lock.dart';
import 'biometric.dart';
import 'lock_providers.dart';
import '../security/recovery_key_state.dart'
    show StoragePasswords, readStoragePasswordsWith, storagePasswordsProvider;
import 'strict_mode_ui.dart';

class AppLockScreen extends ConsumerWidget {
  const AppLockScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = MnemosL10n.of(context);
    final async = ref.watch(appLockProvider);
    return Scaffold(
      appBar: AppBar(title: Text(l.sAppLock)),
      body: BannerSlot(
        child: switch (async) {
          AsyncData(value: final lock) => ListenableBuilder(
            listenable: lock,
            builder: (context, _) => _body(context, ref, l, lock),
          ),
          _ => const Center(child: CircularProgressIndicator()),
        },
      ),
    );
  }

  Widget _body(
    BuildContext context,
    WidgetRef ref,
    MnemosL10n l,
    AppLock lock,
  ) {
    final platform = ref.watch(platformProvider);
    return ListView(
      children: [
        ListTile(
          key: const ValueKey('al-state'),
          leading: Icon(lock.enabled ? Icons.lock : Icons.lock_open),
          title: Text(switch (lock.kind) {
            LockKind.pin => l.alOnPin,
            LockKind.password => l.alOnPassword,
            null => l.alOff,
          }),
        ),
        ListTile(
          key: const ValueKey('al-set-pin'),
          leading: const Icon(Icons.pin_outlined),
          title: Text(lock.kind == LockKind.pin ? l.alChange : l.alSetPin),
          subtitle: Text(l.alPinRule),
          onTap: () => setLockSecret(context, lock, LockKind.pin),
        ),
        ListTile(
          key: const ValueKey('al-set-password'),
          leading: const Icon(Icons.password),
          title: Text(
            lock.kind == LockKind.password ? l.alChange : l.alSetPassword,
          ),
          subtitle: Text(l.alPasswordRule),
          onTap: () => setLockSecret(context, lock, LockKind.password),
        ),
        if (platform == UiPlatform.android) _bioTile(context, ref, l, lock),
        if (lock.enabled) ...[
          ListTile(
            key: const ValueKey('al-lock-now'),
            leading: const Icon(Icons.lock_clock),
            title: Text(l.alLockNow),
            trailing: platform.isDesktop
                ? Text(
                    const KeyCombo(
                      PhysicalKeyboardKey.keyL,
                      primary: true,
                    ).label(platform),
                  )
                : null,
            onTap: lock.lock,
          ),
          ListTile(
            key: const ValueKey('al-remove'),
            leading: const Icon(Icons.no_encryption_outlined),
            title: Text(l.alRemove),
            onTap: () async {
              await lock.disarmWipe();
              await lock.remove();
              await ref
                  .read(settingsStoreProvider)
                  .set('wipe_after_failures', false);
            },
          ),
        ],
        Padding(
          padding: const EdgeInsets.all(16),
          child: Text(l.alBackgroundNote),
        ),
        const StrictModeSection(),
      ],
    );
  }
}

/// Biometrics (Android): on only with a lock and strong biometrics; why
/// not, when it cannot be.
Widget _bioTile(
  BuildContext context,
  WidgetRef ref,
  MnemosL10n l,
  AppLock lock,
) {
  final status = ref.watch(bioStatusProvider).value;
  final String? why = !lock.enabled
      ? l.alBioNeedsLock
      : switch (status) {
          BioStatus.ready => null,
          BioStatus.none => l.alBioNone,
          BioStatus.unsupported => l.alBioUnsupported,
          null => null,
        };
  return SwitchListTile(
    key: const ValueKey('al-bio'),
    secondary: const Icon(Icons.fingerprint),
    title: Text(l.alBio),
    subtitle: Text(why ?? l.alBioText),
    value: lock.bioEnabled,
    // Off is always allowed, even when the device lost its biometrics.
    onChanged: lock.bioEnabled
        ? (_) => lock.disableBio()
        : why != null || status == null
        ? null
        : (on) async {
            if (!on) return lock.disableBio();
            final messenger = ScaffoldMessenger.of(context);
            final error = await showDialog<String>(
              context: context,
              builder: (_) => _BioConfirmDialog(lock),
            );
            if (error != null) {
              messenger.replaceSnackBar(SnackBar(content: Text(error)));
            }
          },
  );
}

/// Confirms biometrics with the PIN or app password, then shows the
/// prompt. Pops null when on or cancelled, or the text of what went wrong.
class _BioConfirmDialog extends StatefulWidget {
  const _BioConfirmDialog(this.lock);
  final AppLock lock;

  @override
  State<_BioConfirmDialog> createState() => _BioConfirmDialogState();
}

class _BioConfirmDialogState extends State<_BioConfirmDialog> {
  final _field = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _field
      ..clear()
      ..dispose();
    super.dispose();
  }

  Future<void> _confirm() async {
    final l = MnemosL10n.of(context);
    if (_field.text.isEmpty || _busy) return;
    final secret = Uint8List.fromList(utf8.encode(_field.text));
    _field.clear();
    setState(() => _busy = true);
    try {
      final ok = await widget.lock.enableBio(secret, (
        title: l.alBioPrompt,
        cancel: l.cancel,
      ));
      if (!mounted) return;
      if (ok) return Navigator.pop(context);
      setState(() {
        _busy = false;
        _error = l.wpWrong;
      });
    } on BioFailure catch (e) {
      if (!mounted) return;
      Navigator.pop(context, switch (e.kind) {
        BioFailureKind.cancel || BioFailureKind.notNow => null,
        BioFailureKind.lockout => l.lkBioLockout,
        _ => l.lkBioFailed,
      });
    } on Object {
      if (mounted) Navigator.pop(context, l.lkBioFailed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final pin = widget.lock.kind == LockKind.pin;
    return AlertDialog(
      title: Text(l.alBio),
      content: LiveRegion.field(
        text: _error,
        child: TextField(
          key: const ValueKey('bio-secret'),
          controller: _field,
          autofocus: true,
          obscureText: true,
          enabled: !_busy,
          enableSuggestions: false,
          autocorrect: false,
          keyboardType: pin
              ? TextInputType.number
              : TextInputType.visiblePassword,
          decoration: InputDecoration(
            labelText: pin ? l.lkPin : l.lkPassword,
            helperText: l.alBioConfirm,
            helperMaxLines: 3,
            errorText: _error,
            border: const OutlineInputBorder(),
          ),
          onSubmitted: (_) => _confirm(),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: Text(l.cancel),
        ),
        FilledButton(
          key: const ValueKey('bio-confirm'),
          onPressed: _busy ? null : _confirm,
          child: Text(_busy ? l.lkChecking : l.frNext),
        ),
      ],
    );
  }
}

/// Asks for a new [kind] secret twice and sets it. True when set.
Future<bool> setLockSecret(
  BuildContext context,
  AppLock lock,
  LockKind kind,
) async {
  final secret = await showDialog<Uint8List>(
    context: context,
    builder: (_) => NewSecretDialog(kind: kind),
  );
  if (secret == null) return false;
  await lock.setSecret(kind, secret);
  return true;
}

/// A new PIN or app password, typed twice. Pops the UTF-8 bytes.
class NewSecretDialog extends StatefulWidget {
  const NewSecretDialog({super.key, required this.kind});
  final LockKind kind;

  @override
  State<NewSecretDialog> createState() => _NewSecretDialogState();
}

class _NewSecretDialogState extends State<NewSecretDialog> {
  final _a = TextEditingController();
  final _b = TextEditingController();

  @override
  void dispose() {
    _a
      ..clear()
      ..dispose();
    _b
      ..clear()
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final pin = widget.kind == LockKind.pin;
    final valid = validSecret(widget.kind, _a.text);
    final same = _a.text == _b.text;
    InputDecoration deco(String label, {String? error}) => InputDecoration(
      labelText: label,
      helperText: label == l.alRepeat
          ? null
          : (pin ? l.alPinRule : l.alPasswordRule),
      errorText: error,
      border: const OutlineInputBorder(),
    );
    Widget field(
      TextEditingController c,
      String label,
      Key key, {
      String? error,
    }) => LiveRegion.field(
      text: error,
      child: TextField(
        key: key,
        controller: c,
        obscureText: true,
        autofocus: c == _a,
        enableSuggestions: false,
        autocorrect: false,
        keyboardType: pin
            ? TextInputType.number
            : TextInputType.visiblePassword,
        inputFormatters: pin
            ? [
                FilteringTextInputFormatter.digitsOnly,
                LengthLimitingTextInputFormatter(12),
              ]
            : null,
        decoration: deco(label, error: error),
        onChanged: (_) => setState(() {}),
      ),
    );
    return AlertDialog(
      title: Text(pin ? l.alSetPin : l.alSetPassword),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          field(_a, pin ? l.lkPin : l.lkPassword, const ValueKey('ns-a')),
          const SizedBox(height: 12),
          field(
            _b,
            l.alRepeat,
            const ValueKey('ns-b'),
            error: _b.text.isNotEmpty && !same ? l.alMismatch : null,
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l.cancel),
        ),
        FilledButton(
          key: const ValueKey('ns-ok'),
          onPressed: valid && same
              ? () {
                  final bytes = Uint8List.fromList(utf8.encode(_a.text));
                  _a.clear();
                  _b.clear();
                  Navigator.pop(context, bytes);
                }
              : null,
          child: Text(l.frNext),
        ),
      ],
    );
  }
}

/// Why the wipe is off: «Сначала защитите «Имя»» (requirements 8.5), or
/// a damaged record of an interrupted first run (review of PR 64, В7).
String wipeRefusal(MnemosL10n l, StoragePasswords p) => p.unset.isNotEmpty
    ? l.wpProtectFirstNamed(p.names)
    : p.damagedSetup
    ? l.wpDamagedSetup
    : l.protectFirstText;

/// Over the «Безопасность» settings while a storage has no password: the
/// wipe after wrong tries is off until «Защитить» (requirements 8.5; also
/// after a profile without one turned it off).
class WipeBlockedNotice extends ConsumerWidget {
  const WipeBlockedNotice({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = ref.watch(storagePasswordsProvider);
    if (p.unset.isEmpty && !p.damagedSetup) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: SeverityBanner(
        key: const ValueKey('wipe-blocked'),
        severity: Severity.risk,
        text: wipeRefusal(MnemosL10n.of(context), p),
      ),
    );
  }
}

/// «Стирать данные после N неверных попыток»: off at once; on only with
/// a warning and the lock's secret (dispatcher's conditions 16.12.2026).
Future<void> editWipeSetting(BuildContext context) async {
  final l = MnemosL10n.of(context);
  final container = ProviderScope.containerOf(context);
  final store = container.read(settingsStoreProvider);
  final lock = await container.read(appLockProvider.future);
  if (store.value('wipe_after_failures') == true || lock.wipeArmed) {
    await lock.disarmWipe();
    await store.set('wipe_after_failures', false);
    return;
  }
  if (!context.mounted) return;
  // The wipe stays off while any storage of the device has no password,
  // or that is not known (requirements 8.5, 4.1): after it, nothing would
  // open its files.
  // Read now, as the wipe itself decides (a folder published a moment ago
  // counts; the cached provider searches again only on a list change).
  final passwords = readStoragePasswordsWith(container.read);
  if (!passwords.wipeAllowed) {
    ScaffoldMessenger.of(context)
        .replaceSnackBar(SnackBar(content: Text(wipeRefusal(l, passwords))));
    return;
  }
  if (!lock.enabled) {
    ScaffoldMessenger.of(context)
        .replaceSnackBar(SnackBar(content: Text(l.wpNeedsLock)));
    return;
  }
  // The setting first, the confirmation second: a confirmation without
  // the setting on is dropped by `LockGate` (it guards against imports).
  // On alone, the setting wipes nothing.
  await store.set('wipe_after_failures', true);
  if (!context.mounted) return;
  final ok = await showDialog<bool>(
    context: context,
    builder: (_) => _WipeConfirmDialog(
      lock: lock,
      attempts: store.value('wipe_attempts')! as int,
    ),
  );
  if (ok != true) await store.set('wipe_after_failures', false);
}

class _WipeConfirmDialog extends StatefulWidget {
  const _WipeConfirmDialog({required this.lock, required this.attempts});
  final AppLock lock;
  final int attempts;

  @override
  State<_WipeConfirmDialog> createState() => _WipeConfirmDialogState();
}

class _WipeConfirmDialogState extends State<_WipeConfirmDialog> {
  final _field = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _field
      ..clear()
      ..dispose();
    super.dispose();
  }

  Future<void> _confirm() async {
    final l = MnemosL10n.of(context);
    if (_field.text.isEmpty || _busy) return;
    final secret = Uint8List.fromList(utf8.encode(_field.text));
    _field.clear();
    setState(() => _busy = true);
    final ok = await widget.lock.armWipe(secret, widget.attempts);
    if (!mounted) return;
    if (ok) {
      Navigator.pop(context, true);
    } else {
      setState(() {
        _busy = false;
        _error = l.wpWrong;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final pin = widget.lock.kind == LockKind.pin;
    return AlertDialog(
      title: Text(l.wpTitle),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(l.wpBody(widget.attempts)),
            const SizedBox(height: 12),
            // Designer's package check: a «risk», not plain text.
            SeverityBanner(
              key: const ValueKey('wipe-risk'),
              severity: Severity.risk,
              text: l.wpRisk,
            ),
            const SizedBox(height: 16),
            Text(l.wpConfirm),
            const SizedBox(height: 8),
            LiveRegion.field(
              text: _error,
              child: TextField(
                key: const ValueKey('wipe-secret'),
                controller: _field,
                obscureText: true,
                enabled: !_busy,
                enableSuggestions: false,
                autocorrect: false,
                keyboardType: pin
                    ? TextInputType.number
                    : TextInputType.visiblePassword,
                decoration: InputDecoration(
                  labelText: pin ? l.lkPin : l.lkPassword,
                  errorText: _error,
                  border: const OutlineInputBorder(),
                ),
                onSubmitted: (_) => _confirm(),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context, false),
          child: Text(l.cancel),
        ),
        FilledButton(
          key: const ValueKey('wipe-confirm'),
          style: FilledButton.styleFrom(
            backgroundColor: Theme.of(context).colorScheme.error,
            foregroundColor: Theme.of(context).colorScheme.onError,
          ),
          onPressed: _busy ? null : _confirm,
          child: Text(_busy ? l.lkChecking : l.wpTurnOn),
        ),
      ],
    );
  }
}
