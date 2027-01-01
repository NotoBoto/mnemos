/// The storage channel as the whole core needs it (docs/ARCHITECTURE.md,
/// section 2): everything of [StorageChannel] plus streaming parts, text
/// records, range reads, the stream of new messages, copies and invites.
///
/// Implementations: [InMemoryChannelBackend] (tests, demonstration) and
/// `TdlibChannelBackend` in `mnemos_tdlib`. Errors are
/// [ChannelException]s (`channel_errors.dart`).
library;

import 'dart:typed_data';

import 'storage_channel.dart';

/// A message the backend has sent: its id and the server date (seconds).
final class SentMessage {
  const SentMessage(this.id, this.date);
  final int id;
  final int date;
}

abstract interface class ChannelBackend implements StorageChannel {
  /// Sends a text message (journal record, `μj1:`) and returns it once the
  /// server confirmed it (`updateMessageSendSucceeded`).
  Future<SentMessage> sendText(String text);

  /// Sends a document whose bytes come as a stream of exactly [length]
  /// bytes (an object part, CRYPTO-5.2). Big parts are never held in
  /// memory by the core. [caption] is called once the stream is drained
  /// (the caption holds the hash of the part, CRYPTO-5.3-c, known only
  /// then) and before the message is sent.
  Future<SentMessage> sendPart(
    String fileName,
    int length,
    Stream<List<int>> bytes, {
    required Future<String> Function() caption,
  });

  /// Like [StorageChannel.sendDocument], with the server date.
  Future<SentMessage> sendDocumentMessage(
    String fileName,
    Uint8List bytes, {
    String? caption,
  });

  /// Replaces the attachment of a document message. Reserved: the core
  /// never calls it, state in the channel is never edited in place
  /// (SYNC-1-b, INVARIANTS.md #41).
  Future<void> replaceDocument(
    int msgId,
    String fileName,
    Uint8List bytes, {
    String? caption,
  });

  /// Size of the document of [msgId] in bytes.
  Future<int> documentSize(int msgId);

  /// Bytes `[offset, offset + length)` of the document of [msgId].
  Future<Uint8List> readRange(int msgId, int offset, int length);

  /// Copies messages to another chat (`send_copy`): sharing and mirrors.
  /// Returns the new message ids there.
  Future<List<int>> copyMessages(List<int> ids, int toChatId);

  /// An invite link to this channel (sharing channel, stage 6).
  Future<String> createInviteLink();

  /// New messages of the channel while the client is connected
  /// (`updateNewMessage`), in the order they arrive. Messages read from
  /// history are not repeated here.
  Stream<ChannelEntry> get newMessages;

  /// Id of the newest message of the channel, or 0 when it is empty.
  Future<int> topMessageId();

  /// Closes the client (INVARIANTS.md #31); further calls fail.
  Future<void> close();
}

/// One Telegram session of the account (`session` of `getActiveSessions`).
final class AccountSession {
  const AccountSession({
    required this.id,
    required this.applicationName,
    required this.deviceModel,
    required this.platform,
    required this.isCurrent,
    required this.lastActiveDate,
  });
  final int id;
  final String applicationName;
  final String deviceModel;
  final String platform;
  final bool isCurrent;

  /// Seconds.
  final int lastActiveDate;
}

/// Sessions of the Telegram account, for «Потеряно или украдено»
/// (INDEX_SYNC_SPEC.md 7.5, step 1). Backends that reach a real account
/// implement it next to [ChannelBackend].
abstract interface class AccountSessions {
  Future<List<AccountSession>> activeSessions();
  Future<void> terminateSession(int sessionId);
}

/// A backend whose Telegram client closes and opens again under an open
/// profile (INVARIANTS.md #31) implements this next to [ChannelBackend].
abstract interface class ReopeningBackend {
  /// Called each time a new client begins to open, before any request can
  /// reach it: what the profile knew from the client before counts no more
  /// (SYNC-13-g, SYNC-4.1-e).
  set onReopen(void Function()? heard);
}
