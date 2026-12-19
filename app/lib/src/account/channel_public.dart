// SYNC-13-b, SYNC-13-d (owner's decision of 19.12.2026): the channel of an
// existing storage got an active public name (or was connected with one).
// The host holds the profile's writes (ChannelUnfit) and tells it with
// ChannelCheckChanged; here it becomes a red banner above the sections.
// Making the channel private again sends a check without the problem: the
// banner goes and the held writes go out by themselves.

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

/// Profiles whose storage channel is public now.
class ChannelPublicNotices extends Notifier<Set<String>> {
  @override
  Set<String> build() => const {};

  /// The newest check of [profile] ([ChannelCheckChanged.problems]).
  void onCheck(String profile, List<ChannelProblem> problems) =>
      _set(profile, problems.contains(ChannelProblem.public));

  void clear(String profile) => _set(profile, false);

  void _set(String profile, bool public) {
    if (state.contains(profile) == public) return;
    state = public ? {...state, profile} : ({...state}..remove(profile));
  }
}

final channelPublicProvider =
    NotifierProvider<ChannelPublicNotices, Set<String>>(
      ChannelPublicNotices.new,
    );

/// The banner: what is wrong and how to fix it, no action (the fix is in
/// Telegram).
class ChannelPublicBanner extends StatelessWidget {
  const ChannelPublicBanner({super.key, this.profileName});

  /// Said when the device has several profiles.
  final String? profileName;

  @override
  Widget build(BuildContext context) {
    final text = MnemosL10n.of(context).channelPublicBanner;
    return SeverityBanner(
      key: const ValueKey('channel-public'),
      severity: Severity.risk,
      text: profileName == null ? text : '$profileName: $text',
    );
  }
}
