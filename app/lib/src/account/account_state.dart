import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

/// What the interface shows about one profile's Telegram account
/// (SYNC-13-c; MNEMOS_REQUIREMENTS.md 3.9).
final class AccountNoticeState {
  const AccountNoticeState(this.kind, {this.appealLink});
  final AccountNoticeKind kind;

  /// Shown and copied, never logged (INVARIANTS.md #25).
  final String? appealLink;
}

/// The notice for a core account status; null when the account is fine.
AccountNoticeKind? noticeKindOf(AccountStatus s) => switch (s) {
  AccountStatus.ok => null,
  AccountStatus.spam => AccountNoticeKind.spam,
  AccountStatus.frozen => AccountNoticeKind.frozen,
  AccountStatus.gone => AccountNoticeKind.gone,
  AccountStatus.sessionEnded => AccountNoticeKind.sessionEnded,
};

/// Account notices by profile id, fed by the host's [AccountStateChanged]
/// events (the host is connected to the app in stage 3b).
class AccountNotices extends Notifier<Map<String, AccountNoticeState>> {
  @override
  Map<String, AccountNoticeState> build() => const {};

  void onEvent(AccountStateChanged e) {
    final kind = noticeKindOf(e.status);
    final next = {...state};
    if (kind == null) {
      next.remove(e.profile);
    } else {
      next[e.profile] = AccountNoticeState(kind, appealLink: e.appealLink);
    }
    state = next;
  }

  /// The profile closed or was removed: its notice goes too.
  void clear(String profile) {
    if (!state.containsKey(profile)) return;
    state = {...state}..remove(profile);
  }
}

final accountNoticesProvider =
    NotifierProvider<AccountNotices, Map<String, AccountNoticeState>>(
      AccountNotices.new,
    );
