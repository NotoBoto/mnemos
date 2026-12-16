// The first-run wizard's screens (requirements 8.4; docs/ARCHITECTURE.md,
// section 10): one step at a time, «Далее» and «Назад», outside the shell.

import 'dart:convert';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../lock/secret_screen.dart';
import '../providers.dart';
import '../shell/destinations.dart';
import '../lock/app_lock.dart' show LockKind;
import '../lock/app_lock_screen.dart';
import '../lock/lock_providers.dart';
import 'first_run.dart';
import 'first_run_providers.dart';
import 'key_printer.dart';
import '../lock/outside_app.dart';

class FirstRunScreen extends ConsumerStatefulWidget {
  const FirstRunScreen({super.key});

  @override
  ConsumerState<FirstRunScreen> createState() => _FirstRunScreenState();
}

class _FirstRunScreenState extends ConsumerState<FirstRunScreen> {
  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    // Watched: the wizard lives while its screen does.
    final async = ref.watch(firstRunProvider);
    final w = async.value;
    if (w == null) {
      return Scaffold(
        body: Center(
          child: async.hasError
              ? Text(
                  ref.read(telegramSessionsProvider) == null
                      ? l.frNoTelegram
                      : l.frOther,
                  textAlign: TextAlign.center,
                )
              : const CircularProgressIndicator(),
        ),
      );
    }
    return ListenableBuilder(
      listenable: w,
      builder: (context, _) {
        if (w.stage == FirstRunStage.done) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!context.mounted) return;
            final store = ref.read(settingsStoreProvider);
            context.go(Section.byId(store.value('start_section')).path);
          });
        }
        return _Frame(wizard: w, child: _step(context, w));
      },
    );
  }

  Widget _step(BuildContext context, FirstRun w) => switch (w.stage) {
    FirstRunStage.welcome => _Welcome(w),
    // The recovery key (shown, checked or typed) is always out of
    // captures; the code and passwords are not (requirements 8.5).
    FirstRunStage.login => _Login(w),
    FirstRunStage.signedIn => const _SignedIn(),
    FirstRunStage.security => _Security(w),
    FirstRunStage.storages => _Storages(w),
    FirstRunStage.password => _Password(w),
    FirstRunStage.recoveryKey => SecretScreen(child: _RecoveryKey(w)),
    FirstRunStage.verifyKey => SecretScreen(child: _VerifyKey(w)),
    FirstRunStage.unlock => SecretScreen(child: _Unlock(w)),
    FirstRunStage.working || FirstRunStage.done => const _Working(),
    FirstRunStage.protect => _Protect(w),
    FirstRunStage.backup => _Question(
      w,
      setting: 'first_run_backup',
      title: (l) => l.frBackupTitle,
      text: (l) => l.frBackupText,
      yes: (l) => l.frEnableBackup,
      next: (on) => w.afterBackup(on: on),
    ),
    FirstRunStage.mirror => _Question(
      w,
      setting: 'first_run_mirror',
      title: (l) => l.frMirrorTitle,
      text: (l) => l.frMirrorText,
      next: (on) => w.afterMirror(on: on),
    ),
    FirstRunStage.ready => _Ready(w),
  };
}

