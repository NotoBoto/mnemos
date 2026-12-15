import 'dart:convert';
import 'dart:io';

import 'package:mnemos_ui/mnemos_ui.dart';

/// The device settings file: JSON in the app support folder. Written to a
/// temporary file and renamed, so a crash never leaves half a file.
final class JsonSettingsFile implements SettingsFile {
  JsonSettingsFile(this.path);

  final String path;

  @override
  Future<Map<String, Object?>?> read() async {
    final f = File(path);
    if (!f.existsSync()) return null;
    final v = jsonDecode(await f.readAsString());
    return v is Map<String, Object?> ? v : null;
  }

  @override
  Future<void> write(Map<String, Object?> data) async {
    final f = File(path);
    await f.parent.create(recursive: true);
    final tmp = File('$path.tmp');
    await tmp.writeAsString(
      const JsonEncoder.withIndent('  ').convert(data),
      flush: true,
    );
    await tmp.rename(path);
  }
}
