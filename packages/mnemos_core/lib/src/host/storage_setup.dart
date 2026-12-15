/// Creating a storage in an empty channel and opening an existing one with
/// the password (CRYPTO_SPEC.md 4.3–4.4; MNEMOS_REQUIREMENTS.md 3.2: the
/// first pinned message explains what the channel is).
library;

import 'dart:typed_data';

import '../backend/channel_backend.dart';
import '../backend/storage_channel.dart';
import '../crypto/envelope.dart';
import '../crypto/errors.dart';
import '../crypto/key_hierarchy.dart';
import '../crypto/keys_file.dart';
import '../crypto/keys_selection.dart';
import '../crypto/primitives.dart';
import '../crypto/recovery_key.dart';

/// File name of `keys.bin` documents in the channel.
const String keysFileName = 'keys.bin';

/// Text of the first pinned message of a storage channel.
const String storageNotice =
    'Это хранилище Mnemos. Не удаляйте сообщения вручную.\n'
    'This is a Mnemos storage. Do not delete messages by hand.';

/// An opened storage: what a profile needs.
final class OpenedStorage {
  OpenedStorage(this.storageId, this.keys, this.keysHash, {this.recoveryKey});
  final Uint8List storageId;
  final KeyRing keys;

  /// Hash of the accepted `keys.bin` (CRYPTO-4.3-c, item 3).
  final Uint8List keysHash;

  /// Only right after [createStorage]: shown once, then disposed.
  final RecoveryKey? recoveryKey;
}

/// SYNC-13-a: a message Mnemos writes (a journal record, a part or block
/// with its caption, `keys.bin`, the notice). Telegram service messages
/// ("channel created", a new title or photo) and other foreign messages are
/// not.
bool isMnemosMessage(ChannelEntry e) {
  final text = e.text;
  final name = e.fileName;
  final caption = e.caption;
  return (text != null &&
          (text.startsWith(EnvelopeFormat.journalPrefix) ||
              text.startsWith(EnvelopeFormat.captionPrefix) ||
              text == storageNotice)) ||
      name == keysFileName ||
      (name != null && name.endsWith('.mnm')) ||
      (caption != null && caption.startsWith(EnvelopeFormat.captionPrefix));
}

/// Creates a storage in an empty channel: `keys.bin` (pinned) and the
/// notice (pinned first). Empty means without Mnemos messages (SYNC-13-a):
/// the "channel created" service message of Telegram, or a channel the user
/// made in the official app, is fine. Throws [StateError] otherwise.
Future<OpenedStorage> createStorage({
  required CryptoPrimitives crypto,
  required ChannelBackend channel,
  required Uint8List password,
  KeysService? keysService,
}) async {
  await for (final e in readWholeChannel(channel)) {
    if (isMnemosMessage(e)) {
      throw StateError('the channel already holds Mnemos data');
    }
  }
  final ks = keysService ?? KeysService(crypto);
  final s = ks.create(password);
  final notice = await channel.sendText(storageNotice);
  await channel.setPinned(notice.id, pinned: true);
  final bytes = s.keysFile.encode();
  final keys = await channel.sendDocumentMessage(keysFileName, bytes);
  await channel.setPinned(keys.id, pinned: true);
  return OpenedStorage(
    s.keysFile.storageId,
    s.keyRing,
    keysFileHash(crypto, bytes),
    recoveryKey: s.recoveryKey,
  );
}

/// Opens an existing storage with the [password] or the [recoveryKey]
/// (exactly one): the main pinned `keys.bin` (CRYPTO-4.3-c). Throws
/// [WrongPasswordException] for a wrong password, [WrongRecoveryKeyException]
/// for a wrong recovery key and [StateError]
/// when the channel holds no storage.
Future<OpenedStorage> openStorage({
  required CryptoPrimitives crypto,
  required ChannelBackend channel,
  Uint8List? password,
  RecoveryKey? recoveryKey,
  KeysService? keysService,
}) async {
  if ((password == null) == (recoveryKey == null)) {
    throw ArgumentError('either a password or a recovery key');
  }
  final candidates = <KeysCandidate>[];
  final pinned = await channel.pinnedMessages();
  for (var i = 0; i < pinned.length; i += StorageChannel.batch) {
    final ids = pinned.sublist(
      i,
      i + StorageChannel.batch < pinned.length
          ? i + StorageChannel.batch
          : pinned.length,
    );
    for (final e in await channel.getMessages(ids)) {
      if (e == null || e.fileName != keysFileName) continue;
      candidates.add(
        KeysCandidate(
          bytes: await channel.downloadDocument(e.id),
          messageId: e.id,
          pinned: true,
        ),
      );
    }
  }
  if (candidates.isEmpty) throw StateError('no keys.bin in the channel');
  // The storage id comes from the newest pinned file that parses.
  Uint8List? storageId;
  for (final c in candidates.reversed) {
    try {
      storageId = KeysFile.parse(c.bytes).storageId;
      break;
    } on MnemosCryptoException {
      continue;
    }
  }
  if (storageId == null) throw StateError('no readable keys.bin');
  final main = chooseMainKeys(candidates, storageId);
  if (main == null) throw StateError('no readable keys.bin');
  final ks = keysService ?? KeysService(crypto);
  final ring = password != null
      ? ks.openWithPassword(main.$2, password)
      : ks.openWithRecoveryKey(main.$2, recoveryKey!);
  return OpenedStorage(storageId, ring, keysFileHash(crypto, main.$1.bytes));
}
