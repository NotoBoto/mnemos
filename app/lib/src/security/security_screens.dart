// The security screens of a profile (requirements 8.5 «Экраны
// безопасности профиля»): the storage password, a new recovery key and a
// new main key with its re-encryption. No mockups yet: built from the
// components of the first run.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../account/account_state.dart';
import '../account/channel_notice.dart';
import '../core/core_providers.dart';
import '../core/profiles.dart' show ProfileRecord;
import '../providers.dart';
import '../first_run/first_run.dart' show minPasswordLength;
import '../first_run/key_clipboard.dart';
import '../first_run/key_printer.dart';
import '../lock/app_lock.dart' hide minPasswordLength;
import '../lock/lock_providers.dart';
import '../lock/lock_screen.dart' show pauseText;
import '../lock/secret_screen.dart';
import 'key_changes.dart';
import 'recovery_key_state.dart';
import 'storage_unlock_screen.dart' show keysCopyStuckProvider;

/// What a key screen does, for the words of a channel that does not let
/// it (requirements 8.5).
/// [setPassword]: the first password («Защитить»; the user's decision of
/// 20.12.2026).
enum KeyAction { password, recoveryKey, mainKey, setPassword }

/// «{action} не {verb}, пока {state}: {why}. {what to do}.» (requirements
/// 8.5, the grid agreed by the user on 19.12.2026).
String channelBlocksText(
  MnemosL10n l,
  KeyAction action,
  ChannelNotice channel,
) {
  final start = switch (action) {
    KeyAction.password => l.secBlockedPassword,
    KeyAction.recoveryKey => l.secBlockedRecoveryKey,
    KeyAction.mainKey => l.secBlockedMainKey,
    KeyAction.setPassword => l.secBlockedSetPassword,
  };
  final rest = switch (channel) {
    ChannelNotice.public => l.secBlockedPublic,
    ChannelNotice.autoDelete => l.secBlockedAutoDelete,
    ChannelNotice.protectedContent => l.secBlockedProtected,
    ChannelNotice.rights => l.secBlockedRights,
  };
  return '$start $rest';
}

/// The banner of an outcome that is not «done». [ofKeys]: the screen is
/// not about the password, so «superseded» does not name it. [first]: the
/// storage had no password before («Защитить»), so no old one is named.
/// [copyStuck]: the copy is no longer republished (CRYPTO-4.4-a, М2): the
/// keys banner says so, and «verifyFailed» (which promises it) is not
/// shown. [action]: what the screen does, for the words of a channel that
/// does not let it (requirements 8.5).
Widget? outcomeBanner(
  MnemosL10n l,
  KeyChangeOutcome? o, {
  bool ofKeys = false,
  bool first = false,
  bool copyStuck = false,
  KeyAction? action,
  ChannelNotice? channel,
}) => switch (o) {
  null || KeyChangeOutcome.done => null,
  // The form says why the channel does not let it, in its own words
  // (requirements 8.5; the user's decisions of 19.12.2026).
  KeyChangeOutcome.channelUnfit when action != null && channel != null =>
    SeverityBanner(
      key: ValueKey('sec-channel-${action.name}-${channel.name}'),
      severity: Severity.error,
      text: channelBlocksText(l, action, channel),
    ),
  // SYNC-13-b (review A of PR 106, 2): the channel banner's own words
  // where the screen names no action. Fixed meanwhile, or unfit without
  // an agreed text (a group): «failed» below — trying again is right then.
  KeyChangeOutcome.channelUnfit when channel != null => ChannelNoticeBanner(
    notice: channel,
  ),
  KeyChangeOutcome.verifyFailed when copyStuck => null,
  KeyChangeOutcome.restricted => SeverityBanner(
    key: const ValueKey('sec-restricted'),
    severity: Severity.waiting,
    text: l.secRestricted,
  ),
  KeyChangeOutcome.offline => SeverityBanner(
    key: const ValueKey('sec-offline'),
    severity: Severity.waiting,
    text: l.secOffline,
  ),
  KeyChangeOutcome.superseded => SeverityBanner(
    key: const ValueKey('sec-superseded'),
    severity: Severity.info,
    text: ofKeys ? l.secSupersededKeys : l.secSuperseded,
  ),
  // CRYPTO-4.4-a (stage 3 review, V12): the new secret is in force; only
  // the copy in the channel is unconfirmed and the old copies stay.
  KeyChangeOutcome.verifyFailed => SeverityBanner(
    key: const ValueKey('sec-verify-failed'),
    severity: Severity.risk,
    text: ofKeys
        ? l.secVerifyFailedKey
        : first
        ? l.secVerifyFailedFirst
        : l.secVerifyFailed,
  ),
  KeyChangeOutcome.failed || KeyChangeOutcome.channelUnfit => SeverityBanner(
    key: const ValueKey('sec-failed'),
    severity: Severity.error,
    text: l.secFailed,
  ),
};

/// A page with a title and a scrolling column; «Хранилище не открыто»
/// without a profile. [gated]: the current storage password (or the
/// recovery key) is asked first (requirements 8.5); [above] is shown
/// without it.
class _Page extends ConsumerStatefulWidget {
  const _Page({
    required this.title,
    required this.builder,
    this.gated = true,
    this.above,
    this.replace,
    this.except = const {},
  });
  final String title;

  /// Banners this screen is the target of (requirements 8.1).
  final Set<BannerTopic> except;
  final List<Widget> Function(BuildContext, KeyChanges) builder;
  final bool gated;

  /// Another screen in place of this one (a storage without a password).
  final Widget? Function(KeyChanges)? replace;
  final List<Widget> Function(BuildContext, KeyChanges)? above;

  @override
  ConsumerState<_Page> createState() => _PageState();
}

class _PageState extends ConsumerState<_Page> {
  bool _passed = false;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final keys = ref.watch(keyChangesProvider);
    // The account status is read anew on every account event (SYNC-13-c):
    // the banner, the buttons and the re-encryption follow it.
    ref.watch(accountNoticesProvider);
    // CRYPTO-4.4-a (М2): the copy given up on hides «verifyFailed».
    ref.watch(keysCopyStuckProvider);
    if (keys != null) {
      if (widget.replace?.call(keys) case final other?) return other;
    }
    return Scaffold(
      // Long titles shrink to one line, not cut (the user's check of
      // 19.12.2026: «Сменить пароль хранили…» at a large font).
      appBar: AppBar(
        title: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: AlignmentDirectional.centerStart,
          child: Text(widget.title),
        ),
      ),
      body: BannerSlot(
        except: widget.except,
        child: keys == null
            ? Center(child: Text(l.secNoProfile))
            : ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  // The restriction is said before anything is tried.
                  if (keys.accountStatus != AccountStatus.ok) ...[
                    outcomeBanner(l, KeyChangeOutcome.restricted)!,
                    const SizedBox(height: 16),
                  ],
                  ...?widget.above?.call(context, keys),
                  if (widget.gated && !_passed)
                    CurrentSecretGate(
                      keys: keys,
                      onPassed: () => setState(() => _passed = true),
                    )
                  else
                    ...widget.builder(context, keys),
                ],
              ),
      ),
    );
  }
}

