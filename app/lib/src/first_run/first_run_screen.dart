// The first-run wizard's screens (requirements 8.4; docs/ARCHITECTURE.md,
// section 10): one step at a time, «Далее» and «Назад», outside the shell.

import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../brand/brand.dart';
import '../lock/secret_screen.dart';
import '../providers.dart';
import '../shell/destinations.dart';
import 'first_run.dart';
import 'first_run_providers.dart';
import '../system_ui.dart';

class FirstRunScreen extends ConsumerStatefulWidget {
  const FirstRunScreen({super.key});

  @override
  ConsumerState<FirstRunScreen> createState() => _FirstRunScreenState();
}

/// Out of the wizard to the start section. Closing the wizard removes an
/// unfinished profile ([FirstRun.abandon] on dispose).
void _toApp(BuildContext context, WidgetRef ref) {
  if (!context.mounted) return;
  final store = ref.read(settingsStoreProvider);
  context.go(Section.byId(store.value('start_section')).path);
}

class _FirstRunScreenState extends ConsumerState<FirstRunScreen> {
  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    // Watched: the wizard lives while its screen does.
    final async = ref.watch(firstRunProvider);
    final w = async.value;
    if (w != null || async.hasError) SplashRelease.ready();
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
            if (context.mounted) _toApp(context, ref);
          });
        }
        return _Frame(
          wizard: w,
          onLeave: () => _toApp(context, ref),
          child: _step(context, w),
        );
      },
    );
  }

  Widget _step(BuildContext context, FirstRun w) => switch (w.stage) {
    // Adding a profile (4d): the welcome has a way back to the app.
    FirstRunStage.welcome when w.adding => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton.icon(
            key: const ValueKey('fr-back-to-app'),
            icon: const Icon(Icons.arrow_back),
            label: Text(MnemosL10n.of(context).frBackToApp),
            onPressed: () => _toApp(context, ref),
          ),
        ),
        _Welcome(w),
      ],
    ),
    FirstRunStage.welcome => _Welcome(w),
    // The recovery key (shown, checked or typed) is always out of
    // captures; the code and passwords are not (requirements 8.5).
    FirstRunStage.login => LoginForm(w),
    // A further storage's own login: the same screen for its own client.
    FirstRunStage.extraLogin => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(
          context,
          MnemosL10n.of(context).frExtraLoginTitle(w.extraTarget?.title ?? ''),
        ),
        Text(MnemosL10n.of(context).frExtraLoginText),
        const SizedBox(height: 16),
        LoginForm(w, key: ValueKey('fr-extra-${w.extraTarget?.chatId}')),
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: TextButton(
            key: const ValueKey('fr-later'),
            onPressed: w.busy ? null : w.later,
            child: Text(MnemosL10n.of(context).frConnectLater),
          ),
        ),
      ],
    ),
    FirstRunStage.signedIn => const _SignedIn(),
    FirstRunStage.storages => _Storages(w, onLeave: () => _toApp(context, ref)),
    FirstRunStage.searchFailed => _SearchFailed(w),
    FirstRunStage.secondDevice => _SecondDevice(w),
    FirstRunStage.firstDeviceGone => _FirstDeviceGone(w),
    FirstRunStage.startOver => _StartOver(w),
    FirstRunStage.unlock => SecretScreen(child: _Unlock(w)),
    FirstRunStage.working || FirstRunStage.done => _Working(w),
  };
}

/// Title bar with «Назад» (leaving the wizard before the storage is ready
/// logs the new session out), the problem line and the step.
class _Frame extends StatelessWidget {
  const _Frame({
    required this.wizard,
    required this.child,
    required this.onLeave,
  });
  final FirstRun wizard;
  final Widget child;

  /// Back to the app (adding a profile).
  final VoidCallback onLeave;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final w = wizard;
    final canLeave =
        w.stage != FirstRunStage.welcome &&
        w.stage.index < FirstRunStage.working.index &&
        !w.busy;
    final problem = w.problem;
    // The system «Назад» goes one step back (dispatcher 16.12.2026); on
    // the first step it is the system's. A route that cannot pop tells
    // Android 16's predictive back that the app handles it.
    return PopScope(
      canPop: w.stage == FirstRunStage.welcome && !w.adding,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (w.stage == FirstRunStage.welcome) {
          // Adding a profile: «Назад» returns to the app.
          onLeave();
          return;
        }
        if (w.back() == WizardBack.confirmLeave) _confirmLeave(context, w);
      },
      child: _scaffold(context, l, w, canLeave, problem),
    );
  }

  Widget _scaffold(
    BuildContext context,
    MnemosL10n l,
    FirstRun w,
    bool canLeave,
    FirstRunProblem? problem,
  ) {
    // The welcome has no header: nothing to leave.
    final header = w.stage != FirstRunStage.welcome;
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
                const SizedBox(width: 8),
              ],
            ),
      body: _WizardHero.around(
        context,
        w,
        SafeArea(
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
                        // A pause from Telegram is «waiting» (8.1).
                        severity: problem == FirstRunProblem.wait
                            ? Severity.waiting
                            : Severity.error,
                        text: _problemText(context, l, problem, w.waitUntil),
                      ),
                    ),
                  child,
                ],
              ),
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
    if (ok != true) return;
    await w.abandon();
    // Adding a profile: «Прервать» returns to the app.
    if (w.adding) onLeave();
  }
}

