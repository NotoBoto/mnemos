/// Creating a storage in an empty channel and opening an existing one with
/// the password (CRYPTO_SPEC.md 4.3–4.4; MNEMOS_REQUIREMENTS.md 3.2: the
/// first pinned message explains what the channel is).
library;

import 'dart:typed_data';

import '../backend/channel_backend.dart';
import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../crypto/envelope.dart';
import '../crypto/errors.dart';
import '../crypto/key_hierarchy.dart';
import '../crypto/keys_file.dart';
import '../crypto/keys_selection.dart';
import '../crypto/primitives.dart';
import '../crypto/recovery_key.dart';
import '../testing/crash_point.dart';

/// File name of `keys.bin` documents in the channel.
const String keysFileName = 'keys.bin';

/// Text of the first pinned message of a storage channel.
const String storageNotice =
    'Это хранилище Mnemos. Не удаляйте сообщения вручную.\n'
    'This is a Mnemos storage. Do not delete messages by hand.';

/// An opened storage: what a profile needs.
final class OpenedStorage {
  OpenedStorage(
    this.storageId,
    this.keys,
    this.keysHash, {
    this.recoveryKey,
    this.flags = 0,
  });
  final Uint8List storageId;
  final KeyRing keys;

  /// Hash of the accepted `keys.bin` (CRYPTO-4.3-c, item 3).
  final Uint8List keysHash;

  /// Only right after [createStorage]: shown once, then disposed.
  final RecoveryKey? recoveryKey;

  /// `flags` of the `keys.bin` it was opened with (CRYPTO-4.3-g). Trusted
  /// only once the file is accepted ([decideKeysAcceptance]); the first run
  /// uses it for the banners of a storage it just made or opened.
  final int flags;

  /// No storage password yet (CRYPTO-4.1-f).
  bool get passwordUnset => flags & KeysFormat.flagPwUnset != 0;

  /// Nobody has seen the recovery key (CRYPTO-4.2-e).
  bool get recoveryKeyUnseen => flags & KeysFormat.flagRkUnseen != 0;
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
      parsePartFileName(name) != null ||
      (caption != null && caption.startsWith(EnvelopeFormat.captionPrefix));
}

/// What a channel is, from its pinned messages (the first run's search
/// for storages, docs/ARCHITECTURE.md, section 10).
enum StorageChannelKind {
  /// A pinned `keys.bin`: a storage to open.
  storage,

  /// Only the notice of Mnemos: creating stopped before `keys.bin`
  /// (an «unfinished» channel), [createStorage] with `reuseNotice` ends it.
  unfinished,

  /// Nothing of Mnemos pinned.
  other,
}

StorageChannelKind storageKindOf(Iterable<ChannelEntry> pinned) {
  var notice = false;
  for (final e in pinned) {
    if (e.fileName == keysFileName) return StorageChannelKind.storage;
    if (e.text == storageNotice) notice = true;
  }
  return notice ? StorageChannelKind.unfinished : StorageChannelKind.other;
}

/// New keys before the channel exists. With a [password] the caller shows
/// [NewStorage.recoveryKey]; without one (CRYPTO-4.1-f, CRYPTO-4.2-e) the
/// storage has no password and the key is wiped here, right after
/// `wrap_rk` (review of PR 64, minor 6): it is never shown, so it does not
/// wait in the draft through the network steps; [NewStorage.recoveryKey]
/// is then disposed. The caller stores MK on the device BEFORE
/// [createStorage] publishes `keys.bin` (CRYPTO_SPEC.md 10).
NewStorage prepareStorage({
  required CryptoPrimitives crypto,
  Uint8List? password,
  KeysService? keysService,
}) {
  final s = (keysService ?? KeysService(crypto)).create(password);
  if (password == null) s.recoveryKey.dispose();
  return s;
}