/// The current storage password, or the recovery key if it is forgotten,
/// before a key change (requirements 8.5): checked against the `keys.bin`
/// announced last, counted like a wrong PIN (the same pauses and wipe).
class CurrentSecretGate extends ConsumerStatefulWidget {
  const CurrentSecretGate({
    super.key,
    required this.keys,
    required this.onPassed,
  });
  final KeyChanges keys;
  final VoidCallback onPassed;

  @override
  ConsumerState<CurrentSecretGate> createState() => _CurrentSecretGateState();
}

class _CurrentSecretGateState extends ConsumerState<CurrentSecretGate> {
  final _field = TextEditingController();
  bool _usesKey = false;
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
    // Stage 3 review, В3: the password exactly as typed (the wizard and
    // «Забыли PIN?» do not trim it either; a space at its edge is part of
    // it). Only the recovery key is read loosely, as in the wizard (pasted
    // with numbers from the printed list, minor of «Мастер и профили»).
    final text = _field.text;
    final words = _usesKey ? normalizeRecoveryWords(text) : const <String>[];
    if ((_usesKey ? words.isEmpty : text.isEmpty) || _busy) return;
    _field.clear();
    setState(() {
      _busy = true;
      _error = null;
    });
    final keys = widget.keys;
    final usesKey = _usesKey;
    String? error;
    var passed = false;
    try {
      final lock = await ref.read(appLockProvider.future);
      final r = await lock.checkStorageSecret(() {
        const limit = Duration(seconds: 30);
        if (usesKey) {
          return keys.checkRecoveryKey(words).timeout(limit);
        }
        // Zeroed by the check.
        return keys.checkPassword(_bytes(text)).timeout(limit);
      });
      switch (r) {
        case Unlocked():
          passed = true;
        case WrongSecret():
          error = l.secGateWrong;
        case WaitBeforeTry(:final remaining):
          error = l.lkWait(pauseText(l, remaining));
        case DataWiped():
          error = l.lkWiped;
      }
    } on Object {
      error = l.secGateUnavailable;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
    });
    if (passed) widget.onPassed();
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final field = LiveRegion.field(
      text: _error,
      child: TextField(
        key: const ValueKey('sec-current'),
        controller: _field,
        obscureText: !_usesKey,
        enabled: !_busy,
        enableSuggestions: false,
        autocorrect: false,
        minLines: 1,
        maxLines: _usesKey ? 4 : 1,
        autofillHints: _usesKey ? null : const [AutofillHints.password],
        decoration: InputDecoration(
          labelText: _usesKey ? l.secGateKey : l.lkStoragePassword,
          border: const OutlineInputBorder(),
          errorText: _error,
          errorMaxLines: 3,
        ),
        onSubmitted: (_) => _check(),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(l.secGateText),
        const SizedBox(height: 16),
        // The recovery key typed in is always out of captures (8.5).
        if (_usesKey) SecretScreen(child: field) else field,
        // No one has seen a recovery key yet (rk_unseen, CRYPTO-4.2-e):
        // nothing to type in, the link would lead nowhere (requirements
        // 8.5; the user's check of 19.12.2026). A key shown but not yet
        // confirmed may have been written down: the link stays (review A
        // of PR 112, В2).
        if (_usesKey || !widget.keys.recoveryKeyUnseen)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              key: const ValueKey('sec-current-mode'),
              onPressed: _busy
                  ? null
                  : () => setState(() {
                      _usesKey = !_usesKey;
                      _field.clear();
                      _error = null;
                    }),
              child: Text(_usesKey ? l.secGateUsePassword : l.secGateUseKey),
            ),
          ),
        const SizedBox(height: 8),
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: FilledButton(
            key: const ValueKey('sec-current-check'),
            onPressed: _busy ? null : _check,
            child: Text(_busy ? l.lkChecking : l.secGateCheck),
          ),
        ),
      ],
    );
  }
}

/// A new password twice, hidden: at least [minPasswordLength] code points
/// after NFKC («Ещё N символов»), the strength, a weak one refused («Слишком
/// простой — сделайте пароль длиннее»), «Пароли не совпадают» (requirements 4;
/// review of stage 3, Б6). No suggested phrase (owner's decision
/// 17.12.2026, CRYPTO-4.1-e).
class PasswordPair extends ConsumerStatefulWidget {
  const PasswordPair({super.key, required this.onChanged});

  /// The password when both fields agree and it passes [checkPassword],
  /// else null.
  final ValueChanged<String?> onChanged;

  @override
  ConsumerState<PasswordPair> createState() => _PasswordPairState();
}

class _PasswordPairState extends ConsumerState<PasswordPair> {
  final _a = TextEditingController();
  final _b = TextEditingController();
  bool _show = false;
  PasswordCheck? _check;

  @override
  void initState() {
    super.initState();
    void changed() {
      final t = _a.text;
      // CRYPTO-4.1-c, CRYPTO-4.1-d: 12 code points after NFKC and a zxcvbn
      // score of at least 3; nothing else lets a new password through.
      final check = t.isEmpty ? null : checkPassword(t);
      _check = check;
      // The same password in another Unicode form is the same password.
      final ok = check != null && check.ok && nfkc(t) == nfkc(_b.text);
      widget.onChanged(ok ? t : null);
      setState(() {});
    }

    _a.addListener(changed);
    _b.addListener(changed);
  }

