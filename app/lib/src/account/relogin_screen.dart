// The screen of «Войти снова» (requirements 8.4, «Сеанс завершён после
// входа»): the wizard's login screen for the profile's own folder.

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../core/core_providers.dart';
import '../first_run/first_run_providers.dart';
import '../first_run/first_run_screen.dart' show LoginForm;
import '../providers.dart';
import 'relogin.dart';

/// Opens the login of [profile] whose Telegram session ended.
void openRelogin(BuildContext context, String profile) =>
    context.push('/more/settings/relogin/$profile');

class ReloginScreen extends ConsumerStatefulWidget {
  const ReloginScreen({super.key, required this.profile});
  final String profile;

  @override
  ConsumerState<ReloginScreen> createState() => _ReloginScreenState();
}

class _ReloginScreenState extends ConsumerState<ReloginScreen> {
  Relogin? _relogin;
  bool _missing = false;
  bool _left = false;

  /// Kept for [dispose], where `ref` may not be used.
  ProviderContainer? _container;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _container = ProviderScope.containerOf(context, listen: false);
  }

  @override
  void initState() {
    super.initState();
    unawaited(_make());
  }

  Future<void> _make() async {
    final telegram = ref.read(telegramSessionsProvider);
    final list = await ref.read(profilesProvider.future);
    final record = list.byId(widget.profile);
    if (!mounted) return;
    if (telegram == null || record == null) {
      setState(() => _missing = true);
      return;
    }
    final keys = await ref.read(profileKeysProvider.future);
    final sessions = await ref.read(sessionsProvider.future);
    if (!mounted) return;
    final r = Relogin(
      record: record,
      telegram: telegram,
      keys: keys,
      supportDir: ref.read(supportDirProvider),
      desktop: ref.read(platformProvider).isDesktop,
      // Its client (ended, or still waiting) lets the folder go first.
      beforeStart: () =>
          sessions.exclusive(() => sessions.closeProfile(record.id)),
    )..addListener(_changed);
    setState(() => _relogin = r);
    await r.start();
  }

  void _changed() {
    final r = _relogin;
    if (r == null || !mounted) return;
    if (r.stage == ReloginStage.done && !_left) {
      _left = true;
      // The profile opens again, with this session (the start-up path).
      ref.invalidate(startupProvider);
      if (context.canPop()) context.pop();
    }
  }

  @override
  void dispose() {
    final r = _relogin;
    r?.removeListener(_changed);
    final c = _container;
    // Left without a login: once the login's client is closed (one client
    // per folder, rule 31), the profile is tried again and its banner says
    // the session ended.
    if (!_left && c != null) {
      final closed = r?.shutdown() ?? Future<void>.value();
      unawaited(
        closed.whenComplete(() {
          // The app may be closing: its container is gone then.
          try {
            c.invalidate(startupProvider);
          } on Object {
            // Nothing to open again.
          }
        }),
      );
    }
    r?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final r = _relogin;
    return Scaffold(
      appBar: AppBar(title: Text(l.accSessionTitle)),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: r == null
                ? Center(
                    child: _missing
                        ? Text(l.secNoProfile)
                        : const CircularProgressIndicator(),
                  )
                : ListenableBuilder(
                    listenable: r,
                    builder: (context, _) => _body(context, l, r),
                  ),
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context, MnemosL10n l, Relogin r) => ListView(
    padding: const EdgeInsets.all(24),
    children: [
      if (r.busy) const LinearProgressIndicator(),
      if (r.otherAccount)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: SeverityBanner(
            key: const ValueKey('relogin-other-account'),
            severity: Severity.error,
            text: l.accOtherAccount,
          ),
        ),
      if (r.failed)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: SeverityBanner(
            key: const ValueKey('relogin-failed'),
            severity: Severity.error,
            text: l.frOther,
            actions: [
              TextButton(
                key: const ValueKey('relogin-retry'),
                onPressed: r.busy ? null : r.retry,
                child: Text(l.frRetry),
              ),
            ],
          ),
        ),
      if (r.stage == ReloginStage.login && r.session != null)
        LoginForm(r, key: ValueKey(r.session))
      else if (!r.failed)
        const Padding(
          padding: EdgeInsets.all(24),
          child: Center(child: CircularProgressIndicator()),
        ),
    ],
  );
}