/// Title bar with «Назад» (leaving the wizard before the storage is ready
/// logs the new session out), the problem line and the step.
class _Frame extends StatelessWidget {
  const _Frame({required this.wizard, required this.child});
  final FirstRun wizard;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final w = wizard;
    final canLeave =
        w.stage != FirstRunStage.welcome &&
        w.stage.index < FirstRunStage.working.index &&
        !w.busy;
    final later =
        w.place.phase == WizardPhase.setup &&
        w.stage != FirstRunStage.ready &&
        !w.busy;
    final problem = w.problem;
    // The system «Назад» goes one step back (dispatcher 16.12.2026); on
    // the first step it is the system's. A route that cannot pop tells
    // Android 16's predictive back that the app handles it.
    return PopScope(
      canPop: w.stage == FirstRunStage.welcome,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (w.back() == WizardBack.confirmLeave) _confirmLeave(context, w);
      },
      child: _scaffold(context, l, w, canLeave, later, problem),
    );
  }

  Widget _scaffold(
    BuildContext context,
    MnemosL10n l,
    FirstRun w,
    bool canLeave,
    bool later,
    FirstRunProblem? problem,
  ) {
    // The welcome and the final screen have no header: nothing to leave.
    final header =
        w.stage != FirstRunStage.welcome && w.stage != FirstRunStage.ready;
    return Scaffold(
      appBar: !header
          ? null
          : AppBar(
              automaticallyImplyLeading: false,
              titleSpacing: 24,
              title: _PhaseBar(place: w.place),
              actions: [
                if (canLeave)
                  TextButton(
                    key: const ValueKey('fr-cancel'),
                    onPressed: () => _confirmLeave(context, w),
                    child: Text(l.frCancel),
                  ),
                if (later)
                  TextButton(
                    key: const ValueKey('fr-finish-later'),
                    onPressed: () => _confirmLater(context, w),
                    child: Text(l.frFinishLater),
                  ),
                const SizedBox(width: 8),
              ],
            ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: ListView(
              padding: const EdgeInsets.all(24),
              children: [
                if (w.busy) const LinearProgressIndicator(),
                if (problem != null)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: SeverityBanner(
                      key: const ValueKey('fr-problem'),
                      severity: Severity.error,
                      text: _problemText(l, problem),
                    ),
                  ),
                child,
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _confirmLeave(BuildContext context, FirstRun w) async {
    final l = MnemosL10n.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(l.frCancelTitle),
        // The channel sentence only when a channel was made and not
        // finished (designer's package check).
        content: Text(
          w.leavesChannel
              ? '${l.frCancelText} ${l.frCancelChannel}'
              : l.frCancelText,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: Text(l.frStay),
          ),
          FilledButton(
            key: const ValueKey('fr-cancel-yes'),
            onPressed: () => Navigator.pop(c, true),
            child: Text(l.frCancel),
          ),
        ],
      ),
    );
    if (ok == true) await w.abandon();
  }

  /// «Закончить позже»: no threat of a logout, the storage exists.
  Future<void> _confirmLater(BuildContext context, FirstRun w) async {
    final l = MnemosL10n.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(l.frLaterTitle),
        content: Text(l.frLaterText),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: Text(l.frLaterContinue),
          ),
          TextButton(
            key: const ValueKey('fr-later-yes'),
            onPressed: () => Navigator.pop(c, true),
            child: Text(l.frLaterFinish),
          ),
        ],
      ),
    );
    if (ok == true) await w.finishLater();
  }
}

/// Four segments filled inside, and the phase with its step under them.
class _PhaseBar extends StatelessWidget {
  const _PhaseBar({required this.place});
  final WizardPlace place;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final s = Theme.of(context).colorScheme;
    final p = place.phase.index;
    final label = switch (place.phase) {
      WizardPhase.intro => l.frPhaseIntro,
      WizardPhase.login => l.frPhaseLogin,
      WizardPhase.storage when place.of > 0 => l.frPhaseStorage(
        place.step,
        place.of,
      ),
      WizardPhase.storage => l.frPhaseStorageOnly,
      WizardPhase.setup => l.frPhaseSetup,
    };
    double fill(int i) => i < p
        ? 1
        : i > p
        ? 0
        : place.of > 0
        ? place.step / place.of
        : 0.5;
    return Semantics(
      key: const ValueKey('fr-phase'),
      label: label,
      excludeSemantics: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              for (var i = 0; i < WizardPhase.values.length; i++) ...[
                if (i > 0) const SizedBox(width: 4),
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: LinearProgressIndicator(
                      value: fill(i),
                      minHeight: 4,
                      backgroundColor: s.surfaceContainerHighest,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 6),
          Text(label, style: Theme.of(context).textTheme.labelMedium),
        ],
      ),
    );
  }
}

/// The place of the coin until the identity is in the app (the user has
/// not allowed it yet): a plain circle.
class _CoinPlaceholder extends StatelessWidget {
  const _CoinPlaceholder({this.size = 96});
  final double size;

