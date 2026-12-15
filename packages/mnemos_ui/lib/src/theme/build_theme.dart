import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'muses.dart';

/// Interface density (setting `density`).
enum UiDensity {
  compact,
  standard,
  comfortable;

  static UiDensity byId(Object? id) => switch (id) {
    'compact' => compact,
    'comfortable' => comfortable,
    _ => standard,
  };

  VisualDensity get visualDensity => switch (this) {
    compact => VisualDensity.compact,
    standard => VisualDensity.standard,
    comfortable => VisualDensity.comfortable,
  };
}

/// Pure black for «Чёрный фон» (AMOLED).
const Color amoledBlack = Color(0xFF000000);

/// Color scheme of [muse] (`ARCHITECTURE.md`, section 10): `fromSeed` of the
/// accent (fidelity variant keeps the accent recognisable) with `surface`
/// replaced by the background of the table in section 8.1.
///
/// [dynamicAccent] — «Цвета из обоев» (Material You): the wallpaper accent
/// replaces the Muse; the background then comes from the scheme itself.
ColorScheme museColorScheme(
  MuseTheme muse,
  Brightness brightness, {
  bool amoled = false,
  Color? dynamicAccent,
}) {
  final base = ColorScheme.fromSeed(
    seedColor: dynamicAccent ?? muse.accent(brightness),
    brightness: brightness,
    dynamicSchemeVariant: dynamicAccent != null
        ? DynamicSchemeVariant.tonalSpot
        : DynamicSchemeVariant.fidelity,
  );
  final dark = brightness == Brightness.dark;
  if (dark && amoled) {
    Color deeper(Color c) => Color.lerp(c, amoledBlack, 0.55)!;
    return base.copyWith(
      surface: amoledBlack,
      surfaceDim: amoledBlack,
      surfaceContainerLowest: amoledBlack,
      surfaceContainerLow: deeper(base.surfaceContainerLow),
      surfaceContainer: deeper(base.surfaceContainer),
      surfaceContainerHigh: deeper(base.surfaceContainerHigh),
      surfaceContainerHighest: deeper(base.surfaceContainerHighest),
    );
  }
  if (dynamicAccent != null) return base;
  final bg = muse.background(brightness);
  return base.copyWith(
    surface: bg,
    surfaceDim: dark ? bg : base.surfaceDim,
    surfaceBright: dark ? base.surfaceBright : bg,
    surfaceContainerLowest: dark ? Color.lerp(bg, amoledBlack, 0.3) : bg,
  );
}

/// The whole theme from the appearance settings.
ThemeData buildMnemosTheme(
  MuseTheme muse,
  Brightness brightness, {
  bool amoled = false,
  Color? dynamicAccent,
  UiDensity density = UiDensity.standard,
  bool animations = true,
}) {
  final scheme = museColorScheme(
    muse,
    brightness,
    amoled: amoled,
    dynamicAccent: dynamicAccent,
  );
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: scheme.surface,
    visualDensity: density.visualDensity,
    pageTransitionsTheme: animations
        ? const PageTransitionsTheme()
        : PageTransitionsTheme(
            builders: {
              for (final p in TargetPlatform.values) p: _NoTransitionsBuilder(),
            },
          ),
    listTileTheme: const ListTileThemeData(
      contentPadding: EdgeInsets.symmetric(horizontal: 16),
    ),
  );
}

final class _NoTransitionsBuilder extends PageTransitionsBuilder {
  const _NoTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => child;
}

// ------------------------------------------------------------------ contrast

double _channel(double c) =>
    c <= 0.03928 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();

/// WCAG relative luminance (alpha ignored).
double relativeLuminance(Color c) =>
    0.2126 * _channel(c.r) + 0.7152 * _channel(c.g) + 0.0722 * _channel(c.b);

/// WCAG contrast ratio of two opaque colors, 1..21.
double contrastRatio(Color a, Color b) {
  final la = relativeLuminance(a);
  final lb = relativeLuminance(b);
  final hi = math.max(la, lb);
  final lo = math.min(la, lb);
  return (hi + 0.05) / (lo + 0.05);
}

/// Text/background pairs that must meet WCAG AA (4.5:1) in every theme:
/// name → (foreground, background).
Map<String, (Color, Color)> textContrastPairs(ColorScheme s) => {
  'onSurface/surface': (s.onSurface, s.surface),
  'onSurfaceVariant/surface': (s.onSurfaceVariant, s.surface),
  'onSurface/surfaceContainer': (s.onSurface, s.surfaceContainer),
  'onSurfaceVariant/surfaceContainer': (s.onSurfaceVariant, s.surfaceContainer),
  'onSurface/surfaceContainerHighest': (s.onSurface, s.surfaceContainerHighest),
  'primary/surface': (s.primary, s.surface),
  'onPrimary/primary': (s.onPrimary, s.primary),
  'onPrimaryContainer/primaryContainer': (
    s.onPrimaryContainer,
    s.primaryContainer,
  ),
  'onSecondaryContainer/secondaryContainer': (
    s.onSecondaryContainer,
    s.secondaryContainer,
  ),
  'onError/error': (s.onError, s.error),
};
