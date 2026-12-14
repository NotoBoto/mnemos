import 'dart:io';

import 'package:mnemos_cli/mnemos_cli.dart';

Future<void> main(List<String> args) async {
  exitCode = await runCli(args);
}