/// The panel left of the wizard on a wide window (the designer's PC
/// wizard): the splash on the welcome, then the coin with «MNEMOS» and the
/// four phases, the current one marked.
class _WizardHero extends StatelessWidget {
  const _WizardHero(this.w);
  final FirstRun w;

  /// From this window width on (a PC window, a tablet across).
  static const minWidth = 960.0;

  static bool shown(BuildContext context) =>
      MediaQuery.sizeOf(context).width >= minWidth;

  static Widget around(BuildContext context, FirstRun w, Widget body) {
    if (!shown(context)) return body;
    final width = (MediaQuery.sizeOf(context).width * .34).clamp(320.0, 440.0);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(width: width, child: _WizardHero(w)),
        Expanded(child: body),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final theme = Theme.of(context);
    final s = theme.colorScheme;
    final Widget content;
    if (w.stage == FirstRunStage.welcome) {
      content = const BrandImage(
        BrandArt.splash,
        key: ValueKey('fr-coin'),
        width: 300,
      );
    } else {
      final now = w.place.phase.index;
      String name(WizardPhase p) => switch (p) {
        WizardPhase.intro => l.frPhaseIntro,
        WizardPhase.login => l.frPhaseLogin,
        WizardPhase.storage => l.frPhaseStorageOnly,
      };
      content = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 48),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const BrandImage(BrandArt.lockup, width: 200),
            const SizedBox(height: 24),
            // The phase bar above says the same to the screen reader.
            ExcludeSemantics(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final p in WizardPhase.values)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Text(
                        p.index < now ? '✓ ${name(p)}' : name(p),
                        style: theme.textTheme.titleSmall?.copyWith(
                          color: p.index == now
                              ? s.primary
                              : p.index < now
                              ? s.onSurfaceVariant
                              : s.outline,
                          fontWeight: p.index == now ? FontWeight.w600 : null,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      );
    }
    return ColoredBox(
      key: const ValueKey('fr-hero'),
      color: s.surfaceContainerLow,
      child: Stack(
        children: [
          // A short window: the panel scales down, never overflows.
          Positioned.fill(
            bottom: 64,
            child: Center(
              child: FittedBox(fit: BoxFit.scaleDown, child: content),
            ),
          ),
          const Positioned(
            left: 40,
            right: 40,
            bottom: 28,
            child: Opacity(
              opacity: .35,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: BrandImage(BrandArt.meander),
              ),
            ),
          ),
        ],
      ),
    );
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

String _problemText(
  BuildContext context,
  MnemosL10n l,
  FirstRunProblem p,
  DateTime? waitUntil,
) => switch (p) {
  FirstRunProblem.cannotCreateChannel => l.frCannotCreate,
  FirstRunProblem.channelUnfit => l.frChannelUnfit,
  FirstRunProblem.channelNotEmpty => l.frChannelNotEmpty,
  FirstRunProblem.wrongPassword => l.frWrongPassword,
  FirstRunProblem.wrongRecoveryKey => l.frWrongRecoveryKey,
  FirstRunProblem.stillNoPassword => l.frStillNoPassword,
  FirstRunProblem.notDeleted => l.frNotDeleted,
  FirstRunProblem.otherAccount => l.frOtherAccount,
  // The time of the login steps' pause (stage 3 review, minor 3).
  FirstRunProblem.wait =>
    waitUntil == null ? l.frFloodWait : l.frWaitAt(_when(context, waitUntil)),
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
        // On the PC the panel beside shows it (designer's PC wizard).
        if (!_WizardHero.shown(context))
          const Center(
            child: BrandImage(
              BrandArt.splash,
              key: ValueKey('fr-coin'),
              width: 210,
            ),
          ),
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

/// The Telegram login (requirements 8.4): the method cards, the number,
/// the code, the cloud password or the QR code — of the wizard, or of a
/// profile whose session ended ([LoginFlow]).
class LoginForm extends ConsumerStatefulWidget {
  const LoginForm(this.w, {super.key});
  final LoginFlow w;

  @override
  ConsumerState<LoginForm> createState() => _LoginState();
}

class _LoginState extends ConsumerState<LoginForm> {
  final _field = TextEditingController();
  final _focus = FocusNode();
  Object? _shown;
  LoginProblem? _problem;
  bool _show = false;

  /// The country picked in the list; a shared code (+7) keeps it while the
  /// number still starts with that code.
  Country? _country;
  final _countryFocus = FocusNode();

  Future<void> _pickCountry() async {
    final c = await showModalBottomSheet<Country>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => const _CountrySheet(),
    );
    if (c == null || !mounted) return;
    final text = withCountryCode(_field.text, c);
    setState(() {
      _country = c;
      _field.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
    });
    _focus.requestFocus();
  }

  /// The QR code was on screen before the cloud password (8.4 mockup:
  /// «Код отсканирован»).
  bool _afterQr = false;

  /// When the code can be sent the other way, and when a pause from
  /// Telegram ends. Counted from the clock, not from timer ticks: timers
  /// stop while a phone sleeps (review of D4); the timer only repaints.
  DateTime? _resendAt;
  DateTime? _waitAt;
  Timer? _tick;

  int _left(DateTime? at) {
    if (at == null) return 0;
    final ms = at.difference(clock.now()).inMilliseconds;
    return ms <= 0 ? 0 : (ms + 999) ~/ 1000;
  }

  int get _resendLeft => _left(_resendAt);
  int get _waitLeft => _left(_waitAt);

  @override
  void dispose() {
    _tick?.cancel();
    _countryFocus.dispose();
    _field.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _count() {
    if (_tick != null || (_resendLeft <= 0 && _waitLeft <= 0)) return;
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() {
        if (_waitAt != null && _waitLeft == 0) {
          // The pause is over: the field comes back.
          _waitAt = null;
          _problem = null;
        }
        if (_resendLeft <= 0 && _waitLeft <= 0) {
          _tick?.cancel();
          _tick = null;
        }
      });
    });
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
      if (mounted && identical(s.step, asked)) {
        setState(() {
          _problem = p;
          if (_isWait(p) && p.waitSeconds > 0) {
            _waitAt = clock.now().add(Duration(seconds: p.waitSeconds));
            _count();
          }
          // A refused code is not sent again by Enter (review of D4).
          if (p.kind == LoginProblemKind.codeInvalid) _field.clear();
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// The phone number is typed (the card «По номеру телефона», «Изменить»
  /// on the code step, «Другой номер»).
  bool get _typingPhone {
    final w = widget.w;
    return w.changingPhone ||
        (w.session!.step is LoginPhone && w.loginMethod == LoginMethod.phone);
  }

  void _onStep(LoginStep step) {
    final mode = (step, _typingPhone);
    if (_shown == mode) return;
    final before = _shown is (LoginStep, bool)
        ? (_shown! as (LoginStep, bool)).$1
        : null;
    _shown = mode;
    _afterQr =
        step is LoginPassword &&
        (before is LoginQr || (_afterQr && before is LoginPassword));
    if (step is LoginCode && !identical(before, step)) {
      _debugLog('code: ${step.delivery.name}, next: ${step.next?.name}');
      _resendAt = step.next == null || step.timeoutSeconds <= 0
          ? null
          : clock.now().add(Duration(seconds: step.timeoutSeconds));
      _count();
    }
    _field.clear();
    _show = false;
    if (_waitLeft <= 0) _problem = null;
  }

  /// «Страна»: shows the country of the typed code; a tap opens the list
  /// (8.4 mockup: a bottom sheet with a search).
  Widget _countryField(BuildContext context) {
    final l = MnemosL10n.of(context);
    final lang = Localizations.localeOf(context).languageCode;
    final c = countryOfNumber(_field.text, preferred: _country);
    return Semantics(
      button: true,
      child: InkWell(
        key: const ValueKey('fr-country'),
        focusNode: _countryFocus,
        onTap: _busy ? null : _pickCountry,
        child: ListenableBuilder(
          listenable: _countryFocus,
          builder: (context, _) => InputDecorator(
            isFocused: _countryFocus.hasFocus,
            decoration: InputDecoration(
              enabled: !_busy,
              labelText: l.frCountry,
              suffixIcon: const Icon(Icons.arrow_drop_down),
            ),
            child: Text(
              c == null ? l.frCountryNone : '${c.name(lang)}   +${c.code}',
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final w = widget.w;
    final s = w.session!;
    final step = s.step;
    _onStep(step);
    final problem = _problem;
    // A pause from Telegram: the wait banner. Its controls wait only for a
    // known end; one of unknown length (PHONE_NUMBER_FLOOD gives none) is
    // shown without a time and locks nothing, or nothing would ever let the
    // user go on (stage 3 review, minor 4).
    final pause = problem != null && _isWait(problem);
    final waiting = pause && _waitAt != null;
    // A pause from Telegram is «waiting», shown above (8.1).
    final error = problem == null || pause ? null : _loginProblem(l, problem);
    final children = <Widget>[];

    Widget field(
      String label, {
      bool obscure = false,
      TextInputType? type,
      int? autoLength,
      Widget? help,
    }) => LiveRegion.field(
      text: error,
      child: TextField(
        key: const ValueKey('fr-field'),
        controller: _field,
        focusNode: _focus,
        autofocus: true,
        obscureText: obscure && !_show,
        keyboardType: type,
        autocorrect: false,
        enableSuggestions: false,
        inputFormatters: autoLength == null
            ? null
            : [FilteringTextInputFormatter.digitsOnly],
        autofillHints: obscure
            ? const [AutofillHints.password]
            : autoLength != null
            ? const [AutofillHints.oneTimeCode]
            : const [AutofillHints.telephoneNumber],
        style: autoLength == null
            ? null
            : const TextStyle(fontFeatures: [FontFeature.tabularFigures()]),
        decoration: InputDecoration(
          labelText: label,
          errorText: error,
          errorMaxLines: 3,
          suffixIcon: obscure
              ? IconButton(
                  tooltip: _show ? l.frHide : l.frShow,
                  icon: Icon(_show ? Icons.visibility_off : Icons.visibility),
                  onPressed: () => setState(() => _show = !_show),
                )
              : null,
        ),
        // The 5-digit code goes by itself on its last digit (package 1
        // review); «Далее» is for a paste or slow typing.
        onChanged: (v) {
          setState(() {});
          if (autoLength != null && autoLength > 0 && v.length == autoLength) {
            _submitFor(step);
          }
        },
        onSubmitted: (_) => _submitFor(step),
      ),
    );

    Widget nextButton(String label) => ValueListenableBuilder(
      valueListenable: _field,
      builder: (_, v, _) => _next(
        label,
        v.text.trim().isEmpty || _busy ? null : () => _submitFor(step),
      ),
    );

    Widget line(String text, {Key? key}) => Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Text(
        key: key,
        text,
        style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
      ),
    );

    Widget openTelegram() => FilledButton.icon(
      key: const ValueKey('fr-open-telegram'),
      icon: const Icon(Icons.open_in_new),
      label: Text(l.frOpenTelegram),
      onPressed: () => ref.read(linkOpenerProvider)('https://t.me/'),
    );

    Widget actions(List<Widget> buttons) => Padding(
      padding: const EdgeInsets.only(top: 24),
      child: Wrap(
        alignment: WrapAlignment.end,
        spacing: 8,
        runSpacing: 8,
        children: buttons,
      ),
    );

    if (pause) {
      children.add(
        SeverityBanner(
          key: const ValueKey('fr-login-wait'),
          severity: Severity.waiting,
          title: l.frWaitTitle,
          text: l.frWaitText,
        ),
      );
    }

    void phoneStep() {
      children
        ..add(_title(context, l.frPhoneTitle))
        ..add(Text(l.frPhoneText))
        ..add(const SizedBox(height: 16))
        ..add(_countryField(context))
        ..add(const SizedBox(height: 12))
        ..add(field(l.frPhone, type: TextInputType.phone))
        ..add(line(l.frPhoneHint));
      if (problem?.kind == LoginProblemKind.phoneBanned) {
        children.add(line(l.frBannedNote, key: const ValueKey('fr-banned')));
      }
      children.add(nextButton(l.frNext));
    }

    if (_typingPhone && !waiting) {
      phoneStep();
    } else {
      switch (step) {
        case LoginStarting():
          children.add(const Center(child: CircularProgressIndicator()));
        case LoginPhone():
          // The cards are the buttons (package 1 review, item 1).
          children
            ..add(_title(context, l.frPhoneTitle))
            ..add(Text(l.frLoginHow));
          for (final m in w.loginMethods) {
            children.add(
              _MethodCard(
                key: ValueKey('fr-method-${m.name}'),
                icon: m == LoginMethod.phone ? Icons.phone : Icons.qr_code_2,
                title: m == LoginMethod.phone ? l.frMethodPhone : l.frMethodQr,
                text: m == LoginMethod.phone
                    ? l.frMethodPhoneText
                    : l.frMethodQrText,
                // A pause is for the number; the QR code may still go.
                onTap: _busy || (waiting && m == LoginMethod.phone)
                    ? null
                    : () {
                        w.chooseLogin(m);
                        if (m == LoginMethod.qr) _try(s.requestQr);
                      },
              ),
            );
          }
          if (problem != null && !pause) {
            children.add(
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: SeverityBanner(
                  severity: Severity.error,
                  text: _loginProblem(l, problem),
                ),
              ),
            );
          }
        case LoginCode():
          children
            ..add(_title(context, l.frCodeTitle))
            ..add(Text(_delivery(l, step.delivery)));
          if (step.phone.isNotEmpty) {
            final shown = step.phone.startsWith('+')
                ? step.phone
                : '+${step.phone}';
            children.add(
              Row(
                children: [
                  Flexible(
                    child: Text(
                      key: const ValueKey('fr-code-phone'),
                      l.frCodeNumber(shown),
                    ),
                  ),
                  TextButton(
                    key: const ValueKey('fr-code-change'),
                    onPressed: waiting ? null : () => w.changePhone(),
                    child: Text(l.frChange),
                  ),
                ],
              ),
            );
          }
          if (!waiting) {
            children
              ..add(
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: SeverityBanner(
                    key: const ValueKey('fr-code-warn'),
                    severity: Severity.info,
                    text: l.frCodeWarn,
                  ),
                ),
              )
              ..add(
                step.digits
                    ? field(
                        l.frCode,
                        type: TextInputType.number,
                        autoLength: step.length,
                      )
                    : field(l.frCode, type: TextInputType.text),
              );
            final next = step.next;
            if (next != null) {
              if (_resendLeft > 0) {
                final t = _clock(_resendLeft);
                children.add(
                  line(key: const ValueKey('fr-resend-in'), switch (next) {
                    CodeDelivery.sms => l.frSendSmsIn(t),
                    CodeDelivery.call => l.frCallMeIn(t),
                    _ => l.frResendIn(t),
                  }),
                );
              } else {
                final resend = switch (next) {
                  CodeDelivery.sms => l.frSendSms,
                  CodeDelivery.call => l.frCallMe,
                  _ => l.frResend,
                };
                children.add(
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: Padding(
                      padding: const EdgeInsets.only(top: 12),
                      // Announced once when it appears (review of D4).
                      child: LiveRegion(
                        text: resend,
                        child: OutlinedButton(
                          key: const ValueKey('fr-resend'),
                          onPressed: _busy ? null : () => _try(s.resendCode),
                          child: Text(resend),
                        ),
                      ),
                    ),
                  ),
                );
              }
            }
            children.add(nextButton(l.frNext));
          }
        case LoginPassword():
          children.add(_title(context, l.frTwoFaTitle));
          if (_afterQr) {
            children.add(
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: SeverityBanner(
                  key: const ValueKey('fr-qr-scanned'),
                  severity: Severity.info,
                  text: l.frQrScanned,
                ),
              ),
            );
          }
          children
            ..add(Text(l.frTwoFaText))
            ..add(const SizedBox(height: 16));
          if (!waiting) {
            children.add(field(l.frTwoFa, obscure: true));
            if (step.hint.isNotEmpty) children.add(line(l.frHint(step.hint)));
            children
              ..add(line(l.frTwoFaProtocol))
              ..add(
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton(
                    key: const ValueKey('fr-forgot'),
                    onPressed: () => _forgot(context, step),
                    child: Text(l.frTwoFaForgot),
                  ),
                ),
              )
              ..add(nextButton(l.frNext));
          }
        case LoginQr():
          final steps = [l.frQrStep1, l.frQrStep2, l.frQrStep3];
          children
            ..add(_title(context, l.frQrTitle))
            ..add(Text(l.frQrFrom))
            ..add(const SizedBox(height: 8));
          for (var i = 0; i < steps.length; i++) {
            children.add(
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(width: 24, child: Text('${i + 1}.')),
                    Expanded(child: Text(steps[i])),
                  ],
                ),
              ),
            );
          }
          children
            ..add(const SizedBox(height: 16))
            ..add(
              Center(
                child: QrView(data: step.link, semanticLabel: l.frQrLabel),
              ),
            )
            ..add(line(l.frQrRefresh));
        case LoginNeedsRegistration():
          children
            ..add(_title(context, l.frNoAccountTitle))
            ..add(Text(l.frNoAccountText))
            ..add(line(l.frNoAccountNote))
            ..add(
              actions([
                TextButton(
                  key: const ValueKey('fr-other-number'),
                  onPressed: () => w.changePhone(),
                  child: Text(l.frOtherNumber),
                ),
                openTelegram(),
              ]),
            );
        case LoginNeedsOfficialApp():
          children
            ..add(_title(context, l.frOfficialTitle))
            ..add(Text(l.frOfficialText))
            ..add(line(l.frOfficialNote))
            ..add(
              actions([
                TextButton(
                  key: const ValueKey('fr-start-over'),
                  onPressed: w.busy ? null : w.restart,
                  child: Text(l.frStartOver),
                ),
                openTelegram(),
              ]),
            );
        case LoginCheckFailed():
          children
            ..add(_title(context, l.frCheckFailedTitle))
            ..add(Text(l.frNetwork))
            ..add(_next(l.frRetry, () => _try(s.retry)));
        case LoginRefused():
          // A way on: a new login with another account (stage 3 review,
          // minor 5). Its session was closed without a request to it.
          children
            ..add(_title(context, l.frRefusedTitle))
            ..add(Text(l.frRefusedText))
            ..add(
              _next(
                l.frStartOver,
                w.busy ? null : w.restart,
                key: const ValueKey('fr-start-over'),
              ),
            );
        case LoginReady():
          children.add(const Center(child: CircularProgressIndicator()));
        case LoginEnded() || LoginClosed():
          children
            ..add(
              _title(
                context,
                step is LoginEnded ? l.frEndedTitle : l.frCheckFailedTitle,
              ),
            )
            ..add(Text(step is LoginEnded ? l.frEndedText : l.frOther))
            ..add(
              _next(
                l.frStartOver,
                w.busy ? null : w.restart,
                key: const ValueKey('fr-start-over'),
              ),
            );
      }
    }
    if (waiting) {
      final at = _when(context, _waitAt!);
      children.addAll([
        const SizedBox(height: 24),
        Text(
          key: const ValueKey('fr-wait-at'),
          step is LoginCode && !_typingPhone
              ? l.frWaitCodeAt(at)
              : l.frWaitAt(at),
          style: Theme.of(context).textTheme.titleLarge,
        ),
        line(l.frWaitLeft(_clock(_waitLeft))),
      ]);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }

