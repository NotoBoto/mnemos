// SYNC-13-b, SYNC-13-d (owner's decisions of 19.12.2026): the storage
// channel does not fit for writes — it is public, auto-delete or the copy
// restriction is on, or the account lacks a right it needs. The host holds
// the profile's writes (ChannelUnfit) and tells it with ChannelCheckChanged;
// here it becomes one red banner above the sections, without a button (the
// fix is in Telegram). Fixed, a check without the problem comes: the banner
// goes and the held writes go out by themselves.

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

/// What the banner says, in the order of priority: several problems at
/// once show only the first.
enum ChannelNotice { public, autoDelete, protectedContent, rights }

/// The banner for [problems], or none: no problem, only
/// [ChannelProblem.cannotPin] (writes go on) or
/// [ChannelProblem.notChannel] (no agreed text; the wizard never connects
/// a group).
ChannelNotice? channelNoticeOf(List<ChannelProblem> problems) {
  if (problems.contains(ChannelProblem.public)) return ChannelNotice.public;
  if (problems.contains(ChannelProblem.autoDelete)) {
    return ChannelNotice.autoDelete;
  }
  if (problems.contains(ChannelProblem.protectedContent)) {
    return ChannelNotice.protectedContent;
  }
  if (problems.any(
    (p) =>
        p == ChannelProblem.cannotPost ||
        p == ChannelProblem.cannotEdit ||
        p == ChannelProblem.cannotDelete,
  )) {
    return ChannelNotice.rights;
  }
  return null;
}

/// The banner of each profile whose storage channel does not fit now.
class ChannelNotices extends Notifier<Map<String, ChannelNotice>> {
  @override
  Map<String, ChannelNotice> build() => const {};

  /// The newest check of [profile] ([ChannelCheckChanged.problems]).
  void onCheck(String profile, List<ChannelProblem> problems) =>
      _set(profile, channelNoticeOf(problems));

  void clear(String profile) => _set(profile, null);

  void _set(String profile, ChannelNotice? notice) {
    if (state[profile] == notice) return;
    final next = {...state};
    if (notice == null) {
      next.remove(profile);
    } else {
      next[profile] = notice;
    }
    state = next;
  }
}

final channelNoticesProvider =
    NotifierProvider<ChannelNotices, Map<String, ChannelNotice>>(
      ChannelNotices.new,
    );

class ChannelNoticeBanner extends StatelessWidget {
  const ChannelNoticeBanner({
    super.key,
    required this.notice,
    this.profileName,
  });

  final ChannelNotice notice;

  /// Said when the device has several profiles.
  final String? profileName;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final text = switch (notice) {
      ChannelNotice.public => l.channelPublicBanner,
      ChannelNotice.autoDelete => l.channelAutoDeleteBanner,
      ChannelNotice.protectedContent => l.channelProtectedBanner,
      ChannelNotice.rights => l.channelRightsBanner,
    };
    return SeverityBanner(
      key: const ValueKey('channel-notice'),
      severity: Severity.risk,
      text: profileName == null ? text : '$profileName: $text',
    );
  }
}