  @override
  Widget build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    return Center(
      child: Container(
        key: const ValueKey('fr-coin'),
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: s.primaryContainer,
          border: Border.all(color: s.primary, width: 2),
        ),
      ),
    );
  }
}

String _problemText(MnemosL10n l, FirstRunProblem p) => switch (p) {
  FirstRunProblem.cannotCreateChannel => l.frCannotCreate,
  FirstRunProblem.channelUnfit => l.frChannelUnfit,
  FirstRunProblem.channelNotEmpty => l.frChannelNotEmpty,
  FirstRunProblem.wrongPassword => l.frWrongPassword,
  FirstRunProblem.wrongRecoveryKey => l.frWrongRecoveryKey,
  FirstRunProblem.wrongWords => l.frWrongWords,
  FirstRunProblem.network => l.frNetwork,
  FirstRunProblem.other => l.frOther,
};

Widget _title(BuildContext context, String text) => Padding(
  padding: const EdgeInsets.only(bottom: 16),
  child: Semantics(
    header: true,
    child: Text(text, style: Theme.of(context).textTheme.headlineSmall),
  ),
);

Widget _next(
  String label,
  VoidCallback? onPressed, {
  Key key = const ValueKey('fr-next'),
}) => Padding(
  padding: const EdgeInsets.only(top: 24),
  child: Align(
    alignment: AlignmentDirectional.centerEnd,
    child: FilledButton(key: key, onPressed: onPressed, child: Text(label)),
  ),
);

class _Welcome extends StatelessWidget {
  const _Welcome(this.w);
  final FirstRun w;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 24),
        const _CoinPlaceholder(size: 120),
        const SizedBox(height: 32),
        _title(context, l.frWelcomeTitle),
        Text(l.frWelcomeText),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton(
            key: const ValueKey('fr-how'),
            style: TextButton.styleFrom(padding: EdgeInsets.zero),
            onPressed: () => showHelpSheet(
              context,
              title: l.frHowItWorksTitle,
              paragraphs: [
                l.frTrustCode,
                l.frTrustSession,
                l.frTrustDevices,
                l.frTrustChannel,
                l.frWelcomeRisks,
              ],
            ),
            // Long links wrap (designer's package check).
            child: Text(l.frHowItWorks, softWrap: true),
          ),
        ),
        Text(l.frUsesApi, style: Theme.of(context).textTheme.bodySmall),
        _next(l.frStart, w.busy ? null : w.begin),
      ],
    );
  }
}

class _Login extends StatefulWidget {
  const _Login(this.w);
  final FirstRun w;

  @override
  State<_Login> createState() => _LoginState();
}

class _LoginState extends State<_Login> {
  final _field = TextEditingController();
  final _focus = FocusNode();
  LoginStep? _shown;
  LoginProblem? _problem;

