/// Mnemos core: crypto, formats, index, journal and sync.
///
/// Pure Dart: no Flutter, no `dart:io` and no `dart:ffi` in the library
/// (see README.md). The caller supplies a ready [SodiumSumo] instance.
library;

export 'src/backend/channel_backend.dart';
export 'src/backend/channel_errors.dart';
export 'src/backend/in_memory_backend.dart';
export 'src/backend/storage_channel.dart';
export 'src/crypto/bytes.dart' show hexOf, hexDecode;
export 'src/diag/diag_log.dart';
export 'src/crypto/dedup.dart';
export 'src/crypto/envelope.dart';
export 'src/crypto/errors.dart';
export 'src/crypto/fk_wrap.dart';
export 'src/crypto/key_hierarchy.dart';
export 'src/crypto/keys_file.dart';
export 'src/crypto/keys_selection.dart';
export 'src/crypto/link_key.dart';
export 'src/crypto/object_cipher.dart';
export 'src/crypto/padme.dart';
export 'src/crypto/password.dart';
export 'src/crypto/password_strength.dart';
export 'src/crypto/primitives.dart';
export 'src/crypto/random.dart';
export 'src/crypto/recovery_key.dart';
export 'src/crypto/rotation.dart';
export 'src/crypto/bip39_english.dart';
export 'src/crypto/self_check.dart';
export 'src/db/schema.dart';
export 'src/db/sql.dart';
export 'src/format/caption.dart';
export 'src/format/cbor.dart';
export 'src/format/part_header.dart';
export 'src/sync/apply.dart';
export 'src/sync/engine.dart';
export 'src/sync/journal_record.dart';
export 'src/sync/names.dart';
export 'src/sync/object_io.dart';
export 'src/sync/ops.dart';
export 'src/sync/seen_ops.dart';
export 'src/sync/snapshot_file.dart';
export 'src/sync/compaction.dart';
export 'src/sync/ids.dart';
export 'src/sync/integrity.dart';
export 'src/sync/maintenance.dart';
export 'src/sync/packs.dart';
export 'src/sync/recovery.dart';
export 'src/sync/reencrypt.dart';
export 'src/sync/snapshots.dart';
export 'src/sync/state_hash.dart';
export 'src/text/case_folding.dart';
export 'src/text/unicode_normalization.dart';
export 'src/third_party_notices.dart';
export 'src/transfer/file_transfers.dart';
export 'src/transfer/local_io.dart';
export 'src/transfer/scheduler.dart';