  @override
  void dispose() {
    _a.dispose();
    _b.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final text = _a.text;
    final check = _check;
    final score = check?.strength.score ?? 0;
    final labels = [
      l.frStrength0,
      l.frStrength1,
      l.frStrength2,
      l.frStrength3,
      l.frStrength4,
    ];
    final short = check == null ? 0 : minPasswordLength - check.length;
    final differ = _b.text.isNotEmpty && nfkc(_b.text) != nfkc(text)
        ? l.frPasswordsDiffer
        : null;
    // Shown in clear text: out of captures (question 8).
    return SecretWhen(
      active: _show && (text.isNotEmpty || _b.text.isNotEmpty),
      child: AutofillGroup(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const ValueKey('sec-pw'),
              controller: _a,
              obscureText: !_show,
              enableSuggestions: false,
              autocorrect: false,
              autofillHints: const [AutofillHints.newPassword],
              decoration: InputDecoration(
                labelText: l.frPassword,
                suffixIcon: IconButton(
                  tooltip: _show ? l.frHide : l.frShow,
                  icon: Icon(_show ? Icons.visibility_off : Icons.visibility),
                  onPressed: () => setState(() => _show = !_show),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Semantics(
              label: l.frStrength(labels[score]),
              child: LinearProgressIndicator(
                value: text.isEmpty ? 0 : (score + 1) / 5,
              ),
            ),
            Text(l.frStrength(labels[score])),
            if (short > 0)
              Text(key: const ValueKey('sec-pw-short'), l.pwMoreChars(short))
            else if (check?.problem == PasswordProblem.weak)
              Text(key: const ValueKey('sec-pw-weak'), l.pwTooSimple),
            LiveRegion.field(
              text: differ,
              child: TextField(
                key: const ValueKey('sec-pw2'),
                controller: _b,
                obscureText: !_show,
                enableSuggestions: false,
                autocorrect: false,
                autofillHints: const [AutofillHints.newPassword],
                decoration: InputDecoration(
                  labelText: l.frPasswordAgain,
                  errorText: differ,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A storage password for the core (CRYPTO-4.1-a): NFKC, then UTF-8.
Uint8List _bytes(String s) => passwordBytes(s);

/// The app lock's own PIN or password: its bytes as typed (CRYPTO_SPEC.md
/// 10; not a storage password).
Uint8List _lockBytes(String s) => Uint8List.fromList(utf8.encode(s));

/// The page already says «ожидание» when the account is restricted.
bool _shownByPage(KeyChanges keys, KeyChangeOutcome? o) =>
    o == KeyChangeOutcome.restricted && keys.accountStatus != AccountStatus.ok;

/// «Сменить пароль хранилища» (CRYPTO-4.4-b).
class ChangePasswordScreen extends StatefulWidget {
  const ChangePasswordScreen({super.key});

  @override
  State<ChangePasswordScreen> createState() => _ChangePasswordScreenState();
}

class _ChangePasswordScreenState extends State<ChangePasswordScreen> {
  String? _password;
  bool _busy = false;
  KeyChangeOutcome? _outcome;
  int _form = 0;

  /// «Защитить» took this screen: it stays until it is closed.
  bool _protecting = false;

  Future<void> _go(KeyChanges keys) async {
    final p = _password;
    if (p == null) return;
    setState(() {
      _busy = true;
      _outcome = null;
    });
    final bytes = _bytes(p);
    final (o, r) = await runKeyChange(keys, () => keys.changePassword(bytes));
    bytes.fillRange(0, bytes.length, 0);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _outcome = r == null ? o : outcomeOf(r);
      // verifyFailed: the password is in force all the same (CRYPTO-4.4-a).
      if (_outcome == KeyChangeOutcome.done ||
          _outcome == KeyChangeOutcome.offline ||
          _outcome == KeyChangeOutcome.verifyFailed) {
        // The fields are emptied: the password is not kept on screen.
        _password = null;
        _form++;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return _Page(
      title: l.sChangePassword,
      // No password yet: «Задать пароль» is «Защитить» (requirements 4.1).
      // Once shown, it stays to its «Готово»: the password it sets must
      // not swap it for this form (owner's live pass of PR 64).
      replace: (keys) {
        if (keys.passwordUnset != false) _protecting = true;
        return _protecting ? const ProtectScreen() : null;
      },
      builder: (context, keys) {
        final banner = outcomeBanner(
          l,
          _outcome,
          copyStuck: keys.keysCopyStuck,
          action: KeyAction.password,
          channel: channelNoticeOf(keys.channelProblems),
        );
        return [
          Text(l.secPasswordText),
          const SizedBox(height: 8),
          Text(l.secLeakNote),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              key: const ValueKey('sec-to-rotate'),
              onPressed: () => context.go('/more/settings/rotate-key'),
              child: Text(l.sRotateMainKey),
            ),
          ),
          const SizedBox(height: 8),
          PasswordPair(
            key: ValueKey('sec-form-$_form'),
            onChanged: (p) => setState(() => _password = p),
          ),
          if (_outcome == KeyChangeOutcome.done)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                l.secPasswordDone,
                key: const ValueKey('sec-password-done'),
              ),
            ),
          if (banner != null && !_shownByPage(keys, _outcome)) ...[
            const SizedBox(height: 8),
            banner,
          ],
          // A rotation not decided yet: the password waits for it, with the
          // reason instead of a general error (stage 3 review, minor of
          // «Мастер и профили»).
          if (keys.rotationPending) ...[
            const SizedBox(height: 8),
            SeverityBanner(
              key: const ValueKey('sec-password-rotate-pending'),
              severity: Severity.waiting,
              text: l.pfStrictRotating,
            ),
          ],
          const SizedBox(height: 16),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: FilledButton(
              key: const ValueKey('sec-change'),
              onPressed:
                  _busy ||
                      _password == null ||
                      keys.rotationPending ||
                      keys.accountStatus != AccountStatus.ok
                  ? null
                  : () => _go(keys),
              child: _busy
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Text(l.secChange),
            ),
          ),
        ];
      },
    );
  }
}

/// The new key shown once: three columns, QR, «Скопировать» (cleared after
/// 5 minutes if still ours), kept out of captures.
class _KeyShown extends ConsumerWidget {
  const _KeyShown({required this.words, required this.onDone});
  final List<String> words;
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = MnemosL10n.of(context);
    final text = words.join(' ');
    final printer = ref.watch(keyPrinterProvider);
    return SecretScreen(
      child: Column(
        key: const ValueKey('sec-key'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l.secKeyTitle, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          Text(l.secKeyText),
          const SizedBox(height: 16),
          RecoveryWordsGrid(words: words),
          const SizedBox(height: 16),
          Center(
            child: QrView(data: text, semanticLabel: l.frKeyQrLabel),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (printer != null)
                OutlinedButton.icon(
                  key: const ValueKey('sec-key-print'),
                  icon: const Icon(Icons.print_outlined),
                  label: Text(l.frKeyPrint),
                  onPressed: () => printRecoveryKey(context, printer, words),
                ),
              OutlinedButton.icon(
                key: const ValueKey('sec-key-copy'),
                icon: const Icon(Icons.copy),
                label: Text(l.frKeyCopy),
                onPressed: () async {
                  final messenger = ScaffoldMessenger.of(context);
                  final crypto = await ref.read(cryptoProvider.future);
                  await ref
                      .read(keyClipboardProvider)
                      .copy(text, (b) => crypto.blake2b(Uint8List.fromList(b)));
                  messenger.replaceSnackBar(
                    SnackBar(content: Text(l.frKeyCopied)),
                  );
                },
              ),
            ],
          ),
          if (printer != null) ...[
            const SizedBox(height: 8),
            Text(l.frKeyPrintWarning),
          ],
          const SizedBox(height: 16),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: FilledButton(
              key: const ValueKey('sec-key-done'),
              onPressed: onDone,
              child: Text(l.frKeyWritten),
            ),
          ),
        ],
      ),
    );
  }
}

/// «Создать новый ключ восстановления» (CRYPTO-4.4-c).
/// Also «Сохранить» of the yellow banner while the key was never shown
/// (CRYPTO-4.2-e): the unseen key is replaced, nothing to confirm.
class NewRecoveryKeyScreen extends ConsumerStatefulWidget {
  const NewRecoveryKeyScreen({super.key});

  @override
  ConsumerState<NewRecoveryKeyScreen> createState() =>
      _NewRecoveryKeyScreenState();
}

class _NewRecoveryKeyScreenState extends ConsumerState<NewRecoveryKeyScreen> {
  bool _busy = false;
  KeyChangeOutcome? _outcome;
  List<String>? _words;

  /// «Старый ключ перестанет работать» before anything changes (8.5).
  Future<void> _confirm(BuildContext context, KeyChanges keys) async {
    final l = MnemosL10n.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(l.secNewKeyConfirmTitle),
        content: Text(l.secNewKeyConfirm),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: Text(l.cancel),
          ),
          FilledButton(
            key: const ValueKey('sec-new-key-confirm'),
            onPressed: () => Navigator.pop(c, true),
            child: Text(l.secNewKeyCreate),
          ),
        ],
      ),
    );
    if (ok == true && mounted) await _go(keys);
  }

  /// The profile whose key is changed (the default one, as
  /// [keyChangesProvider]); its record keeps [ProfileRecord.recoveryKeyPending].
  String? _profileId;

  /// Marks or clears «a new key, not confirmed» in the record (finding В4
  /// of the PR 64 review). False: it could not be written.
  Future<bool> _pending(bool on) async {
    final id = _profileId;
    if (id == null) return true;
    try {
      await ref
          .read(profilesProvider.notifier)
          .updateRecord(
            id,
            (r) => r.copyWith(
              recoveryKeyPending: on,
              // The banner must come back even if «Позже» hid it.
              clearRecoveryLater: on,
            ),
          );
      return true;
    } on Object catch (e) {
      debugPrint('recovery key mark: ${e.runtimeType}');
      return false;
    }
  }

  /// Puts back the mark and «Позже» of [before]: nothing was sent.
  Future<void> _restore(ProfileRecord before) async {
    try {
      await ref
          .read(profilesProvider.notifier)
          .updateRecord(
            before.id,
            (r) => r.copyWith(
              recoveryKeyPending: before.recoveryKeyPending,
              recoveryLaterAt: before.recoveryLaterAt,
            ),
          );
    } on Object catch (e) {
      debugPrint('recovery key mark: ${e.runtimeType}');
    }
  }

  Future<void> _go(KeyChanges keys) async {
    setState(() {
      _busy = true;
      _outcome = null;
    });
    // Before anything goes out: a kill or a close from here on leaves the
    // yellow banner, which offers a new key (finding В4, ПР-14).
    final before = ref.read(profilesProvider).value?.defaultProfile;
    _profileId = before?.id;
    if (!await _pending(true)) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _outcome = KeyChangeOutcome.failed;
      });
      return;
    }
    // The mark stays until «Записал»: a failure may come after the file
    // went out, a file superseded by another device may still carry this
    // key (a password changed there keeps wrap_rk), and a file that did not
    // verify is in force all the same (CRYPTO-4.4-a, stage 3 review V12).
    // Only a failure before the file was sent (the verifier of PR 64: a
    // network error in the sync before it) left the old key: the record is
    // as it was.
    var sending = false;
    final (o, r) = await runKeyChange(
      keys,
      () => keys.newRecoveryKey(beforeSend: () => sending = true),
    );
    if (r == null && !sending && before != null) {
      await _restore(before);
    }
    if (r != null) {
      final (result, key) = r;
      final outcome = outcomeOf(result);
      // Shown whenever its keys.update went out: also when the copy did not
      // verify, the new key is the one in force (CRYPTO-4.4-a). A key
      // superseded by another device's change is not shown.
      final words =
          outcome == KeyChangeOutcome.done ||
              outcome == KeyChangeOutcome.offline ||
              outcome == KeyChangeOutcome.verifyFailed
          ? key.toWords()
          : null;
      key.dispose();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _outcome = outcome;
        _words = words;
      });
      return;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _outcome = o;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final rec = ref.watch(profilesProvider).value?.defaultProfile;
    final now = ref.watch(keyChangesProvider);
    final pending =
        rec != null &&
        now != null &&
        rec.recoveryKeyPendingAt(
          wonRotation: now.wonRotation,
          rotationPending: now.rotationPending,
        );
    // ПР-14 (finding В4): no way back while the key is being made or its
    // words are on screen; «Записал» ends it.
    return PopScope(canPop: !_busy && _words == null, child: _page(l, pending));
  }

  Widget _page(MnemosL10n l, bool pending) {
    return _Page(
      title: l.sNewRecoveryKey,
      except: const {BannerTopic.recoveryKey},
      // No password yet: a recovery key needs one first (CRYPTO-4.2-e).
      replace: (keys) =>
          keys.passwordUnset != false ? const ProtectScreen() : null,
      builder: (context, keys) {
        final words = _words;
        final banner = outcomeBanner(
          l,
          _outcome,
          ofKeys: true,
          copyStuck: keys.keysCopyStuck,
          action: KeyAction.recoveryKey,
          channel: channelNoticeOf(keys.channelProblems),
        );
        if (words != null) {
          return [
            if (banner != null) ...[banner, const SizedBox(height: 16)],
            _KeyShown(
              words: words,
              onDone: () async {
                await _pending(false);
                if (!context.mounted) return;
                setState(() => _words = null);
                context.pop();
              },
            ),
          ];
        }
        // A key made here before whose words were not confirmed is as
        // unseen as the first one: nothing to lose, nothing to confirm.
        final unsaved = keys.recoveryKeyUnseen || pending;
        return [
          Text(unsaved ? l.secNewKeyUnsaved : l.secNewKeyText),
          if (banner != null && !_shownByPage(keys, _outcome)) ...[
            const SizedBox(height: 8),
            banner,
          ],
          const SizedBox(height: 16),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: FilledButton(
              key: const ValueKey('sec-new-key'),
              onPressed: _busy || keys.accountStatus != AccountStatus.ok
                  ? null
                  // Never saved: no old key to lose, nothing to confirm.
                  : unsaved
                  ? () => _go(keys)
                  : () => _confirm(context, keys),
              child: Text(unsaved ? l.secNewKeyShow : l.secNewKeyCreate),
            ),
          ),
        ];
      },
    );
  }
}

