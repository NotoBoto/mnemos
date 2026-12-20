/// Errors of a channel backend (docs/ARCHITECTURE.md, section 2).
///
/// Messages never carry personal data on their own: a backend puts only
/// request names and Telegram error codes here; anything else goes through
/// the diagnostic log scrubber before it is written (INVARIANTS.md #25).
library;

import 'channel_check.dart';

/// Base class of every backend error.
sealed class ChannelException implements Exception {
  const ChannelException(this.message);
  final String message;

  /// Whether repeating the same request later can succeed.
  bool get retryable => false;

  @override
  String toString() => '$runtimeType: $message';
}

/// Telegram asks to wait (`FLOOD_WAIT_N`, error 429). The wait applies to
/// the whole account: every transfer of the profile pauses (INVARIANTS.md
/// #23).
final class FloodWait extends ChannelException {
  const FloodWait(this.seconds, [String request = ''])
    : exact = true,
      super('flood wait $seconds s $request');

  /// A 429 without the number of seconds: the scheduler waits a growing
  /// pause instead of [seconds] (SYNC-13-f).
  const FloodWait.unknown([String request = ''])
    : seconds = 1,
      exact = false,
      super('flood wait ? s $request');

  final int seconds;

  /// Telegram said how long to wait.
  final bool exact;

  @override
  bool get retryable => true;
}

/// The message or file does not exist (deleted, never existed).
final class ChannelNotFound extends ChannelException {
  const ChannelNotFound([super.message = 'not found']);
}

/// No connection or the connection broke; the request may be repeated.
final class NetworkError extends ChannelException {
  const NetworkError([super.message = 'network']);

  @override
  bool get retryable => true;
}

/// Any other error of the backend (Telegram code and short text).
final class ChannelError extends ChannelException {
  const ChannelError(this.code, String message) : super(message);
  final int code;
}

/// SYNC-13-b: the channel is not fit for writes (auto-delete, protected
/// content, missing rights). Refused on the device without a request;
/// reading goes on. Not an account problem: there is no probe, the next
/// check without problems lifts it.
final class ChannelUnfit extends ChannelException {
  ChannelUnfit(List<ChannelProblem> problems)
    : problems = List.unmodifiable(problems),
      super('channel unfit: ${problems.map((p) => p.name).join(', ')}');
  final List<ChannelProblem> problems;
}

// ======================================================= account problems

/// What Telegram restricted (MNEMOS_REQUIREMENTS.md 3.9).
enum RestrictionKind {
  /// Spam restriction: `USER_RESTRICTED`, `PEER_FLOOD`. Reading works;
  /// creating channels does not, posting maybe not.
  spam,

  /// Frozen account (`FROZEN_*`, `updateFreezeState`): read only.
  frozen,
}

/// The account itself, not the request, is the problem (SYNC-13-c). Never
/// repeated like a network error: the profile holds writes instead.
sealed class AccountProblem extends ChannelException {
  const AccountProblem(super.message);
}

/// Telegram restricted the account. [held]: refused on the device without
/// asking Telegram, because the profile already knows the restriction.
final class AccountRestricted extends AccountProblem {
  const AccountRestricted(this.kind, [String message = '', this.held = false])
    : super(
        'account restricted (${kind == RestrictionKind.spam ? 'spam' : 'frozen'}) $message',
      );
  final RestrictionKind kind;
  final bool held;
}

/// The account is banned or deleted: nothing works in it.
final class AccountGone extends AccountProblem {
  const AccountGone([super.message = 'account gone']);
}

/// The Telegram session was closed or revoked: a new login is needed.
final class SessionEnded extends AccountProblem {
  const SessionEnded([super.message = 'session ended']);
}
