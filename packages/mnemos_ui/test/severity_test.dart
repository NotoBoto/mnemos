// The four levels of notices (requirements 8.1).
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

void main() {
  test('every level is readable (WCAG AA) in every Muse', () {
    for (final m in MuseTheme.values) {
      for (final b in Brightness.values) {
        for (final s in [
          museColorScheme(m, b),
          if (b == Brightness.dark) museColorScheme(m, b, amoled: true),
        ]) {
          for (final v in Severity.values) {
            final st = severityStyle(v, s);
            expect(
              contrastRatio(st.foreground, st.background),
              greaterThanOrEqualTo(4.5),
              reason: '${m.id} ${b.name} ${v.name}',
            );
          }
        }
      }
    }
  });

  test('a wait is never red; info and waiting differ only by the icon', () {
    final s = museColorScheme(MuseTheme.mnemosyne, Brightness.dark);
    final wait = severityStyle(Severity.waiting, s);
    expect(wait.background, isNot(s.errorContainer));
    expect(wait.background, s.surfaceContainerHigh);
    expect(wait.icon, Icons.hourglass_empty);
    expect(severityStyle(Severity.info, s).icon, Icons.info_outline);
    expect(severityStyle(Severity.error, s).background, s.errorContainer);
  });
}