  @override
  void dispose() {
    _field.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _submit(Future<void> Function(String) f) async {
    final v = _field.text.trim();
    if (v.isEmpty) return;
    await _try(() => f(v));
  }

  /// A request is on its way: a second tap or the keyboard's «OK» after
  /// «Далее» is not sent again (live run 16.12.2026: the second phone
  /// number, refused by TDLib after the first was accepted, showed «Что-то
  /// пошло не так» over the code step).
  bool _busy = false;

  /// A refused answer stays on the same step with its reason. An answer to a
  /// step that is already gone is dropped.
  Future<void> _try(Future<void> Function() f) async {
    if (_busy) return;
    final s = widget.w.session!;
    final asked = s.step;
    setState(() {
      _busy = true;
      _problem = null;
    });
    try {
      await f();
    } on LoginProblem catch (p) {
      _debugLog('${asked.runtimeType} refused: ${p.code} (${p.kind.name})');
      if (mounted && identical(s.step, asked)) setState(() => _problem = p);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final s = widget.w.session!;
    final step = s.step;
    if (step.runtimeType != _shown.runtimeType) {
      _shown = step;
      if (step is LoginCode) {
        _debugLog('code: ${step.delivery.name}, next: ${step.next?.name}');
      }
      _field.clear();
      _problem = null;
    }
    final problem = _problem;
    final children = <Widget>[];
    Widget field(String label, {bool obscure = false, TextInputType? type}) =>
        TextField(
          key: const ValueKey('fr-field'),
          controller: _field,
          focusNode: _focus,
          autofocus: true,
          obscureText: obscure,
          keyboardType: type,
          autofillHints: obscure ? const [AutofillHints.password] : null,
          decoration: InputDecoration(
            labelText: label,
            // A pause from Telegram is «waiting», shown above (8.1).
            errorText: problem == null || _isWait(problem)
                ? null
                : _loginProblem(l, problem),
          ),
          onSubmitted: (_) => _submitFor(step),
        );
    if (problem != null && _isWait(problem)) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: SeverityBanner(
            key: const ValueKey('fr-login-wait'),
            severity: Severity.waiting,
            text: _loginProblem(l, problem),
          ),
        ),
      );
    }
    switch (step) {
      case LoginStarting():
        children.add(const Center(child: CircularProgressIndicator()));
      case LoginPhone():
        children
          ..add(_title(context, l.frPhoneTitle))
          ..add(Text(l.frPhoneText))
          ..add(field(l.frPhone, type: TextInputType.phone))
          ..add(
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                key: const ValueKey('fr-qr'),
                onPressed: () => _try(s.requestQr),
                child: Text(l.frUseQr),
              ),
            ),
          )
          ..add(_next(l.frNext, () => _submitFor(step)));
      case LoginCode():
        children
          ..add(_title(context, l.frCodeTitle))
          ..add(Text(_delivery(l, step.delivery)));
        if (step.phone.isNotEmpty) {
          final shown = step.phone.startsWith('+')
              ? step.phone
              : '+${step.phone}';
          children.add(
            Text(key: const ValueKey('fr-code-phone'), l.frCodeSentTo(shown)),
          );
        }
        children.add(field(l.frCode, type: TextInputType.number));
        if (step.next != null) {
          children.add(
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                onPressed: () => _try(s.resendCode),
                child: Text(l.frResend),
              ),
            ),
          );
        }
        children.add(_next(l.frNext, () => _submitFor(step)));
      case LoginPassword():
        children
          ..add(_title(context, l.frTwoFaTitle))
          ..add(Text(l.frTwoFaText))
          ..add(field(l.frTwoFa, obscure: true));
        if (step.hint.isNotEmpty) children.add(Text(l.frHint(step.hint)));
        children.add(_next(l.frNext, () => _submitFor(step)));
      case LoginQr():
        children
          ..add(_title(context, l.frQrTitle))
          ..add(Text(l.frQrText))
          ..add(const SizedBox(height: 16))
          ..add(
            Center(
              child: QrView(data: step.link, semanticLabel: l.frQrLabel),
            ),
          );
      case LoginNeedsRegistration():
        children
          ..add(_title(context, l.frNoAccountTitle))
          ..add(Text(l.frNoAccountText));
      case LoginNeedsOfficialApp():
        children
          ..add(_title(context, l.frOfficialTitle))
          ..add(Text(l.frOfficialText));
      case LoginCheckFailed():
        children
          ..add(_title(context, l.frCheckFailedTitle))
          ..add(Text(l.frNetwork))
          ..add(_next(l.frRetry, () => _try(s.retry)));
      case LoginRefused():
        children
          ..add(_title(context, l.frRefusedTitle))
          ..add(Text(l.frRefusedText));
      case LoginReady():
        children.add(const Center(child: CircularProgressIndicator()));
      case LoginClosed():
        children.add(Text(l.frOther));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }

  void _submitFor(LoginStep step) {
    final s = widget.w.session!;
    switch (step) {
      case LoginPhone():
        _submit(s.submitPhone);
      case LoginCode():
        _submit(s.submitCode);
      case LoginPassword():
        _submit(s.submitPassword);
      default:
    }
  }
}

/// Login answers in a debug build's console, for live runs: the Telegram
/// error code and how the code went, never the number or the code itself.
/// The diagnostic log of the app is not connected yet.
void _debugLog(String line) {
  if (kDebugMode) debugPrint('mnemos.login $line');
}

