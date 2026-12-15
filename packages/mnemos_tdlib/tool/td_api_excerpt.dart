// Cuts test/backend/td_api_excerpt.tl out of the full td_api.tl of the
// pinned TDLib commit (td_schema.dart, `tdlibCommit`):
//
//   curl -sfLo td_api.tl https://raw.githubusercontent.com/tdlib/td/<commit>/td/generate/scheme/td_api.tl
//   dart run tool/td_api_excerpt.dart td_api.tl
//
// Run from packages/mnemos_tdlib after a TDLib update or when the code
// starts sending a new request (add it to `excerptNames` first).
import 'dart:io';

import '../test/backend/td_schema.dart';

void main(List<String> args) {
  if (args.length != 1) {
    stderr.writeln('usage: dart run tool/td_api_excerpt.dart <td_api.tl>');
    exit(2);
  }
  final full = File(args.single).readAsStringSync().replaceAll('\r\n', '\n');
  excerptFile().writeAsStringSync(cutExcerpt(full, excerptNames));
  stdout.writeln('wrote ${excerptFile().path}');
}
