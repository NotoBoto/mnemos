import 'package:mnemos_core/mnemos_core.dart';

import '../client.dart';

/// Turns a TDLib error into a [ChannelException] (docs/ARCHITECTURE.md,
/// section 2). The message is kept as TDLib gave it; the diagnostic log
/// scrubs it when it is written (INVARIANTS.md #25).
ChannelException channelErrorOf(TdError e) {
  final flood = floodWaitSeconds(e.code, e.message);
  if (flood != null) return FloodWait(flood);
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

bool isFileReferenceExpired(TdError e) =>
    e.message.contains('FILE_REFERENCE_') && e.message.contains('EXPIRED');