String _delivery(MnemosL10n l, CodeDelivery d) => switch (d) {
  CodeDelivery.telegram => l.frCodeInTelegram,
  CodeDelivery.sms => l.frCodeBySms,
  CodeDelivery.call => l.frCodeByCall,
  CodeDelivery.other => l.frCodeOther,
};

bool _isWait(LoginProblem p) => p.kind == LoginProblemKind.tooManyAttempts;

String _loginProblem(MnemosL10n l, LoginProblem p) => switch (p.kind) {
  LoginProblemKind.phoneInvalid => l.frBadPhone,
  LoginProblemKind.codeInvalid => l.frBadCode,
  LoginProblemKind.codeExpired => l.frCodeExpired,
  LoginProblemKind.passwordInvalid => l.frWrongPassword,
  LoginProblemKind.tooManyAttempts => l.frTooMany(_minutes(p.waitSeconds)),
  LoginProblemKind.phoneBanned => l.frPhoneBanned,
  LoginProblemKind.network => l.frNetwork,
  LoginProblemKind.other => l.frOther,
};

int _minutes(int seconds) => (seconds + 59) ~/ 60;

class _Security extends StatelessWidget {
  const _Security(this.w);
  final FirstRun w;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    // Unknown when Telegram did not answer: the step goes on without it
    // (review).
    final s = w.security;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(context, l.frSecurityTitle),
        if (s != null) Text(l.frTtlText(s.ttlDays)),
        if (s != null && s.ttlDays < 365)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              key: const ValueKey('fr-ttl'),
              onPressed: w.busy ? null : w.lengthenTtl,
              child: Text(l.frTtlLengthen),
            ),
          ),
        const SizedBox(height: 16),
        if (s != null) Text(s.hasPassword ? l.frTwoFaOn : l.frTwoFaOff),
        _next(l.frNext, w.busy ? null : w.afterSecurity),
      ],
    );
  }
}

class _Storages extends StatelessWidget {
  const _Storages(this.w);
  final FirstRun w;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final storages = w.channels
        .where((c) => c.kind != StorageChannelKind.other)
        .toList();
    final others = w.channels
        .where((c) => c.kind == StorageChannelKind.other)
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(context, l.frStoragesTitle),
        if (storages.isEmpty && !w.restricted) Text(l.frStoragesNone),
        for (final c in storages)
          ListTile(
            key: ValueKey('fr-ch-${c.chatId}'),
            title: Text(c.title),
            subtitle: Text(
              c.kind == StorageChannelKind.storage
                  ? l.frStorageFound
                  : l.frStorageUnfinished,
            ),
            trailing: Wrap(
              spacing: 8,
              children: [
                if (c.kind == StorageChannelKind.unfinished && c.isOwner)
                  TextButton(
                    onPressed: w.busy ? null : () => _delete(context, c),
                    child: Text(l.frDelete),
                  ),
                FilledButton.tonal(
                  onPressed: w.busy
                      ? null
                      : () => c.kind == StorageChannelKind.storage
                            ? w.connect(c)
                            : w.useChannel(c),
                  child: Text(
                    c.kind == StorageChannelKind.storage
                        ? l.frConnect
                        : l.frFinish,
                  ),
                ),
              ],
            ),
          ),
        if (w.restricted) ...[
          const SizedBox(height: 16),
          Text(l.frRestrictedText),
          for (final c in others)
            ListTile(
              key: ValueKey('fr-ch-${c.chatId}'),
              title: Text(c.title),
              subtitle: Text(
                c.check.holdsWrites
                    ? l.frChannelUnfit
                    : c.isOwner
                    ? l.frChannelEmpty
                    : l.frNotOwner,
              ),
              trailing: FilledButton.tonal(
                onPressed: w.busy || c.check.holdsWrites
                    ? null
                    : () => w.useChannel(c),
                child: Text(l.frUse),
              ),
            ),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              onPressed: w.busy ? null : w.findStorages,
              child: Text(l.frRefresh),
            ),
          ),
        ] else
          _next(
            l.frCreateNew,
            w.busy ? null : w.createNew,
            key: const ValueKey('fr-create'),
          ),
      ],
    );
  }

  Future<void> _delete(BuildContext context, FoundChannel c) async {
    final l = MnemosL10n.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l.frDeleteTitle),
        content: Text(l.frDeleteText(c.title)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l.frStay),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l.frDelete),
          ),
        ],
      ),
    );
    if (ok == true) await w.deleteUnfinished(c);
  }
}

