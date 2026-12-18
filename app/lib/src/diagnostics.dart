import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:sqlite3/sqlite3.dart';

/// Versions and checks shown in «О программе → Компоненты».
final class Diagnostics {
  const Diagnostics({
    required this.sodiumVersion,
    required this.cryptoOk,
    required this.sqliteVersion,
    required this.sqlcipherVersion,
    required this.tdlibVersion,
    required this.tdlibClientError,
  });

  final String sodiumVersion;
  final bool cryptoOk;
  final String sqliteVersion;

  /// `PRAGMA cipher_version`; null means plain SQLite was loaded instead of
  /// SQLCipher, which must never go unnoticed.
  final String? sqlcipherVersion;

  /// `getOption("version")` via `td_execute` plus the short commit; null if
  /// TDLib could not be loaded.
  final String? tdlibVersion;

  /// Result of a client round trip through the receiver isolate: null when
  /// it worked, otherwise the error.
  final String? tdlibClientError;

  bool get tdlibClientOk => tdlibClientError == null;

  /// [td]: the process's TDLib (one per process, it owns the receive
  /// loop); null when it could not be loaded ([tdError]).
  static Future<Diagnostics> run(TdJson? td, [Object? tdError]) async {
    final sodium = await SodiumSumoInit.init();
    final crypto = cryptoSelfCheck(sodium);
    final tdlib = await checkTdlib(td, tdError);
    return Diagnostics(
      sodiumVersion: crypto.sodiumVersion,
      cryptoOk: crypto.ok,
      sqliteVersion: sqlite3.version.libVersion,
      sqlcipherVersion: readSqlcipherVersion(),
      tdlibVersion: tdlib.version,
      tdlibClientError: tdlib.error,
    );
  }
}

/// Loads TDLib, reads its version and checks that a client answers through the
/// receiver isolate. Sends no TDLib parameters, so nothing touches the network
/// or the disk.
Future<({String? version, String? error})> checkTdlib(
  TdJson? td, [
  Object? tdError,
]) async {
  if (td == null) return (version: null, error: '$tdError');
  final String version;
  try {
    version = '${td.version()} (${td.commitHash().substring(0, 7)})';
  } on Object catch (e) {
    return (version: null, error: '$e');
  }
  try {
    final client = await td.createClient();
    final answer = await client
        .send({'@type': 'getOption', 'name': 'version'})
        .timeout(const Duration(seconds: 20));
    await client.close().timeout(const Duration(seconds: 20));
    final ok = answer['value'] == td.version();
    return (version: version, error: ok ? null : '$answer');
  } on Object catch (e) {
    return (version: version, error: '$e');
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