  Future<void> _forgot(BuildContext context, LoginPassword step) {
    final l = MnemosL10n.of(context);
    return showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        key: const ValueKey('fr-forgot-dialog'),
        title: Text(l.frForgotTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(step.hasRecoveryEmail ? l.frForgotEmail : l.frForgotNoEmail),
            if (!step.hasRecoveryEmail) ...[
              const SizedBox(height: 14),
              SeverityBanner(severity: Severity.risk, text: l.frForgotRisk),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(c).pop(),
            child: Text(l.frUnderstood),
          ),
        ],
      ),
    );
  }

  void _submitFor(LoginStep step) {
    final s = widget.w.session!;
    if (_typingPhone) {
      _submit(s.submitPhone);
      return;
    }
    switch (step) {
      case LoginCode():
        _submit(s.submitCode);
      case LoginPassword():
        _submit(s.submitPassword);
      default:
    }
  }
}

/// A way to log in: the card is the button (package 1 review, item 1).
class _MethodCard extends StatelessWidget {
  const _MethodCard({
    super.key,
    required this.icon,
    required this.title,
    required this.text,
    required this.onTap,
  });
  final IconData icon;
  final String title;
  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Card(
    margin: const EdgeInsets.only(top: 12),
    clipBehavior: Clip.antiAlias,
    child: ListTile(
      leading: Icon(icon),
      title: Text(title),
      subtitle: Text(text),
      trailing: const Icon(Icons.chevron_right),
      onTap: onTap,
    ),
  );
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
  LoginProblemKind.tooManyAttempts => l.frWaitTitle,
  LoginProblemKind.phoneBanned => l.frPhoneBanned,
  LoginProblemKind.network => l.frNetwork,
  LoginProblemKind.other => l.frOther,
};

