import 'package:material_ui/material_ui.dart';

import '../../l10n/gen/mnemos_localizations.dart';

/// The ten color themes of `MNEMOS_REQUIREMENTS.md`, section 8.1:
/// Mnemosyne (default) and the nine Muses, her daughters.
enum MuseTheme {
  mnemosyne(
    darkAccent: Color(0xFFD9A93F),
    darkBackground: Color(0xFF1E1B24),
    lightAccent: Color(0xFF9A6E12),
    lightBackground: Color(0xFFFBF7EE),
  ),
  calliope(
    darkAccent: Color(0xFFB39DDB),
    darkBackground: Color(0xFF1C1826),
    lightAccent: Color(0xFF6A4CA8),
    lightBackground: Color(0xFFF7F3FC),
  ),
  clio(
    darkAccent: Color(0xFFD99A7A),
    darkBackground: Color(0xFF211A17),
    lightAccent: Color(0xFF9A4A2E),
    lightBackground: Color(0xFFFBF3EE),
  ),
  erato(
    darkAccent: Color(0xFFF28BA8),
    darkBackground: Color(0xFF221820),
    lightAccent: Color(0xFFB83A63),
    lightBackground: Color(0xFFFCF2F5),
  ),
  euterpe(
    darkAccent: Color(0xFF7CC4F0),
    darkBackground: Color(0xFF151D24),
    lightAccent: Color(0xFF1F6FA8),
    lightBackground: Color(0xFFF1F7FC),
  ),
  melpomene(
    darkAccent: Color(0xFFE57373),
    darkBackground: Color(0xFF221616),
    lightAccent: Color(0xFFA32D2D),
    lightBackground: Color(0xFFFCF1F1),
  ),
  polyhymnia(
    darkAccent: Color(0xFFA3B4E0),
    darkBackground: Color(0xFF181B24),
    lightAccent: Color(0xFF4C5E9E),
    lightBackground: Color(0xFFF3F5FB),
  ),
  terpsichore(
    darkAccent: Color(0xFFFFAB76),
    darkBackground: Color(0xFF231A15),
    lightAccent: Color(0xFFC2551F),
    lightBackground: Color(0xFFFDF4EE),
  ),
  thalia(
    darkAccent: Color(0xFF8BD48F),
    darkBackground: Color(0xFF151E17),
    lightAccent: Color(0xFF2E7D32),
    lightBackground: Color(0xFFF1F8F1),
  ),
  urania(
    darkAccent: Color(0xFF5FD3D0),
    darkBackground: Color(0xFF10171F),
    lightAccent: Color(0xFF0F7A78),
    lightBackground: Color(0xFFEEF8F8),
  );

  const MuseTheme({
    required this.darkAccent,
    required this.darkBackground,
    required this.lightAccent,
    required this.lightBackground,
  });

  final Color darkAccent;
  final Color darkBackground;
  final Color lightAccent;
  final Color lightBackground;

  /// Stable id: the value of the `theme` setting (synced, never renamed).
  String get id => name;

  Color accent(Brightness b) => b == Brightness.dark ? darkAccent : lightAccent;
  Color background(Brightness b) =>
      b == Brightness.dark ? darkBackground : lightBackground;

  static MuseTheme? byId(String id) {
    for (final m in values) {
      if (m.id == id) return m;
    }
    return null;
  }

  String label(MnemosL10n l) => switch (this) {
    mnemosyne => l.museMnemosyne,
    calliope => l.museCalliope,
    clio => l.museClio,
    erato => l.museErato,
    euterpe => l.museEuterpe,
    melpomene => l.museMelpomene,
    polyhymnia => l.musePolyhymnia,
    terpsichore => l.museTerpsichore,
    thalia => l.museThalia,
    urania => l.museUrania,
  };

  /// The Muse's attribute («память, золото»), shown under the name.
  String attribute(MnemosL10n l) => switch (this) {
    mnemosyne => l.museAttrMnemosyne,
    calliope => l.museAttrCalliope,
    clio => l.museAttrClio,
    erato => l.museAttrErato,
    euterpe => l.museAttrEuterpe,
    melpomene => l.museAttrMelpomene,
    polyhymnia => l.museAttrPolyhymnia,
    terpsichore => l.museAttrTerpsichore,
    thalia => l.museAttrThalia,
    urania => l.museAttrUrania,
  };
}