/// «Сменить главный ключ» (CRYPTO-4.5): explanation and password, then the
/// new recovery key, then the progress.
class RotateKeyScreen extends ConsumerStatefulWidget {
  const RotateKeyScreen({super.key});

  @override
  ConsumerState<RotateKeyScreen> createState() => _RotateKeyScreenState();
}

class _RotateKeyScreenState extends ConsumerState<RotateKeyScreen> {
  String? _password;
  bool _busy = false;
  KeyChangeOutcome? _outcome;
  bool _lost = false;
  bool _pending = false;
  bool _notVerified = false;
  List<String>? _words;
  int _form = 0;

  Future<void> _go(KeyChanges keys) async {
    final p = _password;
    if (p == null) return;
    setState(() {
      _busy = true;
      _outcome = null;
      _lost = false;
    });
    // A rotation always makes a new recovery key (CRYPTO-4.5-a): marked
    // before it starts, as «Сохранить ключ» does (finding В4 of the PR 64
    // review). Killed after keys.rotate went out, the rotation wins after
    // the restart and its words were never shown: the yellow banner offers
    // a new key (crash bench, keys.rotate). «Записал» clears the mark.
    final before = ref.read(profilesProvider).value?.defaultProfile;
    if (!await _markRecoveryKeyPending(
      ref,
      before?.id,
      on: true,
      rotation: keys.keyVersion + 1,
    )) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _outcome = KeyChangeOutcome.failed;
      });
      return;
    }
    final bytes = _bytes(p);
    final (o, r) = await runKeyChange(keys, () => keys.rotate(bytes));
    bytes.fillRange(0, bytes.length, 0);
    // No new key in force: refused before keys.rotate was queued (nothing
    // pending), or lost to another device. The record is as it was.
    final none = r == null ? !keys.rotationPending : !r.won && !r.pending;
    if (none && before != null) await _restoreRecoveryKeyMark(ref, before);
    final key = r?.recoveryKey;
    final words = key?.toWords();
    key?.dispose();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _outcome = o == KeyChangeOutcome.done ? null : o;
      _lost = r != null && !r.won && !r.pending;
      _pending = r?.pending ?? false;
      _notVerified = r != null && r.won && !r.verified;
      _words = words;
      // The fields are emptied: the password is not kept on screen.
      _password = null;
      _form++;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    // A strict profile: the rotation keeps the new MK in the profile's
    // database until it is decided, which strict mode forbids
    // (INVARIANTS.md #7): said at once, nothing asked (review of 4d-3).
    final list = ref.watch(profilesProvider).value;
    final strict = list?.byId(list.defaultId ?? '')?.strict ?? false;
    return _Page(
      title: l.sRotateMainKey,
      except: const {BannerTopic.publicAdvice, BannerTopic.recoveryKey},
      gated: !strict,
      // A change already started: its progress, without the password.
      above: (context, keys) {
        if (_words != null) return const [];
        final s = keys.rotationStatus();
        final pending = keys.rotationPending;
        if (!pending && (!s.rotated || s.complete)) return const [];
        return [
          if (!pending && !s.progressKnown)
            Text(
              l.secRotationUnknown,
              key: const ValueKey('sec-rotation-unknown'),
            )
          else
            SeverityBanner(
              key: const ValueKey('sec-rotation-going'),
              severity: Severity.waiting,
              text: pending ? l.secRotatePending : l.secRotationGoing,
            ),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              key: const ValueKey('sec-open-progress'),
              onPressed: () => context.go('/more/settings/rotation'),
              child: Text(l.secRotationOpen),
            ),
          ),
          const SizedBox(height: 16),
        ];
      },
      builder: (context, keys) {
        // Being decided: a new change would be refused by the core.
        if (keys.rotationPending && _words == null) return const [];
        final words = _words;
        if (words != null) {
          return [
            if (_pending) ...[
              SeverityBanner(
                key: const ValueKey('sec-rotate-pending'),
                severity: Severity.waiting,
                text: l.secRotatePending,
              ),
              const SizedBox(height: 16),
            ],
            if (_notVerified) ...[
              SeverityBanner(
                key: const ValueKey('sec-rotate-not-verified'),
                severity: Severity.waiting,
                text: l.secRotateNotVerified,
              ),
              const SizedBox(height: 16),
            ],
            _KeyShown(
              words: words,
              onDone: () async {
                final id = ref.read(profilesProvider).value?.defaultId;
                await _markRecoveryKeyPending(ref, id, on: false);
                if (!context.mounted) return;
                setState(() => _words = null);
                context.go('/more/settings/rotation');
              },
            ),
          ];
        }
        if (strict) {
          return [
            SeverityBanner(
              key: const ValueKey('sec-rotate-strict'),
              severity: Severity.waiting,
              text: l.secRotateStrict,
            ),
          ];
        }
        final banner = outcomeBanner(
          l,
          _outcome,
          copyStuck: keys.keysCopyStuck,
          action: KeyAction.mainKey,
          channel: channelNoticeOf(keys.channelProblems),
        );
        return [
          Text(l.secRotateWhat),
          const SizedBox(height: 8),
          Text(l.secRotateOld),
          const SizedBox(height: 8),
          Text(l.secRotateShare),
          const SizedBox(height: 16),
          Text(l.secRotatePassword),
          PasswordPair(
            key: ValueKey('sec-form-$_form'),
            onChanged: (p) => setState(() => _password = p),
          ),
          if (_lost) ...[
            const SizedBox(height: 8),
            SeverityBanner(
              key: const ValueKey('sec-rotate-lost'),
              severity: Severity.error,
              text: l.secRotateLost,
            ),
          ],
          if (banner != null && !_shownByPage(keys, _outcome)) ...[
            const SizedBox(height: 8),
            banner,
          ],
          const SizedBox(height: 16),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: FilledButton(
              key: const ValueKey('sec-rotate'),
              onPressed:
                  _busy ||
                      _password == null ||
                      keys.accountStatus != AccountStatus.ok
                  ? null
                  : () => _go(keys),
              child: Text(l.secRotateStart),
            ),
          ),
        ];
      },
    );
  }
}

