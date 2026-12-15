/// TDLib for Mnemos through its JSON interface (`tdjson`) and `dart:ffi`.
///
/// The native library is bundled by this plugin; tools/fetch_tdlib.sh puts the
/// pinned build (tools/tdlib.version) in place.
library;

export 'src/client.dart';
export 'src/native.dart'
    show TdJsonApi, TdJsonFfi, defaultLibraryPath, tdjsonPathVariable;
export 'src/receiver.dart' show TdEventSource, TdReceiverIsolate;
export 'src/account/storage_finder.dart';
export 'src/account/telegram_login.dart';
export 'src/backend/mirror_account.dart';
export 'src/backend/td_errors.dart';
export 'src/backend/tdlib_channel_backend.dart';
export 'src/backend/tdlib_session.dart';
