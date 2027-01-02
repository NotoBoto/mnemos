// Writes the Lab's dart-define file from $MNEMOS_SECRETS/test_accounts.json:
// {"MNEMOS_LAB_USERS": "<id>,<id>", "MNEMOS_LAB_TEST_DC_USERS": "...",
// "MNEMOS_NEVER_USER_IDS": "..."}
// (accounts with a known user_id). The output goes next to the secrets folder, never into the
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
  List<num> ids(String list) => [
    for (final a
        in ((accounts[list] as List?) ?? const []).cast<Map<String, dynamic>>())
      if ((a['user_id'] as num?) case final id? when id != 0) id,
  ];
  final prod = ids('production');
  final testDc = ids('test_dc');
  File(args.single).writeAsStringSync(
    jsonEncode({
      'MNEMOS_LAB_USERS': prod.join(','),
      'MNEMOS_LAB_TEST_DC_USERS': testDc.join(','),
      // Mnemos itself (tools/battery/meas install) logs these out at once.
      'MNEMOS_NEVER_USER_IDS':
          ((accounts['never_user_ids'] as List?) ?? const []).join(','),
    }),
  );
  stdout.writeln(
    'whitelisted accounts: ${prod.length} production, '
    '${testDc.length} test servers',
  );
}