/// Marks or clears «a new recovery key, not confirmed» in the record of
/// [id] (finding В4 of the PR 64 review), for the rotation. False: it could
/// not be written.
Future<bool> _markRecoveryKeyPending(
  WidgetRef ref,
  String? id, {
  required bool on,
  int? rotation,
}) async {
  if (id == null) return true;
  try {
    await ref
        .read(profilesProvider.notifier)
        .updateRecord(
          id,
          (r) => r.copyWith(
            recoveryKeyPending: on,
            recoveryKeyRotation: on ? rotation : null,
            // The banner must come back even if «Позже» hid it.
            clearRecoveryLater: on,
          ),
        );
    return true;
  } on Object catch (e) {
    debugPrint('recovery key mark: ${e.runtimeType}');
    return false;
  }
}

/// Puts back the mark and «Позже» of [before] (no new key in force).
Future<void> _restoreRecoveryKeyMark(
  WidgetRef ref,
  ProfileRecord before,
) async {
  try {
    await ref
        .read(profilesProvider.notifier)
        .updateRecord(
          before.id,
          (r) => r.copyWith(
            recoveryKeyPending: before.recoveryKeyPending,
            recoveryKeyRotation: before.recoveryKeyRotation,
            recoveryLaterAt: before.recoveryLaterAt,
          ),
        );
  } on Object catch (e) {
    debugPrint('recovery key mark: ${e.runtimeType}');
  }
}

