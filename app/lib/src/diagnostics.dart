import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:sqlite3/sqlite3.dart';

/// Versions and checks shown on the stage-0 placeholder screen.
final class Diagnostics {
  const Diagnostics({
    required this.sodiumVersion,
    required this.cryptoOk,
    required this.sqliteVersion,
    required this.sqlcipherVersion,
    required this.tdlibVersion,
  });

  final String sodiumVersion;
  final bool cryptoOk;
  final String sqliteVersion;

  /// `PRAGMA cipher_version`; null means plain SQLite was loaded instead of
  /// SQLCipher, which must never go unnoticed.
  final String? sqlcipherVersion;

  /// TDLib arrives in session 0b.
  final String? tdlibVersion;

  static Future<Diagnostics> run() async {
    final sodium = await SodiumSumoInit.init();
    final crypto = cryptoSelfCheck(sodium);
    return Diagnostics(
      sodiumVersion: crypto.sodiumVersion,
      cryptoOk: crypto.ok,
      sqliteVersion: sqlite3.version.libVersion,
      sqlcipherVersion: readSqlcipherVersion(),
      tdlibVersion: null,
    );
  }
}

/// Returns the SQLCipher version, or null if the loaded library is not SQLCipher.
String? readSqlcipherVersion() {
  final db = sqlite3.openInMemory();
  try {
    final rows = db.select('PRAGMA cipher_version');
    if (rows.isEmpty) return null;
    final value = rows.first.values.first;
    return value is String && value.isNotEmpty ? value : null;
  } finally {
    db.close();
  }
}
