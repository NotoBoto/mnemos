// The diagnostic log of one profile (requirements 8.6; docs/ARCHITECTURE.md,
// section 6): the core's events of an open profile, in a file of the
// profile's own folder, sealed with its local cache key. It goes away with
// the folder and the key.

import 'dart:io';

import 'package:mnemos_core/mnemos_core.dart';

import '../core/profile_keys.dart';
import '../lock/app_lock.dart' show AppLock;
import 'app_diag_store.dart';

/// The file, in the profile's folder.
const profileLogName = 'diag.log';

/// Opens the log of profile [id] in its folder [dir]. Null when it cannot
/// be opened, or while an unfinished wipe of the local data deletes every
/// `mnemos.*` key (no new key meanwhile): the profile works without a log.
Future<DiagLog?> openProfileLog({
  required ProfileKeyStore keys,
  required String dir,
  required String id,
  required int limitKib,
}) async {
  try {
    if (await keys.vault.read(AppLock.wipingName) != null) return null;
    final store = AppDiagStore(
      File('$dir${Platform.pathSeparator}$profileLogName'),
      maxFileBytes: limitKib * 1024,
    )..read();
    return openDiagLog(
      keys.crypto,
      await keys.cacheKey(id),
      store,
      limitKib,
      () => DateTime.now().millisecondsSinceEpoch,
    );
  } on Object {
    return null;
  }
}