class _Password extends ConsumerStatefulWidget {
  const _Password(this.w);
  final FirstRun w;

  @override
  ConsumerState<_Password> createState() => _PasswordState();
}

class _PasswordState extends ConsumerState<_Password> {
  final _a = TextEditingController();
  final _b = TextEditingController();
  bool _show = false;

  @override
  void initState() {
    super.initState();
    _a.addListener(() => setState(() {}));
    _b.addListener(() => setState(() {}));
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
    final long = text.runes.length >= minPasswordLength;
    final same = text == _b.text;
    final score = text.isEmpty ? 0 : estimatePasswordStrength(text).score;
    final labels = [
      l.frStrength0,
      l.frStrength1,
      l.frStrength2,
      l.frStrength3,
      l.frStrength4,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(context, l.frPasswordTitle),
        Text(l.frPasswordText(minPasswordLength)),
        const SizedBox(height: 16),
        TextField(
          key: const ValueKey('fr-pw'),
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
          key: const ValueKey('fr-pw2'),
          controller: _b,
          obscureText: !_show,
          decoration: InputDecoration(
            labelText: l.frPasswordAgain,
            errorText: _b.text.isNotEmpty && !same ? l.frPasswordsDiffer : null,
          ),
        ),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton(
            key: const ValueKey('fr-suggest'),
            onPressed: () async {
              final crypto = await ref.read(firstRunCryptoProvider.future);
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
        _next(
          l.frNext,
          long && same
              ? () {
                  final bytes = Uint8List.fromList(utf8.encode(_a.text));
                  _a.clear();
                  _b.clear();
                  widget.w.setPassword(bytes);
                }
              : null,
        ),
      ],
    );
  }
}

class _RecoveryKey extends ConsumerWidget {
  const _RecoveryKey(this.w);
  final FirstRun w;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = MnemosL10n.of(context);
    final words = w.recoveryWords;
    // file_selector cannot save on Android: there the system print dialog
    // prints the key or saves it as a PDF (key_printer.dart).
    final canSave = ref.watch(platformProvider).isDesktop;
    final printer = ref.watch(keyPrinterProvider);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(context, l.frKeyTitle),
        Text(l.frKeyText),
        const SizedBox(height: 16),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (var i = 0; i < words.length; i++)
              Chip(label: Text('${i + 1}. ${words[i]}')),
          ],
        ),
        const SizedBox(height: 16),
        Center(
          child: QrView(data: w.recoveryText, semanticLabel: l.frKeyQrLabel),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          children: [
            if (canSave)
              OutlinedButton.icon(
                key: const ValueKey('fr-key-save'),
                icon: const Icon(Icons.save_alt),
                label: Text(l.frKeySave),
                onPressed: () => _save(context),
              ),
            if (printer != null)
              OutlinedButton.icon(
                key: const ValueKey('fr-key-print'),
                icon: const Icon(Icons.print_outlined),
                label: Text(l.frKeyPrint),
                onPressed: () => _print(context, printer),
              ),
            OutlinedButton.icon(
              icon: const Icon(Icons.copy),
              label: Text(l.frKeyCopy),
              onPressed: () =>
                  Clipboard.setData(ClipboardData(text: w.recoveryText)),
            ),
          ],
        ),
        if (canSave) ...[const SizedBox(height: 8), Text(l.frKeyFileWarning)],
        if (printer != null) ...[
          const SizedBox(height: 8),
          Text(l.frKeyPrintWarning),
        ],
        _next(l.frKeyWritten, w.toVerify),
      ],
    );
  }

  Future<void> _print(BuildContext context, KeyPrinter printer) async {
    final l = MnemosL10n.of(context);
    final page = recoveryKeyPage(
      title: l.frKeyTitle,
      header: l.frKeyFileHeader,
      words: w.recoveryWords,
    );
    final ok = await OutsideApp.run(() => printer.print(page));
    if (!ok && context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(l.frKeyPrintFailed)));
    }
  }

  Future<void> _save(BuildContext context) async {
    final l = MnemosL10n.of(context);
    final loc = await OutsideApp.run(
      () => getSaveLocation(suggestedName: 'mnemos-recovery-key.txt'),
    );
    if (loc == null) return;
    final words = w.recoveryWords;
    final lines = [
      l.frKeyFileHeader,
      '',
      for (var i = 0; i < words.length; i++) '${i + 1}. ${words[i]}',
      '',
    ];
    final data = Uint8List.fromList(utf8.encode(lines.join('\n')));
    try {
      await XFile.fromData(data, mimeType: 'text/plain').saveTo(loc.path);
    } on Object {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(l.frKeySaveFailed)));
      }
    } finally {
      data.fillRange(0, data.length, 0);
    }
  }
}