/// `m:ss`, or `h:mm:ss` for a long pause.
String _clock(int seconds) {
  final h = seconds ~/ 3600;
  final m = (seconds % 3600) ~/ 60;
  final s = (seconds % 60).toString().padLeft(2, '0');
  return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$s' : '$m:$s';
}

/// The exact time a pause ends; with the date when it is not today.
String _when(BuildContext context, DateTime t) {
  final ml = MaterialLocalizations.of(context);
  final time = ml.formatTimeOfDay(
    TimeOfDay.fromDateTime(t),
    alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
  );
  final now = clock.now();
  final today = t.year == now.year && t.month == now.month && t.day == now.day;
  return today ? time : '${ml.formatMediumDate(t)}, $time';
}

class _Storages extends StatelessWidget {
  const _Storages(this.w, {required this.onLeave});
  final FirstRun w;

  /// Back to the app (adding a profile).
  final VoidCallback onLeave;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final storages = w.channels
        .where((c) => c.kind != StorageChannelKind.other)
        .toList();
    final found = storages
        .where((c) => c.kind == StorageChannelKind.storage)
        .toList();
    final picked = found.where((c) => w.chosen.contains(c.chatId)).length;
    final withPassword = found.where((c) => !w.passwordUnset(c)).length;
    final others = w.channels
        .where((c) => c.kind == StorageChannelKind.other)
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(context, l.frStoragesTitle),
        if (w.alreadyHere > 0)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(l.frAlreadyHere, key: const ValueKey('fr-already')),
          )
        else if (storages.isEmpty && !w.restricted)
          Text(l.frStoragesNone),
        if (found.length > 1)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(l.frChooseHint),
          ),
        // Found storages: checked, all by default; each becomes a profile
        // of its own (4d-2).
        for (final c in found)
          // Without a password: not checked, its own screen (requirements
          // 8.4, «Новое устройство»).
          if (w.passwordUnset(c))
            ListTile(
              key: ValueKey('fr-ch-${c.chatId}'),
              leading: const Icon(Icons.lock_open_outlined),
              title: Text(c.title),
              subtitle: Text(l.frNoPasswordMark),
              onTap: w.busy ? null : () => w.connect(c),
            )
          else
            CheckboxListTile(
              key: ValueKey('fr-ch-${c.chatId}'),
              value: w.chosen.contains(c.chatId),
              onChanged: w.busy ? null : (_) => w.toggle(c),
              title: Text(c.title),
              subtitle: Text(l.frStorageFound),
            ),
        for (final c in storages)
          if (c.kind != StorageChannelKind.storage)
            ListTile(
              key: ValueKey('fr-ch-${c.chatId}'),
              title: Text(c.title),
              subtitle: Text(l.frStorageUnfinished),
              trailing: Wrap(
                spacing: 8,
                children: [
                  if (c.kind == StorageChannelKind.unfinished && c.isOwner)
                    TextButton(
                      onPressed: w.busy ? null : () => _delete(context, c),
                      child: Text(l.frDelete),
                    ),
                  FilledButton.tonal(
                    onPressed: w.busy ? null : () => w.useChannel(c),
                    child: Text(l.frFinish),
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
        ] else if (found.isNotEmpty) ...[
          if (withPassword > 0)
            _next(
              withPassword == 1 ? l.frConnect : l.frConnectChosen(picked),
              w.busy || picked == 0 ? null : w.connectChosen,
              key: const ValueKey('fr-connect'),
            ),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: TextButton(
              key: const ValueKey('fr-create'),
              onPressed: w.busy ? null : w.createNew,
              child: Text(l.frCreateNew),
            ),
          ),
        ] else
          _next(
            l.frCreateNew,
            w.busy ? null : w.createNew,
            key: const ValueKey('fr-create'),
          ),
        if (w.adding && w.alreadyHere > 0)
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: TextButton(
              key: const ValueKey('fr-already-back'),
              onPressed: onLeave,
              child: Text(l.frBackToApp),
            ),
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

/// Keyboard settings of every key field (requirements 8.4): no
/// autocorrection, no suggestions, a «password» keyboard, so that the
/// words do not land in the keyboard's dictionary.
const _keyKeyboard = TextInputType.visiblePassword;

/// Words of the list that start as the word being typed (the whole field,
/// or its [last] word); a tap puts the word in.
class _WordSuggestions extends StatelessWidget {
  const _WordSuggestions({required this.controller, required this.last});
  final TextEditingController controller;
  final bool last;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: controller,
    builder: (context, v, _) {
      final text = v.text;
      final m = RegExp(r'([A-Za-z]+)$').firstMatch(last ? text : text.trim());
      final typed = m?.group(1)?.toLowerCase() ?? '';
      if (typed.length < 3 || (last && text.endsWith(' '))) {
        return const SizedBox.shrink();
      }
      // CRYPTO-4.2-a: the word completed from its first letters.
      final found = completeRecoveryWord(typed);
      if (found.isEmpty || (found.length == 1 && found.single == typed)) {
        return const SizedBox.shrink();
      }
      return Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final word in found.take(4))
              ActionChip(
                key: ValueKey('fr-suggest-$word'),
                label: Text(word),
                onPressed: () {
                  final start = text.length - m!.group(1)!.length;
                  final next = last
                      ? '${text.substring(0, start)}$word '
                      : word;
                  controller.value = TextEditingValue(
                    text: next,
                    selection: TextSelection.collapsed(offset: next.length),
                  );
                },
              ),
          ],
        ),
      );
    },
  );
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

  /// What is wrong with the typed words, before any decryption
  /// (requirements 8.4: «не из словаря» and «контрольная сумма» apart).
  RecoveryWordsProblem? _wordsProblem;

  @override
  void initState() {
    super.initState();
    // Any change, a picked suggestion too, ends the old error (review of
    // D5).
    _field.addListener(() {
      if (_wordsProblem != null && _field.text != _checked) {
        setState(() => _wordsProblem = null);
      }
    });
  }

  /// The text [_wordsProblem] is about.
  String? _checked;

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  void _go() {
    final w = widget.w;
    final t = _field.text;
    if (_words) {
      _checked = t;
      // A paste from the printed list: numbers, dots and line breaks go.
      final words = normalizeRecoveryWords(t);
      final p = checkRecoveryWords(w.crypto, words);
      setState(() => _wordsProblem = p);
      if (p != null) return;
      _field.clear();
      w.unlock(words: words);
    } else {
      _field.clear();
      // CRYPTO-4.1-a: NFKC, then UTF-8 (the core normalises again).
      w.unlock(password: passwordBytes(t));
    }
  }

  /// «Похоже на …»: the word number [n] becomes [word].
  void _replace(int n, String word) {
    final words = normalizeRecoveryWords(_field.text);
    if (n < 1 || n > words.length) return;
    words[n - 1] = word;
    final text = '${words.join(' ')} ';
    setState(() {
      _wordsProblem = null;
      _field.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final p = _wordsProblem;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(context, l.frUnlockTitle),
        if (widget.w.target case final t? when widget.w.queueTotal > 1)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              l.frUnlockWhich(
                t.title,
                widget.w.queuePlace,
                widget.w.queueTotal,
              ),
              key: const ValueKey('fr-unlock-which'),
            ),
          ),
        SegmentedButton<bool>(
          segments: [
            ButtonSegment(value: false, label: Text(l.frPassword)),
            ButtonSegment(value: true, label: Text(l.frKeyWords)),
          ],
          selected: {_words},
          onSelectionChanged: (s) => setState(() {
            _words = s.single;
            _wordsProblem = null;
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
          enableSuggestions: false,
          keyboardType: _words ? _keyKeyboard : null,
          decoration: InputDecoration(
            labelText: _words ? l.frKeyWordsHint : l.frPassword,
          ),
        ),
        if (_words) _WordSuggestions(controller: _field, last: true),
        if (p != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: SeverityBanner(
              key: const ValueKey('fr-words-problem'),
              severity: Severity.error,
              text: switch (p) {
                RecoveryWordCount(:final count) => l.frWordsCount(count),
                RecoveryUnknownWord(:final number, :final word) =>
                  l.frWordUnknown(number, word),
                RecoveryChecksum() => l.frWordsChecksum,
              },
              actions: [
                if (p case RecoveryUnknownWord(
                  :final number,
                  :final suggestion?,
                ))
                  TextButton(
                    key: const ValueKey('fr-word-fix'),
                    onPressed: () => _replace(number, suggestion),
                    child: Text(l.frWordLooksLike(suggestion)),
                  ),
              ],
            ),
          ),
        _next(l.frConnect, widget.w.busy ? null : _go),
        // A new storage beside the existing one: a small link, nothing is
        // deleted (requirements 8.4).
        if (widget.w.queueTotal <= 1)
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: TextButton(
              key: const ValueKey('fr-create'),
              onPressed: widget.w.busy
                  ? null
                  : () {
                      _field.clear();
                      unawaited(widget.w.createNew());
                    },
              child: Text(l.frCreateNew),
            ),
          ),
        // Each of several storages can wait (requirements 8.4, 4d-2).
        if (widget.w.queueTotal > 1)
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: TextButton(
              key: const ValueKey('fr-later'),
              onPressed: widget.w.busy
                  ? null
                  : () {
                      _field.clear();
                      unawaited(widget.w.later());
                    },
              child: Text(l.frConnectLater),
            ),
          ),
      ],
    );
  }
}

