import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// Build-time settings of the Lab (debug builds only, plan/STAGE_01.md).
///
/// They come from `--dart-define-from-file`: `$MNEMOS_SECRETS/telegram.json`
/// (`TG_API_ID`, `TG_API_HASH`) and the file `tools/lab/defines.sh` writes
/// from `$MNEMOS_SECRETS/test_accounts.json` (`MNEMOS_LAB_USERS`). Nothing of
/// it is in the repository (INVARIANTS.md #24).
abstract final class LabConfig {
  static const apiIdText = String.fromEnvironment('TG_API_ID');
  static const apiHash = String.fromEnvironment('TG_API_HASH');

  /// Comma-separated `user_id` whitelist of production test accounts.
  static const _users = String.fromEnvironment('MNEMOS_LAB_USERS');

  static int? get apiId => int.tryParse(apiIdText);

  static bool get hasApiKey => apiId != null && apiHash.isNotEmpty;

  /// Whitelisted accounts (INVARIANTS.md #22). `0` (not known yet) is never
  /// whitelisted.
  static Set<int> get allowedUsers => {
    for (final s in _users.split(','))
      if (int.tryParse(s.trim()) case final id? when id != 0) id,
  };
}

/// Folders of the Lab outside any worktree (plan/README.md §4):
/// `%LOCALAPPDATA%\mnemos-dev\` on Windows, the app support folder on Android.
final class LabPaths {
  LabPaths._(this.root);

  final Directory root;

  static Future<LabPaths> resolve() async {
    final local = Platform.environment['LOCALAPPDATA'];
    final Directory root;
    if (Platform.isWindows && local != null) {
      root = Directory('$local${Platform.pathSeparator}mnemos-dev');
    } else {
      root = Directory(
        '${(await getApplicationSupportDirectory()).path}'
        '${Platform.pathSeparator}mnemos-dev',
      );
    }
    final paths = LabPaths._(root);
    await paths.lab.create(recursive: true);
    await paths.work.create(recursive: true);
    return paths;
  }

  String _join(List<String> parts) =>
      [root.path, ...parts].join(Platform.pathSeparator);

  /// TDLib database of one account: `tdlib-data\<account>`.
  Directory tdlib(String account) => Directory(_join(['tdlib-data', account]));

  /// Lab state, results and log.
  Directory get lab => Directory(_join(['lab']));

  /// Big generated test files (deleted at the end of the stage).
  Directory get work => Directory(_join(['lab', 'work']));

  File get stateFile => File(_join(['lab', 'state.json']));

  File get logFile => File(_join(['lab', 'lab.log']));

  File resultFile(String check) =>
      File(_join(['lab', 'results', '$check.json']));
}

/// Small persistent key-value state of the Lab (chat ids, message ids, progress
/// of long checks). Lives in [LabPaths.stateFile], never in the repository.
final class LabState {
  LabState._(this._file, this._data);

  final File _file;
  final Map<String, dynamic> _data;

  static Future<LabState> load(LabPaths paths) async {
    final file = paths.stateFile;
    var data = <String, dynamic>{};
    if (await file.exists()) {
      data = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    }
    return LabState._(file, data);
  }

  T? get<T>(String key) => _data[key] as T?;

  Future<void> set(String key, Object? value) async {
    if (value == null) {
      _data.remove(key);
    } else {
      _data[key] = value;
    }
    final tmp = File('${_file.path}.tmp');
    await tmp.writeAsString(const JsonEncoder.withIndent(' ').convert(_data));
    await tmp.rename(_file.path);
  }
}