class _VerifyKey extends StatefulWidget {
  const _VerifyKey(this.w);
  final FirstRun w;

  @override
  State<_VerifyKey> createState() => _VerifyKeyState();
}

class _VerifyKeyState extends State<_VerifyKey> {
  final _a = TextEditingController();
  final _b = TextEditingController();

  @override
  void dispose() {
    _a.dispose();
    _b.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final w = widget.w;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(context, l.frVerifyTitle),
        Text(l.frVerifyText),
        TextField(
          key: const ValueKey('fr-w1'),
          controller: _a,
          autocorrect: false,
          decoration: InputDecoration(
            labelText: l.frWordNo(w.checkWords[0] + 1),
          ),
        ),
        TextField(
          key: const ValueKey('fr-w2'),
          controller: _b,
          autocorrect: false,
          decoration: InputDecoration(
            labelText: l.frWordNo(w.checkWords[1] + 1),
          ),
        ),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton(onPressed: w.backToKey, child: Text(l.frBack)),
        ),
        _next(
          l.frCreate,
          w.busy ? null : () => w.verifyAndCreate(_a.text, _b.text),
        ),
      ],
    );
  }
}

class _Unlock extends StatefulWidget {
  const _Unlock(this.w);
  final FirstRun w;

  @override
  State<_Unlock> createState() => _UnlockState();
}

class _UnlockState extends State<_Unlock> {
  final _field = TextEditingController();
  bool _words = false;

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  void _go() {
    final w = widget.w;
    final t = _field.text;
    _field.clear();
    if (_words) {
      w.unlock(
        words: t
            .split(RegExp(r'[\s,.;:0-9]+'))
            .where((s) => s.isNotEmpty)
            .toList(),
      );
    } else {
      w.unlock(password: Uint8List.fromList(utf8.encode(t)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(context, l.frUnlockTitle),
        SegmentedButton<bool>(
          segments: [
            ButtonSegment(value: false, label: Text(l.frPassword)),
            ButtonSegment(value: true, label: Text(l.frKeyWords)),
          ],
          selected: {_words},
          onSelectionChanged: (s) => setState(() {
            _words = s.single;
            _field.clear();
          }),
        ),
        const SizedBox(height: 16),
        TextField(
          key: const ValueKey('fr-unlock'),
          controller: _field,
          obscureText: !_words,
          minLines: _words ? 3 : 1,
          maxLines: _words ? 6 : 1,
          autocorrect: false,
          decoration: InputDecoration(
            labelText: _words ? l.frKeyWordsHint : l.frPassword,
          ),
        ),
        _next(l.frConnect, widget.w.busy ? null : _go),
      ],
    );
  }
}

class _Working extends StatelessWidget {
  const _Working();

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return Column(
      children: [
        const SizedBox(height: 48),
        const CircularProgressIndicator(),
        const SizedBox(height: 16),
        Text(l.frWorking),
      ],
    );
  }
}

