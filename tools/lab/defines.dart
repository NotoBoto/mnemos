// Writes the Lab's dart-define file from $MNEMOS_SECRETS/test_accounts.json:
// {"MNEMOS_LAB_USERS": "<id>,<id>"} (production accounts with a known
// user_id). The output goes next to the secrets folder, never into the
// repository. Usage: dart tools/lab/defines.dart <out.json>
import 'dart:convert';
import 'dart:io';

void main(List<String> args) {
  final secrets = Platform.environment['MNEMOS_SECRETS'];
  if (secrets == null || secrets.isEmpty) {
    stderr.writeln('MNEMOS_SECRETS is not set (plan/STAGE_01.md)');
    exit(2);
  }
  final accounts = jsonDecode(
    File('$secrets/test_accounts.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final ids = [
    for (final a
        in (accounts['production'] as List).cast<Map<String, dynamic>>())
      if ((a['user_id'] as num?) case final id? when id != 0) id,
  ];
  File(args.single)
      .writeAsStringSync(jsonEncode({'MNEMOS_LAB_USERS': ids.join(',')}));
  stdout.writeln('whitelisted accounts: ${ids.length}');
}
