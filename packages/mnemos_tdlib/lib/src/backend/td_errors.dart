import 'package:mnemos_core/mnemos_core.dart';

import '../client.dart';

/// Turns a TDLib error into a [ChannelException] (docs/ARCHITECTURE.md,
/// section 2). The message is kept as TDLib gave it; the diagnostic log
/// scrubs it when it is written (INVARIANTS.md #25).
ChannelException channelErrorOf(TdError e) {
  // SYNC-13-c (MNEMOS_REQUIREMENTS.md 3.9): the account itself, before
  // FLOOD_WAIT and the rest; never repeated like a network error.
  final account = accountProblemOf(e.code, e.message);
  if (account != null) return account;
  final flood = floodWaitSeconds(e.code, e.message);
  if (flood != null) {
    // SYNC-13-f: a 429 without a number gets a growing pause.
    return floodWaitExact(e.message)
        ? FloodWait(flood)
        : const FloodWait.unknown();
  }
  if (isFileReferenceExpired(e)) return ChannelError(e.code, e.message);
  if (e.code == 404 ||
      e.message == 'Message not found' ||
      e.message == 'Chat not found' ||
      e.message.contains('MESSAGE_ID_INVALID') ||
      e.message.contains('CHANNEL_INVALID') ||
      e.message.contains('CHANNEL_PRIVATE')) {
    return ChannelNotFound(e.message);
  }
  if (e.code == 500 ||
      e.code == -1 ||
      e.message.contains('NETWORK') ||
      e.message.contains('Connection') ||
      e.message.contains('Timeout')) {
    return NetworkError(e.message);
  }
  return ChannelError(e.code, e.message);
}

/// Seconds of a `FLOOD_WAIT_N` (code 429, also "Too Many Requests: retry
/// after N"), or null (INVARIANTS.md #23).
int? floodWaitSeconds(int code, String message) {
  final m =
      RegExp(r'FLOOD_WAIT_(\d+)').firstMatch(message) ??
      RegExp(r'retry after (\d+)').firstMatch(message);
  if (m != null) return int.parse(m[1]!);
  return code == 429 ? 1 : null;
}

/// The error names its wait (`FLOOD_WAIT_N` or "retry after N").
bool floodWaitExact(String message) =>
    RegExp(r'FLOOD_WAIT_\d+|retry after \d+').hasMatch(message);

bool isFileReferenceExpired(TdError e) =>
    e.message.contains('FILE_REFERENCE_') && e.message.contains('EXPIRED');

/// An account problem behind a TDLib error, or null (SYNC-13-c,
/// docs/ARCHITECTURE.md, section 2). The message given to the exception
/// is the bare Telegram code, never the rest of the text.
AccountProblem? accountProblemOf(int code, String message) {
  // Whole Telegram codes, case as Telegram sends them: `\b` keeps
  // `INPUT_USER_DEACTIVATED` (another user, review) from matching.
  String? first(List<String> codes) =>
      codes.where((c) => RegExp('\\b$c\\b').hasMatch(message)).firstOrNull;
  final gone = first(const [
    'USER_DEACTIVATED_BAN',
    'USER_DEACTIVATED',
    'PHONE_NUMBER_BANNED',
  ]);
  if (gone != null) return AccountGone(gone);
  final frozen = RegExp(r'\bFROZEN_[A-Z_]+\b').firstMatch(message);
  if (frozen != null) {
    return AccountRestricted(RestrictionKind.frozen, frozen[0]!);
  }
  final spam = first(const ['USER_RESTRICTED', 'PEER_FLOOD']);
  if (spam != null) return AccountRestricted(RestrictionKind.spam, spam);
  final ended = first(const [
    'AUTH_KEY_UNREGISTERED',
    'SESSION_REVOKED',
    'SESSION_EXPIRED',
    'AUTH_KEY_DUPLICATED',
  ]);
  if (ended != null) return SessionEnded(ended);
  if (code == 401) return const SessionEnded('401');
  return null;
}
