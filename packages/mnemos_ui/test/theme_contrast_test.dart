import 'package:flutter_test/flutter_test.dart';
import 'package:material_color_utilities/material_color_utilities.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

/// WCAG AA for normal text (requirements 8.7; plan 3a «Темы»).
const double wcagAa = 4.5;

void main() {
  test('palette matches requirements 8.1', () {
    expect(MuseTheme.values, hasLength(10));
    expect(MuseTheme.mnemosyne.darkAccent, const Color(0xFFD9A93F));
    expect(MuseTheme.mnemosyne.darkBackground, const Color(0xFF1E1B24));
    expect(MuseTheme.urania.lightBackground, const Color(0xFFEEF8F8));
  });

  for (final muse in MuseTheme.values) {
    for (final b in Brightness.values) {
      for (final amoled in b == Brightness.dark ? [false, true] : [false]) {
        final name = '${muse.id} ${b.name}${amoled ? ' amoled' : ''}';
        test('text contrast meets WCAG AA: $name', () {
          final s = museColorScheme(muse, b, amoled: amoled);
          expect(s.brightness, b);
          expect(
            s.surface,
            amoled ? amoledBlack : muse.background(b),
            reason: 'surface is the background of the table',
          );
          final failures = <String>[
            for (final e in textContrastPairs(s).entries)
              if (contrastRatio(e.value.$1, e.value.$2) < wcagAa)
                '${e.key}: '
                    '${contrastRatio(e.value.$1, e.value.$2).toStringAsFixed(2)}',
          ];
          expect(failures, isEmpty);
        });
      }
    }
  }

  test('wallpaper colors build a valid scheme', () {
    for (final b in Brightness.values) {
      final s = museColorScheme(
        MuseTheme.mnemosyne,
        b,
        dynamicAccent: const Color(0xFF3366CC),
      );
      for (final e in textContrastPairs(s).entries) {
        expect(
          contrastRatio(e.value.$1, e.value.$2),
          greaterThanOrEqualTo(wcagAa),
          reason: e.key,
        );
      }
    }
  });

  test('category icons are visible (3:1) on every Muse background', () {
    for (final c in SettingCategory.values) {
      for (final m in MuseTheme.values) {
        for (final b in Brightness.values) {
          expect(
            contrastRatio(c.iconColor(b), m.background(b)),
            greaterThanOrEqualTo(3),
            reason: '${c.id} on ${m.id} ${b.name}',
          );
        }
      }
    }
  });

  test('contrast ratio formula', () {
    expect(
      contrastRatio(const Color(0xFF000000), const Color(0xFFFFFFFF)),
      closeTo(21, 0.01),
    );
    expect(contrastRatio(const Color(0xFF777777), const Color(0xFF777777)), 1);
  });

  // Designer's review 16.12.2026 (requirements 8.1): `fromSeed` turned the
  // tertiary hue of the gold Mnemosyne to lilac. Secondary and tertiary now
  // stay next to the accent's hue in every Muse.
  double hueGap(Color a, Color b) {
    final d = (Hct.fromInt(a.toARGB32()).hue - Hct.fromInt(b.toARGB32()).hue)
        .abs();
    return d > 180 ? 360 - d : d;
  }

  for (final muse in MuseTheme.values) {
    for (final b in Brightness.values) {
      for (final amoled in b == Brightness.dark ? [false, true] : [false]) {
        test('no foreign hue in the accents: ${muse.id} ${b.name}'
            '${amoled ? ' amoled' : ''}', () {
          final s = museColorScheme(muse, b, amoled: amoled);
          final accent = muse.accent(b);
          for (final (name, c) in [
            ('secondary', s.secondary),
            ('secondaryContainer', s.secondaryContainer),
            ('tertiary', s.tertiary),
            ('tertiaryContainer', s.tertiaryContainer),
            ('tertiaryFixed', s.tertiaryFixed),
          ]) {
            expect(hueGap(c, accent), lessThanOrEqualTo(40), reason: name);
          }
        });
      }
    }
  }

  test('Mnemosyne has no lilac anywhere in its accents', () {
    for (final b in Brightness.values) {
      final s = museColorScheme(MuseTheme.mnemosyne, b);
      for (final c in [
        s.primary,
        s.secondary,
        s.secondaryContainer,
        s.tertiary,
        s.tertiaryContainer,
        s.primaryContainer,
      ]) {
        final hue = Hct.fromInt(c.toARGB32()).hue;
        expect(hue < 230 || hue > 330, isTrue, reason: '$c hue $hue');
      }
    }
  });

  test("Mnemosyne's hand-set colors (development package check)", () {
    final d = museColorScheme(MuseTheme.mnemosyne, Brightness.dark);
    expect(d.secondaryContainer, const Color(0xFF4A3C1F));
    expect(d.onSecondaryContainer, const Color(0xFFF6E3B8));
    final l = museColorScheme(MuseTheme.mnemosyne, Brightness.light);
    expect(l.onSurfaceVariant, const Color(0xFF4F483F));
    expect(l.outline, const Color(0xFF7F776C));
    expect(l.secondaryContainer, const Color(0xFFECE2CE));
    expect(l.onSecondaryContainer, const Color(0xFF281D05));
  });
}
