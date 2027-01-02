// The Telegram clients close about a minute after the app left the screen,
// once they have nothing to do, and open again on return (requirements 3.7;
// INVARIANTS.md #31; docs/ARCHITECTURE.md, section 10, «Клиент TDLib в
// фоне»). The one timer rule 32 allows: one-shot, only for this, cancelled
// on return. A PC window that is visible but not active is not away.

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core_providers.dart';

class BackgroundClose extends ConsumerStatefulWidget {
  const BackgroundClose({super.key, required this.child});

  /// The user's decision of 01.01.2027: «Через минуту».
  static const after = Duration(minutes: 1);

  final Widget child;

  @override
  ConsumerState<BackgroundClose> createState() => _BackgroundCloseState();
}

class _BackgroundCloseState extends ConsumerState<BackgroundClose> {
  late final AppLifecycleListener _life;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _life = AppLifecycleListener(
      onHide: () {
        _timer?.cancel();
        _timer = Timer(BackgroundClose.after, _due);
      },
      onShow: () {
        _timer?.cancel();
        _timer = null;
        ref.read(sessionsProvider).value?.cameBack();
      },
    );
  }

  /// Android may freeze the process before the minute is over and run this
  /// when it thaws: looked at again whether the app is still away.
  void _due() {
    _timer = null;
    if (!_hidden) return;
    unawaited(
      ref
          .read(sessionsProvider.future)
          .then((s) {
            // Built late: the app may be back by now.
            if (mounted && _hidden) s.wentAway();
          })
          .catchError((Object _) {}),
    );
  }

  bool get _hidden => switch (WidgetsBinding.instance.lifecycleState) {
    AppLifecycleState.hidden || AppLifecycleState.paused => true,
    _ => false,
  };

  @override
  void dispose() {
    _timer?.cancel();
    _life.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