/// Creates a storage in an empty channel: `keys.bin` (pinned) and the
/// notice (pinned first). Empty means without Mnemos messages (SYNC-13-a):
/// the "channel created" service message of Telegram, or a channel the user
/// made in the official app, is fine. Throws [StateError] otherwise.
///
/// [prepared]: keys from [prepareStorage] (else new ones). [reuseNotice]:
/// an unfinished channel ([StorageChannelKind.unfinished]) whose only
/// Mnemos messages are the notice is fine too; its notice stays and is
/// pinned again if it is not.
Future<OpenedStorage> createStorage({
  required CryptoPrimitives crypto,
  required ChannelBackend channel,
  Uint8List? password,
  NewStorage? prepared,
  bool reuseNotice = false,
  KeysService? keysService,
}) async {
  if ((password == null) == (prepared == null)) {
    throw ArgumentError('either a password or prepared keys');
  }
  ChannelEntry? oldNotice;
  await for (final e in readWholeChannel(channel)) {
    if (reuseNotice && e.text == storageNotice) {
      oldNotice ??= e;
      continue;
    }
    if (isMnemosMessage(e)) {
      throw StateError('the channel already holds Mnemos data');
    }
  }
  final s =
      prepared ??
      prepareStorage(
        crypto: crypto,
        password: password,
        keysService: keysService,
      );
  if (oldNotice == null) {
    final notice = await channel.sendText(storageNotice);
    // Sent, not pinned yet: the channel is not «unfinished» to the search
    // until the wizard pins it (review A of PR 97, В4).
    crashPoint('storage.create.notice_sent');
    await channel.setPinned(notice.id, pinned: true);
  } else if (!oldNotice.pinned) {
    await channel.setPinned(oldNotice.id, pinned: true);
  }
  final bytes = s.keysFile.encode();
  final keys = await channel.sendDocumentMessage(keysFileName, bytes);
  // Sent, not pinned yet: the search still finds it a storage (review of
  // PR 2); the wizard's bench kills here (app/test/first_run).
  crashPoint('storage.create.keys_sent');
  await channel.setPinned(keys.id, pinned: true);
  return OpenedStorage(
    s.keysFile.storageId,
    s.keyRing,
    keysFileHash(crypto, bytes),
    recoveryKey: s.recoveryKey,
    flags: s.keysFile.flags,
  );
}

/// ПР-14: [createStorage] of [prepared] into [channel] failed after
/// `keys.bin` was sent (the pin failed, or the answer was lost). The copy
/// whose bytes are exactly the prepared file is pinned if it is not, and
/// the storage is returned as [createStorage] would have (its MK is on
/// this device already, CRYPTO_SPEC.md 10). Null: it was not sent.
Future<OpenedStorage?> resumeCreatedStorage({
  required CryptoPrimitives crypto,
  required ChannelBackend channel,
  required NewStorage prepared,
}) async {
  final bytes = prepared.keysFile.encode();
  await for (final e in readWholeChannel(channel)) {
    if (e.fileName != keysFileName) continue;
    if (await channel.documentSize(e.id) != bytes.length) continue;
    if (!bytesEqual(await channel.downloadDocument(e.id), bytes)) continue;
    if (!e.pinned) await channel.setPinned(e.id, pinned: true);
    return OpenedStorage(
      prepared.keysFile.storageId,
      prepared.keyRing,
      keysFileHash(crypto, bytes),
      recoveryKey: prepared.recoveryKey,
      flags: prepared.keysFile.flags,
    );
  }
  return null;
}

/// Largest `keys.bin` worth downloading: the header, flags and MAC
/// (234 bytes) plus 1000 `old_keys` entries of 76 bytes (CRYPTO-4.3-b,
/// CRYPTO-4.3-f, CRYPTO-4.3-g).
const int maxKeysFileBytes = KeysFormat.maxSize;

/// What a device without MK can tell about the storage password from the
/// `keys.bin` copies in the channel (CRYPTO-4.3-g).
enum StoragePasswordState {
  /// At least one copy has `pw_unset` cleared: ask for the password.
  set,

  /// Every copy of this storage has `pw_unset`: no password exists yet,
  /// only the first device opens the storage. The only state in which
  /// «Начать заново» or a silent recreation may delete the channel.
  unset,

  /// No `keys.bin` copy in the channel at all.
  none,

  /// No copy has `pw_unset` cleared, but a copy could not be read (too
  /// large, malformed, a newer format, an unknown flag): it may hold a
  /// password, so it counts as one — never deleted (CRYPTO-4.3-g: the
  /// second-device screen only when EVERY candidate has `pw_unset`).
  unknown,
}