/// How many objects one step of the re-encryption takes: the screen
/// refreshes between steps.
const reencryptStep = 20;

/// The progress of the main key change (CRYPTO-4.5-c item 6). The
/// re-encryption runs while the screen is open and the account is not
/// restricted; in the background with the transfer queue (stage 4).
class RotationProgressScreen extends StatefulWidget {
  const RotationProgressScreen({super.key});

  @override
  State<RotationProgressScreen> createState() => _RotationProgressState();
}

class _RotationProgressState extends State<RotationProgressScreen> {
  bool _running = false;
  bool _failed = false;
  bool _restricted = false;

  /// SYNC-13-b: the re-encryption stopped on an unfit channel (review A
  /// of PR 106, 2).
  bool _channelUnfit = false;
  KeyChanges? _keys;
  AccountStatus? _lastStatus;

  /// Steps while the screen is open and the account is free; reads the
  /// current [_keys] each step, so a rebuild of the provider goes on.
  Future<void> _run() async {
    if (_running) return;
    setState(() {
      _running = true;
      _failed = false;
      _restricted = false;
      _channelUnfit = false;
    });
    try {
      while (mounted) {
        final keys = _keys;
        if (keys == null ||
            keys.accountStatus != AccountStatus.ok ||
            keys.rotationPending ||
            !keys.rotationStatus().rotated ||
            keys.rotationStatus().reencrypted) {
          break;
        }
        final n = await keys.reencrypt(limit: reencryptStep);
        if (mounted) setState(() {});
        if (n == 0) break;
      }
    } on AccountProblem {
      if (mounted) setState(() => _restricted = true);
    } on ChannelUnfit {
      if (mounted) setState(() => _channelUnfit = true);
    } on Object {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return _Page(
      title: l.sRotateMainKey,
      except: const {BannerTopic.publicAdvice},
      gated: false,
      builder: (context, keys) {
        _keys = keys;
        final status = keys.accountStatus;
        // Starts when the screen opens and again when the account is free
        // again (SYNC-13-c: only with `ok`).
        if (status == AccountStatus.ok && _lastStatus != AccountStatus.ok) {
          scheduleMicrotask(_run);
        }
        _lastStatus = status;
        if (keys.rotationPending) {
          return [
            SeverityBanner(
              key: const ValueKey('sec-rotate-pending'),
              severity: Severity.waiting,
              text: l.secRotatePending,
            ),
          ];
        }
        final s = keys.rotationStatus();
        if (!s.rotated) {
          return [Text(l.secNoRotation, key: const ValueKey('sec-none'))];
        }
        final done = s.total - s.remaining - s.skipped.length;
        final until = oldCopiesUntil(s, clock.now());
        return [
          if (!s.progressKnown)
            Text(
              l.secRotationUnknown,
              key: const ValueKey('sec-rotation-unknown'),
            )
          else ...[
            Text(
              l.secProgress(done, s.total),
              key: const ValueKey('sec-progress'),
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            LinearProgressIndicator(value: s.total == 0 ? 1 : done / s.total),
          ],
          const SizedBox(height: 16),
          if (s.complete)
            Text(l.secComplete, key: const ValueKey('sec-complete'))
          else ...[
            if (until != null)
              Text(
                l.secOldUntil(
                  DateFormat.yMMMMd(
                    Localizations.localeOf(context).toLanguageTag(),
                  ).format(until),
                ),
                key: const ValueKey('sec-until'),
              ),
            if (s.oldAwaitingGc > 0) Text(l.secOldAwaiting(s.oldAwaitingGc)),
            for (final MapEntry(key: why, value: n) in s.held.entries)
              Text(switch (why) {
                HoldReason.lastCopy => l.secHeldLastCopy(n),
                HoldReason.noRow => l.secHeldNoRow(n),
                HoldReason.unread => l.secHeldUnread(n),
              }, key: ValueKey('sec-held-${why.name}')),
            if (s.skipped.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: SeverityBanner(
                  key: const ValueKey('sec-skipped'),
                  severity: Severity.risk,
                  text: l.secSkipped(s.skipped.length),
                ),
              ),
            if (s.mirrorsWaiting.isNotEmpty)
              Text(l.secMirrorsWait(s.mirrorsWaiting.length)),
            const SizedBox(height: 8),
            if (_running)
              Text(l.secRunning, key: const ValueKey('sec-running')),
            if (_restricted && status == AccountStatus.ok)
              outcomeBanner(l, KeyChangeOutcome.restricted)!,
            if (_failed) outcomeBanner(l, KeyChangeOutcome.failed)!,
            if (_channelUnfit)
              outcomeBanner(
                l,
                KeyChangeOutcome.channelUnfit,
                action: KeyAction.mainKey,
                channel: channelNoticeOf(keys.channelProblems),
              )!,
            if (!_running && !s.reencrypted && status == AccountStatus.ok)
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: FilledButton(
                  key: const ValueKey('sec-resume'),
                  onPressed: _run,
                  child: Text(l.secResume),
                ),
              ),
          ],
        ];
      },
    );
  }
}

/// The earliest the old copies of a rotation go (CRYPTO_SPEC.md 4.5, item
/// 6): 30 days after the last `object.reencrypt`; while objects remain,
/// not before 30 days from [now] either. Null when it is not known.
DateTime? oldCopiesUntil(RotationStatus s, DateTime now) {
  if (!s.rotated || !s.progressKnown || s.complete) return null;
  const grace = Duration(days: 30);
  final last = s.lastReencryptDate;
  final fromLast = last == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(last * 1000).add(grace);
  final fromNow = s.reencrypted ? null : now.add(grace);
  if (fromLast == null) return fromNow;
  if (fromNow == null) return fromLast;
  return fromLast.isAfter(fromNow) ? fromLast : fromNow;
}

/// «Проверить ключ восстановления» (requirements 8.4): the 24 words typed
/// or pasted, checked by opening the MK through `wrap_rk` of the announced
/// `keys.bin` (CRYPTO-4.2-c). Not counted like a wrong PIN: 256 bits are
/// not guessed. The words are kept nowhere.
class VerifyRecoveryKeyScreen extends ConsumerStatefulWidget {
  const VerifyRecoveryKeyScreen({super.key});

