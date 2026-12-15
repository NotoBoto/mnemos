import 'package:flutter_test/flutter_test.dart';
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
}
