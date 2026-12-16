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

import '../core/core_providers.dart';
import '../first_run/first_run.dart' show minPasswordLength;
import '../first_run/key_clipboard.dart';
import '../lock/secret_screen.dart';
import 'key_changes.dart';

/// The banner of an outcome that is not «done».
Widget? outcomeBanner(MnemosL10n l, KeyChangeOutcome? o) => switch (o) {
  null || KeyChangeOutcome.done => null,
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
    text: l.secSuperseded,
  ),
  KeyChangeOutcome.verifyFailed => SeverityBanner(
    key: const ValueKey('sec-verify-failed'),
    severity: Severity.error,
    text: l.secVerifyFailed,
  ),
  KeyChangeOutcome.failed => SeverityBanner(
    key: const ValueKey('sec-failed'),
    severity: Severity.error,
    text: l.secFailed,
  ),
};

/// A page with a title and a scrolling column; «Хранилище не открыто»
/// without a profile.
class _Page extends ConsumerWidget {
  const _Page({required this.title, required this.builder});
  final String title;
  final List<Widget> Function(BuildContext, KeyChanges) builder;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = MnemosL10n.of(context);
    final keys = ref.watch(keyChangesProvider);
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: keys == null
          ? Center(child: Text(l.secNoProfile))
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                // The restriction is said before anything is tried.
                if (keys.accountStatus != AccountStatus.ok) ...[
                  outcomeBanner(l, KeyChangeOutcome.restricted)!,
                  const SizedBox(height: 16),
                ],
                ...builder(context, keys),
              ],
            ),
    );
  }
}

/// A new password twice: at least [minPasswordLength] characters, the
/// strength, «Предложить фразу» (the rules of the first run).
class PasswordPair extends ConsumerStatefulWidget {
  const PasswordPair({super.key, required this.onChanged});

  /// The password when both fields agree and it is long enough, else null.
  final ValueChanged<String?> onChanged;

  @override
  ConsumerState<PasswordPair> createState() => _PasswordPairState();
}

class _PasswordPairState extends ConsumerState<PasswordPair> {
  final _a = TextEditingController();
  final _b = TextEditingController();
  bool _show = false;

  @override
  void initState() {
    super.initState();
    void changed() {
      final t = _a.text;
      final ok = t.runes.length >= minPasswordLength && t == _b.text;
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
    final score = text.isEmpty ? 0 : estimatePasswordStrength(text).score;
    final labels = [
      l.frStrength0,
      l.frStrength1,
      l.frStrength2,
      l.frStrength3,
      l.frStrength4,
    ];
    return AutofillGroup(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            key: const ValueKey('sec-pw'),
            controller: _a,
            obscureText: !_show,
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
          TextField(
            key: const ValueKey('sec-pw2'),
            controller: _b,
            obscureText: !_show,
            autofillHints: const [AutofillHints.newPassword],
            decoration: InputDecoration(
              labelText: l.frPasswordAgain,
              errorText: _b.text.isNotEmpty && _b.text != text
                  ? l.frPasswordsDiffer
                  : null,
            ),
          ),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              key: const ValueKey('sec-suggest'),
              onPressed: () async {
                final crypto = await ref.read(cryptoProvider.future);
                final p = generatePassphrase(crypto.random);
                setState(() {
                  _a.text = p;
                  _b.text = p;
                  _show = true;
                });
              },
              child: Text(l.frSuggest),
            ),
          ),
        ],
      ),
    );
  }
}

