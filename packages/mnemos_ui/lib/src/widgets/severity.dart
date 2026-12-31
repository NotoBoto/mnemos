// One scale for every notice in the app (requirements 8.1, designer's
// review 16.12.2026): info, waiting, risk, error. A pause (Telegram's
// FLOOD_WAIT, the PIN pause) is «waiting», never red.

import 'package:material_color_utilities/material_color_utilities.dart';
import 'package:material_ui/material_ui.dart';

import 'live_region.dart';

enum Severity {
  /// Something to know.
  info,

  /// Wait until a time; nothing is wrong.
  waiting,

  /// Something can be lost or go wrong; read before going on.
  risk,

  /// It did not work.
  error,
}

/// Background, text and icon of [severity] in [scheme].
({Color background, Color foreground, IconData icon}) severityStyle(
  Severity severity,
  ColorScheme scheme,
) {
  final dark = scheme.brightness == Brightness.dark;
  return switch (severity) {
    Severity.info => (
      background: scheme.surfaceContainerHigh,
      foreground: scheme.onSurface,
      icon: Icons.info_outline,
    ),
    Severity.waiting => (
      background: scheme.surfaceContainerHigh,
      foreground: scheme.onSurface,
      icon: Icons.hourglass_empty,
    ),
    Severity.risk => (
      background: Color(_amber.get(dark ? 30 : 90)),
      foreground: Color(_amber.get(dark ? 90 : 10)),
      icon: Icons.warning_amber,
    ),
    Severity.error => (
      background: scheme.errorContainer,
      foreground: scheme.onErrorContainer,
      icon: Icons.error_outline,
    ),
  };
}

/// Amber of «risk», the same in every theme so that it reads as a warning.
final TonalPalette _amber = TonalPalette.of(75, 48);

/// A notice of one of the four levels: an icon, text and optional actions.
class SeverityBanner extends StatelessWidget {
  const SeverityBanner({
    super.key,
    required this.severity,
    required this.text,
    this.title,
    this.actions = const [],
    this.countdown = false,
  });

  final Severity severity;
  final String text;
  final String? title;
  final List<Widget> actions;

  /// [text] has a time that runs down ([LiveRegion.countdown]).
  final bool countdown;

  @override
  Widget build(BuildContext context) {
    final st = severityStyle(severity, Theme.of(context).colorScheme);
    final textTheme = Theme.of(context).textTheme;
    // Announced when it appears (screen readers, 8.7).
    return LiveRegion(
      live: severity != Severity.info,
      countdown: countdown,
      text: title == null ? text : '$title\n$text',
      child: Material(
        color: st.background,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 16, 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(st.icon, color: st.foreground),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (title != null)
                      Text(
                        title!,
                        style: textTheme.titleSmall?.copyWith(
                          color: st.foreground,
                        ),
                      ),
                    Text(
                      text,
                      style: textTheme.bodyMedium?.copyWith(
                        color: st.foreground,
                      ),
                    ),
                    if (actions.isNotEmpty)
                      Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: TextButtonTheme(
                          data: TextButtonThemeData(
                            style: TextButton.styleFrom(
                              foregroundColor: st.foreground,
                            ),
                          ),
                          child: Wrap(
                            spacing: 8,
                            alignment: WrapAlignment.end,
                            children: actions,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