/// CRYPTO-4.3-g: reads every `keys.bin` copy (pinned and in the history) of
/// [storageId] (or of any storage, when null) WITHOUT opening it and says
/// whether a password exists. A planted copy with `pw_unset` cannot hide
/// the password field: one copy without the flag is enough for
/// [StoragePasswordState.set]; one copy that cannot be read (its
/// `storage_id` is unknown too) makes it [StoragePasswordState.unknown].
/// "Start over" calls this again right before it deletes the channel
/// (MNEMOS_REQUIREMENTS.md 4.1) and deletes only on
/// [StoragePasswordState.unset].
Future<StoragePasswordState> storagePasswordState({
  required ChannelBackend channel,
  Uint8List? storageId,
}) async {
  var unset = false;
  var unknown = false;
  final seen = <int>{};
  Future<bool> look(ChannelEntry e) async {
    if (e.fileName != keysFileName || !seen.add(e.id)) return false;
    if (await channel.documentSize(e.id) > maxKeysFileBytes) {
      unknown = true;
      return false;
    }
    final KeysFile file;
    try {
      file = KeysFile.parse(await channel.downloadDocument(e.id));
    } on MnemosCryptoException {
      unknown = true;
      return false;
    }
    if (storageId != null && !bytesEqual(file.storageId, storageId)) {
      return false;
    }
    if (!file.passwordUnset) return true;
    unset = true;
    return false;
  }

  final pinned = await channel.pinnedMessages();
  for (var i = 0; i < pinned.length; i += StorageChannel.batch) {
    final end = i + StorageChannel.batch < pinned.length
        ? i + StorageChannel.batch
        : pinned.length;
    for (final e in await channel.getMessages(pinned.sublist(i, end))) {
      if (e != null && await look(e)) return StoragePasswordState.set;
    }
  }
  await for (final e in readWholeChannel(channel)) {
    if (await look(e)) return StoragePasswordState.set;
  }
  if (unknown) return StoragePasswordState.unknown;
  return unset ? StoragePasswordState.unset : StoragePasswordState.none;
}

/// The `storage_id` of the storage in [channel] for
/// [storagePasswordState] (CRYPTO-4.3-g: only candidates of this storage
/// count): the one of the readable pinned `keys.bin` copies; when none is
/// pinned (sent, not pinned yet), the one of the copies in the history.
/// Null when there is none or the copies name more than one storage: then
/// every copy counts, whatever its storage.
Future<Uint8List?> channelStorageId(ChannelBackend channel) async {
  Uint8List? id;
  var many = false;
  Future<void> look(ChannelEntry e) async {
    if (e.fileName != keysFileName) return;
    if (await channel.documentSize(e.id) > maxKeysFileBytes) return;
    final KeysFile file;
    try {
      file = KeysFile.parse(await channel.downloadDocument(e.id));
    } on MnemosCryptoException {
      return;
    }
    if (id == null) {
      id = file.storageId;
    } else if (!bytesEqual(id!, file.storageId)) {
      many = true;
    }
  }

  final pinned = await channel.pinnedMessages();
  for (var i = 0; i < pinned.length; i += StorageChannel.batch) {
    final end = i + StorageChannel.batch < pinned.length
        ? i + StorageChannel.batch
        : pinned.length;
    for (final e in await channel.getMessages(pinned.sublist(i, end))) {
      if (e != null) await look(e);
    }
  }
  if (id == null) {
    await for (final e in readWholeChannel(channel)) {
      await look(e);
    }
  }
  return many ? null : id;
}

/// The last check of «Начать заново» right before the channel is deleted
/// (CRYPTO-4.3-g, MNEMOS_REQUIREMENTS.md 4.1; review of PR 64, В1 and
/// minor 5): EVERY `keys.bin` copy of [channel] — pinned and in the whole
/// history, of any `storage_id` — is readable and has `pw_unset`, and
/// there is at least one. A copy with a password that is sent but not
/// pinned yet («Защитить» on the first device: sent, then pinned), a copy
/// of another storage with a password, or one it cannot read (too large,
/// malformed, a newer format, an unknown flag): false. Journal records are
/// sealed, so a `keys.update`/`keys.rotate` cannot be told without MK; each
/// of them names a `keys.bin` copy published before it, which is read here.
Future<bool> allKeysCopiesUnset(ChannelBackend channel) async =>
    await unsetKeysCopies(channel) != null;

/// [allKeysCopiesUnset] with the ids of the copies it read: null when it
/// is false. Only these ids may be deleted by [deleteStorageMessages]
/// (review of PR 64, 5б: a copy sent after this read is never deleted).
Future<Set<int>?> unsetKeysCopies(ChannelBackend channel) async {
  var any = false;
  final seen = <int>{};
  Future<bool> look(ChannelEntry e) async {
    if (e.fileName != keysFileName || !seen.add(e.id)) return true;
    if (await channel.documentSize(e.id) > maxKeysFileBytes) return false;
    try {
      final file = KeysFile.parse(await channel.downloadDocument(e.id));
      if (!file.passwordUnset) return false;
    } on MnemosCryptoException {
      return false;
    }
    any = true;
    return true;
  }

  final pinned = await channel.pinnedMessages();
  for (var i = 0; i < pinned.length; i += StorageChannel.batch) {
    final end = i + StorageChannel.batch < pinned.length
        ? i + StorageChannel.batch
        : pinned.length;
    for (final e in await channel.getMessages(pinned.sublist(i, end))) {
      if (e != null && !await look(e)) return null;
    }
  }
  await for (final e in readWholeChannel(channel)) {
    if (!await look(e)) return null;
  }
  return any ? seen : null;
}

