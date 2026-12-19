// SYNC-13-b, SYNC-13-d (owner's decisions of 19.12.2026): the storage
// channel does not fit for writes — it is public, auto-delete or the copy
// restriction is on, or the account lacks a right it needs. The host holds
// the profile's writes (ChannelUnfit) and tells it with ChannelCheckChanged;
// here it becomes one red banner above the sections, without a button (the
// fix is in Telegram). Fixed, a check without the problem comes: the
// banner goes and the held writes go out by themselves.
// SYNC-13-e: after a public channel seen on this device, a yellow advice
// to change the main key, until it is closed or the main key changed.

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../core/core_providers.dart';
import '../core/profiles.dart';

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

/// SYNC-13-e: open profiles whose channel check has answered since they
/// were opened; only these know whether the channel is public now.
class ChannelChecked extends Notifier<Set<String>> {
  @override
  Set<String> build() => const {};

  void add(String profile) {
    if (!state.contains(profile)) state = {...state, profile};
  }

  void clear(String profile) {
    if (state.contains(profile)) state = {...state}..remove(profile);
  }
}

final channelCheckedProvider = NotifierProvider<ChannelChecked, Set<String>>(
  ChannelChecked.new,
);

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
    // Red (requirements 8.1: «ошибка»), as agreed: writes are stopped.
    return SeverityBanner(
      key: const ValueKey('channel-notice'),
      severity: Severity.error,
      text: profileName == null ? text : '$profileName: $text',
    );
  }
}

// ============================================== after a public channel

/// SYNC-13-e: this device saw the channel of [id] public while its main
/// key had [keyVersion]: the advice is shown again once it is private,
/// even if it was closed before. Written only on a change.
Future<void> rememberPublicSeen(
  Profiles profiles,
  String id,
  int keyVersion,
) async {
  final r = (await profiles.latest()).byId(id);
  if (r == null) return;
  if (r.publicSeenKeyVersion == keyVersion && r.publicLaterAt == null) return;
  await profiles.updateRecord(
    id,
    (r) =>
        r.copyWith(publicSeenKeyVersion: keyVersion, clearPublicLater: true),
  );
}

/// SYNC-13-e: the main key of [id] now has [keyVersion]; newer than the
/// one the channel was public with, the advice is done with.
Future<void> forgetPublicSeen(
  Profiles profiles,
  String id, {
  required int keyVersion,
}) async {
  final seen = (await profiles.latest()).byId(id)?.publicSeenKeyVersion;
  if (seen == null || keyVersion <= seen) return;
  await profiles.updateRecord(
    id,
    (r) => r.copyWith(clearPublicSeen: true, clearPublicLater: true),
  );
}

/// SYNC-13-e: whether the advice of [r] is shown: the channel was seen
/// public here; the profile is open and a check since its opening
/// ([checked]) says it is not public [now] (review A of PR 106: not
/// before the first check, not for a closed profile); the advice was not
/// closed; and the main key ([keyVersion] of the open profile, if known)
/// was not changed since.
bool publicAdviceShown(
  ProfileRecord r, {
  required bool checked,
  required ChannelNotice? now,
  required DateTime time,
  int? keyVersion,
}) {
  final seen = r.publicSeenKeyVersion;
  if (seen == null) return false;
  // «Позже»: back after [publicAdviceLaterDays] (decision of 20.12.2026).
  if (r.publicLaterAt case final at?) {
    final until = DateTime.fromMillisecondsSinceEpoch(
      at * 1000,
    ).add(const Duration(days: publicAdviceLaterDays));
    if (time.isBefore(until)) return false;
  }
  if (!checked || now == ChannelNotice.public) return false;
  return keyVersion == null || keyVersion <= seen;
}

/// How long «Позже» hides the SYNC-13-e advice (the user's decision of
/// 20.12.2026: «Давай возвращать через 3 дня»).
const int publicAdviceLaterDays = 3;

/// SYNC-13-e: the yellow advice after the channel was public: «Позже»
/// puts it off for [publicAdviceLaterDays], «Сменить главный ключ» opens that screen, as on
/// the recovery key banner (decision of 19.12.2026).
class PublicAdviceBanner extends StatelessWidget {
  const PublicAdviceBanner({
    super.key,
    required this.onLater,
    required this.onRotate,
    this.profileName,
  });

  final VoidCallback onLater;
  final VoidCallback onRotate;

  /// Said when the device has several profiles.
  final String? profileName;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final text = l.channelWasPublicBanner;
    return SeverityBanner(
      key: const ValueKey('channel-was-public'),
      severity: Severity.risk,
      text: profileName == null ? text : '$profileName: $text',
      actions: [
        TextButton(
          key: const ValueKey('channel-was-public-later'),
          onPressed: onLater,
          child: Text(l.frLater),
        ),
        FilledButton(
          key: const ValueKey('channel-was-public-rotate'),
          onPressed: onRotate,
          child: Text(l.sRotateMainKey),
        ),
      ],
    );
  }
}