  @override
  ConsumerState<VerifyRecoveryKeyScreen> createState() =>
      _VerifyRecoveryKeyState();
}

class _VerifyRecoveryKeyState extends ConsumerState<VerifyRecoveryKeyScreen> {
  final _field = TextEditingController();
  bool _busy = false;
  RecoveryWordsProblem? _problem;

  /// null: not checked; true: fits; false: does not open the storage;
  /// [_unavailable]: the key file could not be read.
  bool? _fits;
  bool _unavailable = false;

  @override
  void dispose() {
    _field.clear();
    _field.dispose();
    super.dispose();
  }

  Future<void> _check(KeyChanges keys) async {
    if (_busy) return;
    final crypto = await ref.read(cryptoProvider.future);
    final words = normalizeRecoveryWords(_field.text);
    final p = checkRecoveryWords(crypto, words);
    setState(() {
      _problem = p;
      _fits = null;
      _unavailable = false;
    });
    if (p != null) return;
    _field.clear();
    setState(() => _busy = true);
    bool? fits;
    try {
      fits = await keys
          .checkRecoveryKey(words)
          .timeout(const Duration(seconds: 30));
    } on Object {
      fits = null;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _fits = fits;
      _unavailable = fits == null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return _Page(
      title: l.sVerifyRecoveryKey,
      gated: false,
      builder: (context, keys) {
        final p = _problem;
        if (_fits == true) {
          return [
            SeverityBanner(
              key: const ValueKey('sec-verify-ok'),
              severity: Severity.info,
              text: l.secVerifyOk,
            ),
            const SizedBox(height: 16),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: FilledButton(
                key: const ValueKey('sec-verify-done'),
                onPressed: () => context.pop(),
                child: Text(l.secVerifyDone),
              ),
            ),
          ];
        }
        return [
          Text(l.secVerifyText),
          const SizedBox(height: 16),
          // The key typed in is always out of captures (8.5).
          SecretScreen(
            child: TextField(
              key: const ValueKey('sec-verify-words'),
              controller: _field,
              enabled: !_busy,
              enableSuggestions: false,
              autocorrect: false,
              keyboardType: TextInputType.visiblePassword,
              minLines: 2,
              maxLines: 4,
              decoration: InputDecoration(
                labelText: l.secGateKey,
                border: const OutlineInputBorder(),
              ),
            ),
          ),
          if (p != null) ...[
            const SizedBox(height: 12),
            SeverityBanner(
              key: const ValueKey('sec-verify-problem'),
              severity: Severity.error,
              text: switch (p) {
                RecoveryWordCount(:final count) => l.frWordsCount(count),
                RecoveryUnknownWord(:final number, :final word) =>
                  l.frWordUnknown(number, word),
                RecoveryChecksum() => l.frWordsChecksum,
              },
            ),
          ],
          if (_fits == false) ...[
            const SizedBox(height: 12),
            SeverityBanner(
              key: const ValueKey('sec-verify-wrong'),
              severity: Severity.error,
              text: l.secVerifyWrong,
              actions: [
                TextButton(
                  key: const ValueKey('sec-verify-new'),
                  onPressed: () =>
                      context.go('/more/settings/new-recovery-key'),
                  child: Text(l.secVerifyNewKey),
                ),
              ],
            ),
          ],
          if (_unavailable) ...[
            const SizedBox(height: 12),
            SeverityBanner(
              key: const ValueKey('sec-verify-unavailable'),
              severity: Severity.error,
              text: l.secGateUnavailable,
            ),
          ],
          const SizedBox(height: 16),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: FilledButton(
              key: const ValueKey('sec-verify-check'),
              onPressed: _busy ? null : () => _check(keys),
              child: Text(_busy ? l.lkChecking : l.secVerifyCheck),
            ),
          ),
        ];
      },
    );
  }
}

/// «Защитить» (requirements 4.1; CRYPTO-4.1-f, CRYPTO-4.4-b): the storage
/// gets its first password — a new `keys.bin` without `pw_unset`, like a
/// password change, with no current password to ask. The app lock, if on,
/// is asked first (question 12). Then, on a phone, «Сохранять фото с
/// телефона?» once. No mockup (docs/design/DEVIATIONS.md).
class ProtectScreen extends ConsumerStatefulWidget {
  const ProtectScreen({super.key});

  @override
  ConsumerState<ProtectScreen> createState() => _ProtectScreenState();
}

class _ProtectScreenState extends ConsumerState<ProtectScreen> {
  String? _password;
  bool _busy = false;
  KeyChangeOutcome? _outcome;
  int _form = 0;

  /// The app lock was entered on this screen.
  bool _lockPassed = false;
  final _lockField = TextEditingController();
  String? _lockError;

  /// The password is set: the photo question (phone) or the end.
  bool _done = false;