Uint8List _bytes(String s) => Uint8List.fromList(utf8.encode(s));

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
      if (_outcome == KeyChangeOutcome.done ||
          _outcome == KeyChangeOutcome.offline) {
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
      builder: (context, keys) {
        final banner = outcomeBanner(l, _outcome);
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
          const SizedBox(height: 16),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: FilledButton(
              key: const ValueKey('sec-change'),
              onPressed:
                  _busy ||
                      _password == null ||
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
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: OutlinedButton.icon(
              key: const ValueKey('sec-key-copy'),
              icon: const Icon(Icons.copy),
              label: Text(l.frKeyCopy),
              onPressed: () async {
                final messenger = ScaffoldMessenger.of(context);
                final crypto = await ref.read(cryptoProvider.future);
                await ref
                    .read(keyClipboardProvider)
                    .copy(text, (b) => crypto.blake2b(Uint8List.fromList(b)));
                messenger.showSnackBar(SnackBar(content: Text(l.frKeyCopied)));
              },
            ),
          ),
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
class NewRecoveryKeyScreen extends StatefulWidget {
  const NewRecoveryKeyScreen({super.key});

  @override
  State<NewRecoveryKeyScreen> createState() => _NewRecoveryKeyScreenState();
}

class _NewRecoveryKeyScreenState extends State<NewRecoveryKeyScreen> {
  bool _busy = false;
  KeyChangeOutcome? _outcome;
  List<String>? _words;

  Future<void> _go(KeyChanges keys) async {
    setState(() {
      _busy = true;
      _outcome = null;
    });
    final (o, r) = await runKeyChange(keys, keys.newRecoveryKey);
    if (r != null) {
      final (result, key) = r;
      final outcome = outcomeOf(result);
      // A key that did not go out is not shown: it would not open.
      final words =
          outcome == KeyChangeOutcome.done ||
              outcome == KeyChangeOutcome.offline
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
    return _Page(
      title: l.sNewRecoveryKey,
      builder: (context, keys) {
        final words = _words;
        final banner = outcomeBanner(l, _outcome);
        if (words != null) {
          return [
            if (banner != null) ...[banner, const SizedBox(height: 16)],
            _KeyShown(
              words: words,
              onDone: () {
                setState(() => _words = null);
                context.pop();
              },
            ),
          ];
        }
        return [
          Text(l.secNewKeyText),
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
                  : () => _go(keys),
              child: Text(l.secNewKeyCreate),
            ),
          ),
        ];
      },
    );
  }
}

/// «Сменить главный ключ» (CRYPTO-4.5): explanation and password, then the
/// new recovery key, then the progress.
class RotateKeyScreen extends StatefulWidget {
  const RotateKeyScreen({super.key});

  @override
  State<RotateKeyScreen> createState() => _RotateKeyScreenState();
}

class _RotateKeyScreenState extends State<RotateKeyScreen> {
  String? _password;
  bool _busy = false;
  KeyChangeOutcome? _outcome;
  bool _lost = false;
  bool _pending = false;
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
    final bytes = _bytes(p);
    final (o, r) = await runKeyChange(keys, () => keys.rotate(bytes));
    bytes.fillRange(0, bytes.length, 0);
    final key = r?.recoveryKey;
    final words = key?.toWords();
    key?.dispose();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _outcome = o == KeyChangeOutcome.done ? null : o;
      _lost = r != null && !r.won && !r.pending;
      _pending = r?.pending ?? false;
      _words = words;
      // The fields are emptied: the password is not kept on screen.
      _password = null;
      _form++;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return _Page(
      title: l.sRotateMainKey,
      builder: (context, keys) {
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
            _KeyShown(
              words: words,
              onDone: () {
                setState(() => _words = null);
                context.go('/more/settings/rotation');
              },
            ),
          ];
        }
        final banner = outcomeBanner(l, _outcome);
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
  KeyChanges? _keys;

  Future<void> _run(KeyChanges keys) async {
    if (_running) return;
    setState(() {
      _running = true;
      _failed = false;
    });
    try {
      while (mounted &&
          identical(_keys, keys) &&
          keys.accountStatus == AccountStatus.ok &&
          !keys.rotationStatus().reencrypted) {
        final n = await keys.reencrypt(limit: reencryptStep);
        if (mounted) setState(() {});
        if (n == 0) break;
      }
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
      builder: (context, keys) {
        if (!identical(_keys, keys)) {
          _keys = keys;
          // Only with the account free (review of 3d).
          if (keys.accountStatus == AccountStatus.ok) {
            scheduleMicrotask(() => _run(keys));
          }
        }
        final s = keys.rotationStatus();
        final done = s.total - s.remaining - s.skipped.length;
        final until = DateFormat.yMMMMd(
          Localizations.localeOf(context).toLanguageTag(),
        ).format(clock.now().add(const Duration(days: 30)));
        return [
          Text(
            l.secProgress(done, s.total),
            key: const ValueKey('sec-progress'),
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          LinearProgressIndicator(value: s.total == 0 ? 1 : done / s.total),
          const SizedBox(height: 16),
          if (s.complete)
            Text(l.secComplete, key: const ValueKey('sec-complete'))
          else ...[
            if (!s.reencrypted)
              Text(l.secOldUntil(until), key: const ValueKey('sec-until')),
            if (s.oldAwaitingGc > 0) Text(l.secOldAwaiting(s.oldAwaitingGc)),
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
            if (_failed) outcomeBanner(l, KeyChangeOutcome.failed)!,
            if (!_running &&
                !s.reencrypted &&
                keys.accountStatus == AccountStatus.ok)
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: FilledButton(
                  key: const ValueKey('sec-resume'),
                  onPressed: () => _run(keys),
                  child: Text(l.secResume),
                ),
              ),
          ],
        ];
      },
    );
  }
}
