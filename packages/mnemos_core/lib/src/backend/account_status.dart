/// Account state signals that come without a request (SYNC-13-c,
/// docs/ARCHITECTURE.md, section 2).
library;

/// The state of the Telegram account of a profile, as the device knows it.
/// Kept only locally (SYNC-13-c), never in the channel.
enum AccountStatus {
  ok,

  /// Spam restriction (`USER_RESTRICTED`, `PEER_FLOOD`).
  spam,

  /// Frozen account (`FROZEN_*`, `updateFreezeState`).
  frozen,

  /// Banned or deleted.
  gone,

  /// Session closed or revoked; a new login is needed.
  sessionEnded;

  /// Spam restriction or freeze: writes are held, reads go on.
  bool get restricted => this == spam || this == frozen;

  /// Nothing works in this session.
  bool get dead => this == gone || this == sessionEnded;
}

/// A change Telegram reported on its own: [status] is [AccountStatus.ok]
/// when a freeze was lifted. [appealLink] (frozen only) is shown to the
/// user and never written to the diagnostic log (INVARIANTS.md #25).
final class AccountSignal {
  const AccountSignal(this.status, {this.appealLink});
  final AccountStatus status;
  final String? appealLink;
}

/// Backends that reach a real account implement this next to
/// `ChannelBackend` (like `AccountSessions`).
abstract interface class AccountStatusSource {
  Stream<AccountSignal> get accountSignals;
}