/// «Бэкап фото» and «Зеркало»: the answer is remembered (stages 5 and 7
/// act on it).
class _Question extends ConsumerWidget {
  const _Question(
    this.w, {
    required this.setting,
    required this.title,
    required this.text,
    required this.next,
    this.yes,
  });
  final FirstRun w;
  final String setting;
  final String Function(MnemosL10n) title;
  final String Function(MnemosL10n) text;
  final String Function(MnemosL10n)? yes;
  final void Function(bool on) next;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = MnemosL10n.of(context);
    Future<void> answer(String v) async {
      await ref.read(settingsStoreProvider).set(setting, v);
      next(v == 'yes');
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(context, title(l)),
        Text(text(l)),
        const SizedBox(height: 24),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: 8,
          children: [
            TextButton(
              key: const ValueKey('fr-later'),
              onPressed: () => answer('later'),
              child: Text(l.frLater),
            ),
            FilledButton(
              key: const ValueKey('fr-yes'),
              onPressed: () => answer('yes'),
              child: Text(yes?.call(l) ?? l.frYes),
            ),
          ],
        ),
      ],
    );
  }
}

/// «Защитите приложение» (requirements 8.4): a PIN or app password now,
/// or later in the settings.
class _Protect extends ConsumerWidget {
  const _Protect(this.w);
  final FirstRun w;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = MnemosL10n.of(context);
    final lock = ref.watch(appLockProvider).value;
    Future<void> set(LockKind kind) async {
      if (lock == null) return;
      if (await setLockSecret(context, lock, kind)) w.afterProtect(on: true);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(context, l.frProtectTitle),
        Text(l.frProtectText),
        const SizedBox(height: 24),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: 8,
          runSpacing: 8,
          children: [
            TextButton(
              key: const ValueKey('fr-protect-skip'),
              onPressed: () => w.afterProtect(on: false),
              child: Text(l.frProtectSkip),
            ),
            OutlinedButton(
              key: const ValueKey('fr-protect-password'),
              onPressed: lock == null ? null : () => set(LockKind.password),
              child: Text(l.alSetPassword),
            ),
            FilledButton(
              key: const ValueKey('fr-protect-pin'),
              onPressed: lock == null ? null : () => set(LockKind.pin),
              child: Text(l.alSetPin),
            ),
          ],
        ),
      ],
    );
  }
}

/// «Вход выполнен»: a check mark for a moment, no buttons.
class _SignedIn extends StatelessWidget {
  const _SignedIn();

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final s = Theme.of(context).colorScheme;
    return Semantics(
      liveRegion: true,
      child: Column(
        key: const ValueKey('fr-signed-in'),
        children: [
          const SizedBox(height: 64),
          Icon(Icons.check_circle_outline, size: 72, color: s.primary),
          const SizedBox(height: 16),
          Text(l.frSignedIn, style: Theme.of(context).textTheme.titleLarge),
        ],
      ),
    );
  }
}

/// «Хранилище готово» (or «подключено»): what is done and what is left for
/// later; required (designer's review of package 1).
class _Ready extends ConsumerWidget {
  const _Ready(this.w);
  final FirstRun w;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = MnemosL10n.of(context);
    // The lock as it is now (a step back and «Пропустить» does not undo a
    // PIN set before; review).
    final lockOn =
        ref.watch(appLockProvider).value?.enabled ?? w.lockOn == true;
    final s = Theme.of(context).colorScheme;
    Widget row(String text, {required bool done}) => ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(
        done ? Icons.check_circle_outline : Icons.schedule,
        color: done ? s.primary : s.onSurfaceVariant,
      ),
      title: Text(done ? text : l.frDoneLater(text)),
    );
    return Column(
      key: const ValueKey('fr-ready'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 24),
        const _CoinPlaceholder(size: 104),
        const SizedBox(height: 24),
        _title(context, w.createdHere ? l.frReadyTitle : l.frConnectedTitle),
        if (!w.createdHere)
          Text(l.frConnectedText)
        else if (w.backupOn == true)
          Text(l.frReadyBackup),
        const SizedBox(height: 8),
        if (w.createdHere) row(l.frDoneKeys, done: true),
        row(l.frDoneLock, done: lockOn),
        if (w.askBackup) row(l.frDoneBackup, done: w.backupOn == true),
        row(l.frDoneMirror, done: w.mirrorOn == true),
        _next(l.frOpenApp, w.done, key: const ValueKey('fr-open')),
      ],
    );
  }
}