/// A message of the user: neither one Mnemos writes ([isMnemosMessage])
/// nor a Telegram service message of the known kinds
/// ([ChannelEntry.service]) — a post, photo, video, voice note, poll or
/// sticker, or a type this app does not know.
bool isUserMessage(ChannelEntry e) => !e.service && !isMnemosMessage(e);

/// Whether [channel] holds a message of the user ([isUserMessage]): then
/// «Начать заново» keeps the channel and deletes only the messages of
/// Mnemos (owner's decision 5б of 18.12.2026, MNEMOS_REQUIREMENTS.md 4.1).
Future<bool> holdsUserMessages(ChannelBackend channel) async {
  await for (final e in readWholeChannel(channel)) {
    if (isUserMessage(e)) return true;
  }
  return false;
}

/// «Начать заново» in a channel that holds messages of the user (owner's
/// decision 5б of 18.12.2026): the channel stays, only the messages of
/// Mnemos ([isMnemosMessage]) are deleted. Called only once every check of
/// deleting the storage passed (`StorageFinder.deleteStorage`: the owner,
/// a storage, every `keys.bin` copy with `pw_unset`): [verified] are the
/// ids of the copies that check read ([unsetKeysCopies]). The `keys.bin`
/// copies and the notice go first, so that the storage is gone at once,
/// as with `deleteChat`. Only [verified] copies are ever deleted: a copy
/// that is not among them (a password set on the first device a moment
/// after the check), found by the read here or sent before any batch,
/// stops everything ([StateError]) — that copy, the journal and the files
/// stay. Then [finishMnemosDeletion].
Future<void> deleteStorageMessages(
  ChannelBackend channel, {
  required Set<int> verified,
}) async {
  final first = <int>[];
  var last = 0;
  await for (final e in readWholeChannel(channel)) {
    if (e.id > last) last = e.id;
    if (e.fileName == keysFileName) {
      if (!verified.contains(e.id)) {
        throw StateError('a keys.bin copy not checked');
      }
      first.add(e.id);
    } else if (e.text == storageNotice) {
      first.add(e.id);
    }
  }
  if (!await _deleteGuarded(channel, first, last)) {
    throw StateError('a keys.bin copy was sent meanwhile');
  }
  if (!await finishMnemosDeletion(channel)) {
    throw StateError('a keys.bin copy was sent meanwhile');
  }
}

/// The rest of [deleteStorageMessages], and its retry after a lost answer
/// or a killed process (ПР-14). False, touching nothing, while a
/// `keys.bin` copy is in [channel]: the storage is not gone, so all its
/// checks must run again. Otherwise every message of Mnemos left (the
/// journal, the files, the notice) is deleted; messages of the user and
/// Telegram service messages stay. True.
/// A `keys.bin` copy sent while it deletes stops it before the next
/// batch: false, the rest stays.
Future<bool> finishMnemosDeletion(ChannelBackend channel) async {
  final ids = <int>[];
  var last = 0;
  await for (final e in readWholeChannel(channel)) {
    if (e.id > last) last = e.id;
    if (e.fileName == keysFileName) return false;
    if (isMnemosMessage(e)) ids.add(e.id);
  }
  return _deleteGuarded(channel, ids, last);
}

/// Deletes [ids] in batches; before EACH batch the messages sent after
/// [last] (new messages only get larger ids) are read: a `keys.bin` copy
/// among them stops it, false. True when all went.
Future<bool> _deleteGuarded(
  ChannelBackend channel,
  List<int> ids,
  int last,
) async {
  for (var i = 0; i < ids.length; i += StorageChannel.batch) {
    await for (final e in readWholeChannel(channel, afterId: last)) {
      if (e.id > last) last = e.id;
      if (e.fileName == keysFileName) return false;
    }
    final end = i + StorageChannel.batch < ids.length
        ? i + StorageChannel.batch
        : ids.length;
    await channel.deleteMessages(ids.sublist(i, end));
  }
  return true;
}