class _Working extends StatelessWidget {
  const _Working(this.w);
  final FirstRun w;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final t = w.target;
    // Writing the profile failed: the storage is there, «Повторить».
    if (w.problem != null && !w.busy) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l.frWriteFailed),
          _next(l.frRetry, w.retryWrite, key: const ValueKey('fr-retry')),
        ],
      );
    }
    return Column(
      children: [
        const SizedBox(height: 48),
        const CircularProgressIndicator(),
        const SizedBox(height: 16),
        Text(
          t != null && w.queueTotal > 1
              ? l.frConnectingOne(t.title)
              : l.frWorking,
        ),
      ],
    );
  }
}

/// A small link under a step (requirements 8.4: ПР-11 — the rarer way).
Widget _link(String label, VoidCallback? onPressed, {required Key key}) =>
    Align(
      alignment: AlignmentDirectional.centerStart,
      child: TextButton(key: key, onPressed: onPressed, child: Text(label)),
    );

/// «Не удалось проверить, есть ли у аккаунта хранилище · Повторить»
/// (finding В6): nothing is created; «Войти другим аккаунтом» logs out.
/// No mockup (docs/design/DEVIATIONS.md).
class _SearchFailed extends StatelessWidget {
  const _SearchFailed(this.w);
  final FirstRun w;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final creating = w.creating;
    return Column(
      key: const ValueKey('fr-search-failed'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(
          context,
          creating ? l.frCreateFailedTitle : l.frSearchFailedTitle,
        ),
        Text(creating ? l.frCreateFailedText : l.frSearchFailedText),
        _next(
          l.frRetry,
          w.busy ? null : w.findStorages,
          key: const ValueKey('fr-retry'),
        ),
        _link(
          l.frOtherAccountLogin,
          w.busy ? null : w.restart,
          key: const ValueKey('fr-other-account'),
        ),
      ],
    );
  }
}