  @override
  void dispose() {
    _lockField.clear();
    _lockField.dispose();
    super.dispose();
  }

  Future<void> _checkLock(AppLock lock) async {
    final l = MnemosL10n.of(context);
    final text = _lockField.text;
    if (text.isEmpty || _busy) return;
    _lockField.clear();
    setState(() => _busy = true);
    final bytes = _lockBytes(text);
    final r = await lock.unlock(bytes);
    bytes.fillRange(0, bytes.length, 0);
    if (!mounted) return;
    setState(() {
      _busy = false;
      switch (r) {
        case Unlocked():
          _lockPassed = true;
          _lockError = null;
        case WrongSecret():
          _lockError = l.secGateWrong;
        case WaitBeforeTry(:final remaining):
          _lockError = l.lkWait(pauseText(l, remaining));
        case DataWiped():
          _lockError = l.lkWiped;
      }
    });
  }

  Future<void> _go(KeyChanges keys) async {
    final p = _password;
    if (p == null) return;
    setState(() {
      _busy = true;
      _outcome = null;
    });
    final bytes = _bytes(p);
    final (o, r) = await runKeyChange(keys, () => keys.changePassword(bytes));
    bytes.fillRange(0, bytes.length, 0);
    if (!mounted) return;
    final outcome = r == null ? o : outcomeOf(r);
    setState(() {
      _busy = false;
      _outcome = outcome;
      // verifyFailed: the password is in force all the same (CRYPTO-4.4-a);
      // the form is emptied and the banner says so.
      if (outcome == KeyChangeOutcome.done ||
          outcome == KeyChangeOutcome.offline ||
          outcome == KeyChangeOutcome.verifyFailed) {
        _password = null;
        _form++;
        _done = outcome == KeyChangeOutcome.done;
      }
    });
  }

  Future<void> _photos(String answer) async {
    await ref.read(settingsStoreProvider).set('first_run_backup', answer);
    if (mounted) context.pop();
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final phone = !ref.watch(platformProvider).isDesktop;
    final lock = ref.watch(appLockProvider).value;
    return _Page(
      title: l.protectTitle,
      except: const {BannerTopic.protect},
      gated: false,
      builder: (context, keys) {
        if (_done) {
          return [
            Text(l.protectDone, key: const ValueKey('protect-done')),
            const SizedBox(height: 24),
            if (phone) ...[
              Text(
                l.photosQuestionTitle,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              Text(l.photosQuestionText),
              const SizedBox(height: 16),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                children: [
                  TextButton(
                    key: const ValueKey('photos-later'),
                    onPressed: () => _photos('later'),
                    child: Text(l.frLater),
                  ),
                  FilledButton(
                    key: const ValueKey('photos-enable'),
                    onPressed: () => _photos('yes'),
                    child: Text(l.photosEnable),
                  ),
                ],
              ),
            ] else
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: FilledButton(
                  key: const ValueKey('protect-close'),
                  onPressed: () => context.pop(),
                  child: Text(l.secVerifyDone),
                ),
              ),
          ];
        }
        if (keys.passwordUnset == false && _outcome == null) {
          // Set meanwhile (another device): nothing to protect here.
          return [Text(l.protectDone)];
        }
        final banner = outcomeBanner(
          l,
          _outcome,
          first: true,
          copyStuck: keys.keysCopyStuck,
          action: KeyAction.setPassword,
          channel: channelNoticeOf(keys.channelProblems),
        );
        final needsLock = (lock?.enabled ?? false) && !_lockPassed;
        return [
          Text(l.protectText),
          const SizedBox(height: 16),
          if (needsLock) ...[
            Text(l.protectLockFirst),
            const SizedBox(height: 8),
            LiveRegion.field(
              text: _lockError,
              child: TextField(
                key: const ValueKey('protect-lock'),
                controller: _lockField,
                obscureText: true,
                enabled: !_busy,
                enableSuggestions: false,
                autocorrect: false,
                keyboardType: lock?.kind == LockKind.pin
                    ? TextInputType.number
                    : null,
                decoration: InputDecoration(
                  labelText: lock?.kind == LockKind.pin
                      ? l.lkPin
                      : l.lkPassword,
                  errorText: _lockError,
                  errorMaxLines: 3,
                ),
                onSubmitted: (_) => _checkLock(lock!),
              ),
            ),
            const SizedBox(height: 16),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: FilledButton(
                key: const ValueKey('protect-lock-check'),
                onPressed: _busy ? null : () => _checkLock(lock!),
                child: Text(l.secGateCheck),
              ),
            ),
          ] else ...[
            PasswordPair(
              key: ValueKey('protect-form-$_form'),
              onChanged: (p) => setState(() => _password = p),
            ),
            if (banner != null && !_shownByPage(keys, _outcome)) ...[
              const SizedBox(height: 8),
              banner,
            ],
            const SizedBox(height: 16),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: FilledButton(
                key: const ValueKey('protect-go'),
                onPressed:
                    _busy ||
                        _password == null ||
                        keys.accountStatus != AccountStatus.ok
                    ? null
                    : () => _go(keys),
                // The name stays for a screen reader while the progress
                // is shown in place of the text (review of PR 64).
                child: _busy
                    ? Semantics(
                        label: l.protectAction,
                        child: const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      )
                    : Text(l.protectAction),
              ),
            ),
          ],
        ];
      },
    );
  }
}

/// «Сначала защитите хранилище · Защитить» in place of a feature that needs
/// a storage password (requirements 4.1: the app and profile lock, the
/// wipe, strict mode, a new main key); the feature itself once there is
/// one.
class ProtectFirst extends ConsumerWidget {
  const ProtectFirst({
    super.key,
    required this.title,
    required this.child,
    this.except = const {},
  });
  final String title;
  final Widget child;

  /// Banners that lead to [child] (requirements 8.1): not shown here
  /// either.
  final Set<BannerTopic> except;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(storageUnprotectedProvider)) return child;
    final l = MnemosL10n.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: BannerSlot(
        except: {BannerTopic.protect, ...except},
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            SeverityBanner(
              key: const ValueKey('protect-first'),
              severity: Severity.error,
              text: l.protectFirstText,
              actions: [
                FilledButton(
                  key: const ValueKey('protect-first-go'),
                  // Pushed: «Защитить» ends with a pop back here, where the
                  // feature now opens (requirements 4.1: «после пароля
                  // действие продолжается»).
                  onPressed: () => context.push('/more/settings/protect'),
                  child: Text(l.protectAction),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
