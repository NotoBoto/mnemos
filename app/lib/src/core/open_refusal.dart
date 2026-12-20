// Why a profile did not open, as a line for diagnostics (INVARIANTS.md
// #25; manual check of 20.12.2026: «Войти снова» ended in a refusal whose
// cause was written nowhere).

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mnemos_core/mnemos_core.dart';

import '../diag/diag_providers.dart';
import 'profile_opener.dart';

/// Where the app's diagnostic lines go: its encrypted diagnostic log
/// (docs/ARCHITECTURE.md, section 6), which scrubs them when written and
/// echoes them to the console in debug builds; tests take the lines.
final diagLineProvider = Provider<void Function(String line)>(
  (ref) => ref.watch(appDiagProvider).line,
);

/// What may be written of an error's text: a Telegram error code
/// (`CHANNEL_PRIVATE`: capitals joined by `_`), a login step's type name,
/// or one of the fixed texts below. Anything else is left out whole: a
/// number, a chat id, a link, a path — and a plain word, which could be a
/// name (review: letters alone prove nothing).
final _code = RegExp(r'^[A-Z]{2,}(_[A-Z]+)+$');
final _step = RegExp(r'^Login[A-Z][A-Za-z]{1,30}$');
const _fixedTexts = {
  'Chat not found',
  'Message not found',
  'not found',
  'network',
  'chat lists not loaded',
  'session ended',
  'account gone',
};

String _text(String s) =>
    s.length <= 48 &&
        (_fixedTexts.contains(s) || _code.hasMatch(s) || _step.hasMatch(s))
    ? ' ($s)'
    : '';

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
