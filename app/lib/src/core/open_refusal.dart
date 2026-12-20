// Why a profile did not open, as a line for diagnostics (INVARIANTS.md
// #25; manual check of 20.12.2026: «Войти снова» ended in a refusal whose
// cause was written nowhere).

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mnemos_core/mnemos_core.dart';

import 'profile_opener.dart';

/// Where the app's diagnostic lines go. Its encrypted diagnostic log
/// (docs/ARCHITECTURE.md, section 6) is not connected yet: until then the
/// console, as the other places of the app do; tests take the lines.
final diagLineProvider = Provider<void Function(String line)>(
  (ref) => debugPrint,
);

/// Telegram error codes and TDLib's fixed texts («Chat not found»,
/// `CHANNEL_PRIVATE`): letters, `_` and spaces only. A text with a digit
/// or any other sign may carry a number, a chat id, a link or a path and
/// is left out whole.
final _fixedText = RegExp(r'^[A-Za-z_ ]{1,48}$');

String _text(String s) => _fixedText.hasMatch(s) ? ' ($s)' : '';

/// The cause [e] of a refused opening: its type, the Telegram error code
/// and TDLib's fixed text — never a number, a name or a channel id.
String openRefusalLine(Object e) {
  final cause = switch (e) {
    ProfileLocked(:final cause?) => cause,
    _ => e,
  };
  final detail = switch (cause) {
    ChannelError(:final code, :final message) => ' $code${_text(message)}',
    FloodWait() => '',
    ChannelException(:final message) => _text(message),
    SessionLost(:final step) => _text(step),
    _ => '',
  };
  return 'profile open refused: ${cause.runtimeType}$detail';
}
