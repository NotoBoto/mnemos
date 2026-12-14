/// Errors of a channel backend (docs/ARCHITECTURE.md, section 2).
///
/// Messages never carry personal data on their own: a backend puts only
/// request names and Telegram error codes here; anything else goes through
/// the diagnostic log scrubber before it is written (INVARIANTS.md #25).
library;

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
    : super('flood wait $seconds s $request');
  final int seconds;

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