/// CRYPTO_SPEC.md 10: the `storage_id` of a storage without a password
/// that holds nothing to lose — only the notice, `keys.bin` copies of one
/// storage, every one with `pw_unset`, and Telegram service messages of
/// the known kinds ([ChannelEntry.service], the rule of
/// `StorageFinder.deleteUnfinished`). Null otherwise (a file, a journal
/// record, a post, photo, video, voice note, poll or sticker of the user, a
/// copy with a password, two storages, an unreadable copy). The first run of the device that made it
/// recreates it silently when its MK is gone (the app was killed before
/// the profile was written).
Future<Uint8List?> emptyStorageWithoutPassword(ChannelBackend channel) async {
  Uint8List? id;
  await for (final e in readWholeChannel(channel)) {
    if (e.text == storageNotice) continue;
    // Only a known Telegram service message; a photo has no text either
    // (review of PR 64, В2).
    if (e.service) continue;
    if (e.fileName != keysFileName) return null;
    if (await channel.documentSize(e.id) > maxKeysFileBytes) return null;
    final KeysFile file;
    try {
      file = KeysFile.parse(await channel.downloadDocument(e.id));
    } on MnemosCryptoException {
      return null;
    }
    if (!file.passwordUnset) return null;
    if (id != null && !bytesEqual(id, file.storageId)) return null;
    id = file.storageId;
  }
  return id;
}

/// CRYPTO-4.3-f: at most this many candidates are tried at login (each
/// costs one Argon2id); planted files cannot make a login endless.
const int maxKeysAttempts = 16;

/// Opens an existing storage with the [password] or the [recoveryKey]
/// (exactly one), CRYPTO-4.3-f: candidates are the pinned `keys.bin`
/// copies, then (if none of them opens) the copies found in the history of
/// the channel, each at most [maxKeysFileBytes] (the size is known before
/// the download). They are tried in the order of CRYPTO-4.3-c item 2; the
/// first that opens and passes `keys_mac` is used, so a planted file that
/// does not open does not look like a wrong password. Whether the file is
/// legitimate is decided after the journal is read ([decideKeysAcceptance]).
///
/// Throws [WrongPasswordException] or [WrongRecoveryKeyException] when no
/// candidate opens with it, and [StateError] when the channel holds no
/// storage.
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
  final ks = keysService ?? KeysService(crypto);
  final tried = <int>{};
  MnemosCryptoException? failure;

  Future<KeysCandidate?> candidate(
    ChannelEntry e, {
    required bool pinned,
  }) async {
    if (e.fileName != keysFileName || !tried.add(e.id)) return null;
    if (await channel.documentSize(e.id) > maxKeysFileBytes) return null;
    return KeysCandidate(
      bytes: await channel.downloadDocument(e.id),
      messageId: e.id,
      pinned: pinned,
    );
  }

  var attempts = 0;
  OpenedStorage? tryOpen(List<KeysCandidate> found) {
    for (final (c, file) in orderKeysCandidates(found)) {
      // A copy with `pw_unset` is refused without Argon2id: planted ones
      // must not use up the attempts of a password login (review of PR 64,
      // minor 4).
      if (password != null && file.passwordUnset) {
        failure ??= const WrongPasswordException();
        continue;
      }
      if (attempts++ >= maxKeysAttempts) return null;
      try {
        final ring = password != null
            ? ks.openWithPassword(file, password)
            : ks.openWithRecoveryKey(file, recoveryKey!);
        return OpenedStorage(
          file.storageId,
          ring,
          keysFileHash(crypto, c.bytes),
          flags: file.flags,
        );
      } on MnemosCryptoException catch (e) {
        // A wrong password is reported over a damaged or planted file.
        if (failure is! WrongPasswordException &&
            failure is! WrongRecoveryKeyException) {
          failure = e;
        }
      }
    }
    return null;
  }

  final pinnedFound = <KeysCandidate>[];
  final pinned = await channel.pinnedMessages();
  for (var i = 0; i < pinned.length; i += StorageChannel.batch) {
    final ids = pinned.sublist(
      i,
      i + StorageChannel.batch < pinned.length
          ? i + StorageChannel.batch
          : pinned.length,
    );
    for (final e in await channel.getMessages(ids)) {
      if (e == null) continue;
      final c = await candidate(e, pinned: true);
      if (c != null) pinnedFound.add(c);
    }
  }
  final fromPinned = tryOpen(pinnedFound);
  if (fromPinned != null) return fromPinned;

  // Pinned copies were tried already; newest copies first on a tie.
  final history = <KeysCandidate>[];
  await for (final e in readWholeChannel(channel)) {
    final c = await candidate(e, pinned: false);
    if (c != null) history.add(c);
  }
  final fromHistory = tryOpen(history);
  if (fromHistory != null) return fromHistory;
  if (history.isEmpty && pinnedFound.isEmpty) {
    throw StateError('no keys.bin in the channel');
  }
  final f = failure;
  if (f is WrongPasswordException || f is WrongRecoveryKeyException) throw f!;
  throw StateError('no readable keys.bin');
}
