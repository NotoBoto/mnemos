/// Writes the test vectors to `test/vectors/*.json`.
/// Run from the repository root: `bash tools/gen_vectors.sh`.
library;

import 'dart:io';

import 'package:sodium/sodium_sumo.dart';

import 'vectors_generator.dart';
import 'web_unicode_tables.dart';

Future<void> main() async {
  final sodium = await SodiumSumoInit.init();
  final files = await generateVectors(sodium);
  final dir = Directory('test/vectors')..createSync(recursive: true);
  for (final e in files.entries) {
    File('${dir.path}/${e.key}.json').writeAsStringSync(e.value);
    stdout.writeln('wrote test/vectors/${e.key}.json');
  }
  File(webUnicodeTablesPath).writeAsStringSync(webUnicodeTables());
  stdout.writeln('wrote $webUnicodeTablesPath');
}