/// A storage without a password made on another device (requirements
/// 4.1). No mockup (docs/design/DEVIATIONS.md).
class _SecondDevice extends StatelessWidget {
  const _SecondDevice(this.w);
  final FirstRun w;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return Column(
      key: const ValueKey('fr-second-device'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(context, l.frSecondDeviceTitle),
        Text(l.frSecondDeviceText(w.target?.title ?? '')),
        _next(
          l.frCheckAgain,
          w.busy ? null : w.checkAgain,
          key: const ValueKey('fr-check-again'),
        ),
        const SizedBox(height: 8),
        _link(
          l.frFirstDeviceGoneLink,
          w.busy ? null : w.firstDeviceGone,
          key: const ValueKey('fr-first-gone'),
        ),
        _link(
          l.frOtherAccountLogin,
          w.busy ? null : w.restart,
          key: const ValueKey('fr-other-account'),
        ),
      ],
    );
  }
}

/// «Первого устройства больше нет»: what it means, then «Начать заново».
class _FirstDeviceGone extends StatelessWidget {
  const _FirstDeviceGone(this.w);
  final FirstRun w;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return Column(
      key: const ValueKey('fr-first-gone-text'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(context, l.frFirstDeviceGoneTitle),
        Text(l.frFirstDeviceGoneText),
        const SizedBox(height: 16),
        _link(
          l.frStartOver,
          w.busy ? null : w.toStartOver,
          key: const ValueKey('fr-to-start-over'),
        ),
      ],
    );
  }
}

