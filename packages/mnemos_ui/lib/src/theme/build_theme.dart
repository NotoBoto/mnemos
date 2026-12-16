import 'dart:math' as math;

import 'package:material_color_utilities/material_color_utilities.dart';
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
/// replaced by the background of the table in section 8.1, and the
/// secondary and tertiary colors set explicitly from the accent's own hue
/// ([museAccents]): `fromSeed` turns the tertiary hue far away, so the gold
/// Mnemosyne got a lilac tertiary (designer's review, requirements 8.1).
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
    final own = dynamicAccent == null
        ? museAccents(base, muse.accent(brightness), muse: muse)
        : base;
    return own.copyWith(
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
  return museAccents(base, muse.accent(brightness), muse: muse).copyWith(
    surface: bg,
    surfaceDim: dark ? bg : base.surfaceDim,
    surfaceBright: dark ? base.surfaceBright : bg,
    surfaceContainerLowest: dark ? Color.lerp(bg, amoledBlack, 0.3) : bg,
  );
}

/// How far the tertiary hue moves from the accent, toward the warm side.
const double tertiaryHueShift = -30;

/// [s] with secondary and tertiary (with their containers and fixed
/// variants) from the hue of [accent]: secondary — the same hue, muted;
/// tertiary — the hue moved by [tertiaryHueShift]. Tones as in Material 3.
ColorScheme museAccents(ColorScheme s, Color accent, {MuseTheme? muse}) {
  final hct = Hct.fromInt(accent.toARGB32());
  final dark = s.brightness == Brightness.dark;
  final secondary = TonalPalette.of(hct.hue, math.max(16, hct.chroma / 2.5));
  final tertiary = TonalPalette.of(
    (hct.hue + tertiaryHueShift) % 360,
    math.max(24, hct.chroma / 1.5),
  );
  Color t(TonalPalette p, int tone) => Color(p.get(tone));
  final out = s.copyWith(
    secondary: t(secondary, dark ? 80 : 40),
    onSecondary: t(secondary, dark ? 20 : 100),
    secondaryContainer: t(secondary, dark ? 30 : 90),
    onSecondaryContainer: t(secondary, dark ? 90 : 10),
    secondaryFixed: t(secondary, 90),
    secondaryFixedDim: t(secondary, 80),
    onSecondaryFixed: t(secondary, 10),
    onSecondaryFixedVariant: t(secondary, 30),
    tertiary: t(tertiary, dark ? 80 : 40),
    onTertiary: t(tertiary, dark ? 20 : 100),
    tertiaryContainer: t(tertiary, dark ? 30 : 90),
    onTertiaryContainer: t(tertiary, dark ? 90 : 10),
    tertiaryFixed: t(tertiary, 90),
    tertiaryFixedDim: t(tertiary, 80),
    onTertiaryFixed: t(tertiary, 10),
    onTertiaryFixedVariant: t(tertiary, 30),
  );
  return muse == MuseTheme.mnemosyne ? _mnemosyneByHand(out) : out;
}

/// Mnemosyne's colors set by hand by the designer, not from the seed
/// (development package check 16.12.2026, requirements 8.1).
ColorScheme _mnemosyneByHand(ColorScheme s) => s.brightness == Brightness.dark
    ? s.copyWith(
        secondaryContainer: const Color(0xFF4A3C1F),
        onSecondaryContainer: const Color(0xFFF6E3B8),
      )
    : s.copyWith(
        onSurfaceVariant: const Color(0xFF4F483F),
        outline: const Color(0xFF7F776C),
        secondaryContainer: const Color(0xFFECE2CE),
        onSecondaryContainer: const Color(0xFF281D05),
      );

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
  'onTertiary/tertiary': (s.onTertiary, s.tertiary),
  'onTertiaryContainer/tertiaryContainer': (
    s.onTertiaryContainer,
    s.tertiaryContainer,
  ),
  'onErrorContainer/errorContainer': (s.onErrorContainer, s.errorContainer),
};
