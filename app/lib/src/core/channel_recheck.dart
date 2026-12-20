// SYNC-13-g: the storage channels of the open profiles are checked again
// when the app is back on screen (on a desktop: its window is active
// again). Telegram tells an open client nothing of a public name given to
// the channel in another app (live record of 20.12.2026), and the user
// who did that comes back from that app. Not a timer (INVARIANTS.md #31,
// #32): nothing runs while the app is away.

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core_providers.dart';

class ChannelRecheckOnResume extends ConsumerStatefulWidget {
  const ChannelRecheckOnResume({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<ChannelRecheckOnResume> createState() =>
      _ChannelRecheckOnResumeState();
}

class _ChannelRecheckOnResumeState
    extends ConsumerState<ChannelRecheckOnResume> {
  late final AppLifecycleListener _life;

  @override
  void initState() {
    super.initState();
    _life = AppLifecycleListener(
      // Sessions not built yet: nothing is open, the opening checks.
      onResume: () => ref.read(sessionsProvider).value?.recheckChannels(),
    );
  }

  @override
  void dispose() {
    _life.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