/// «Начать заново» (requirements 4.1, ПР-11): the consequences, the word
/// typed, the button naming the action. A channel with messages of the
/// user: the text says only the messages of Mnemos go (owner's decision
/// 5б). A channel the account does not own is kept: nothing to confirm,
/// the text says how to delete it.
class _StartOver extends StatefulWidget {
  const _StartOver(this.w);
  final FirstRun w;

  @override
  State<_StartOver> createState() => _StartOverState();
}

class _StartOverState extends State<_StartOver> {
  final _word = TextEditingController();

  @override
  void initState() {
    super.initState();
    _word.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _word.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final w = widget.w;
    final t = w.target;
    final owner = t?.isOwner ?? false;
    final word = l.frStartOverWord;
    final typed = _word.text.trim().toLowerCase() == word.toLowerCase();
    return Column(
      key: const ValueKey('fr-start-over'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(context, l.frStartOver),
        if (owner) ...[
          Text(
            w.startOverKeepsChannel
                ? l.frStartOverTextKeep(t?.title ?? '')
                : l.frStartOverText(t?.title ?? ''),
            key: const ValueKey('fr-start-over-text'),
          ),
          const SizedBox(height: 16),
          TextField(
            key: const ValueKey('fr-start-over-word'),
            controller: _word,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(labelText: l.frStartOverType(word)),
          ),
          // ПР-11, ПР-12: the deletion is not the main button and not the
          // default; «Оставить» is next to it.
          Padding(
            padding: const EdgeInsets.only(top: 24),
            child: Wrap(
              alignment: WrapAlignment.end,
              spacing: 8,
              runSpacing: 8,
              children: [
                TextButton(
                  key: const ValueKey('fr-start-over-keep'),
                  onPressed: w.busy ? null : w.back,
                  child: Text(l.frStartOverKeep),
                ),
                OutlinedButton(
                  key: const ValueKey('fr-start-over-go'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Theme.of(context).colorScheme.error,
                    side: BorderSide(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                  onPressed: w.busy || !typed ? null : w.startOver,
                  child: Text(l.frStartOverButton),
                ),
              ],
            ),
          ),
        ] else ...[
          Text(l.frStartOverNotOwner(t?.title ?? '')),
          _next(
            l.frCreateNew,
            w.busy ? null : w.startOver,
            key: const ValueKey('fr-start-over-go'),
          ),
        ],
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
    return LiveRegion(
      text: l.frSignedIn,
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

/// The list of countries with a search by name or code (8.4 mockup).
class _CountrySheet extends StatefulWidget {
  const _CountrySheet();

  @override
  State<_CountrySheet> createState() => _CountrySheetState();
}

class _CountrySheetState extends State<_CountrySheet> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final lang = Localizations.localeOf(context).languageCode;
    final found = searchCountries(_query, lang);
    // The keyboard of the search must not hide the list (review).
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.8,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: TextField(
                key: const ValueKey('fr-country-search'),
                autofocus: true,
                autocorrect: false,
                decoration: InputDecoration(
                  labelText: l.frCountrySearch,
                  prefixIcon: const Icon(Icons.search),
                ),
                onChanged: (v) => setState(() => _query = v),
              ),
            ),
            Expanded(
              child: found.isEmpty
                  ? Center(child: Text(l.frCountryEmpty))
                  : ListView.builder(
                      itemCount: found.length,
                      itemBuilder: (context, i) {
                        final c = found[i];
                        return ListTile(
                          key: ValueKey('fr-country-${c.iso}'),
                          title: Text(c.name(lang)),
                          trailing: Text('+${c.code}'),
                          onTap: () => Navigator.pop(context, c),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
