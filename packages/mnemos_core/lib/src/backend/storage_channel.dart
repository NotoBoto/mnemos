/// The storage channel as the maintenance code of stage 2c needs it:
/// snapshots, garbage collection, compaction, re-encryption, recovery and
/// the integrity check (INDEX_SYNC_SPEC.md 6, 7, 10).
///
/// Stage 2d builds the full `ChannelBackend` (queues, FLOOD_WAIT, streams,
/// TDLib) and implements this interface on top of it. Implementations pace
/// their own requests (pauses against flood, INDEX_SYNC_SPEC.md 7.2, 10);
/// the core only keeps batches at the sizes the specification names.
library;

import 'dart:typed_data';

/// One message of the channel.
final class ChannelEntry {
  const ChannelEntry({
    required this.id,
    required this.date,
    this.text,
    this.fileName,
    this.caption,
    this.pinned = false,
    this.service = false,
  });

  /// Telegram `msg_id`.
  final int id;

  /// Message date from the server, seconds.
  final int date;

  /// Text of a text message (journal records); null for documents.
  final String? text;

  /// Document file name (`<object_id hex>.<part>.mnm`, `keys.bin`, …).
  final String? fileName;

  /// Document caption (`μ1:` envelope for object parts).
  final String? caption;

  final bool pinned;

  /// A Telegram service message of a known harmless kind ("channel
  /// created", a new title or photo, a pin; review of PR 64, finding В2):
  /// only an explicit list of TDLib types sets it. Anything else without
  /// [text], [fileName] or [caption] (a photo, a video, a voice note, a
  /// poll, a sticker, a type this app does not know) is NOT service: code
  /// that deletes a channel treats it as content of the user.
  final bool service;

  bool get isDocument => fileName != null;
}

abstract interface class StorageChannel {
  /// Sends a document; returns its message id.
  Future<int> sendDocument(String fileName, Uint8List bytes, {String? caption});

  /// Whole content of a document message.
  Future<Uint8List> downloadDocument(int msgId);

  /// Drops the copy of the document of [msgId] kept on this device (the
  /// file cache of TDLib, `deleteFile`), so the next [downloadDocument]
  /// asks the server (SYNC-7.3-e, SYNC-7.3-c). Nothing in the channel
  /// changes; no copy is not an error.
  Future<void> forgetLocalCopy(int msgId);

  /// Replaces the caption of a document (re-sealing, SYNC-4.1-e).
  Future<void> editCaption(int msgId, String caption);

  Future<void> setPinned(int msgId, {required bool pinned});

  /// Ids of pinned messages, ascending.
  Future<List<int>> pinnedMessages();

  /// The messages with these ids (at most [StorageChannel.batch] at once);
  /// null where a message does not exist (INDEX_SYNC_SPEC.md 10, item 1).
  Future<List<ChannelEntry?>> getMessages(List<int> ids);

  /// Messages with id greater than [afterId], ascending, at most [limit].
  Future<List<ChannelEntry>> history({int afterId = 0, int limit = batch});

  /// Deletes messages (at most [StorageChannel.batch] at once).
  Future<void> deleteMessages(List<int> ids);

  /// Requests go in batches of 100 messages (INDEX_SYNC_SPEC.md 5.1, 10).
  static const int batch = 100;
}

/// Parses a part file name (`partFileName`, CRYPTO-5.4-a) into (object id
/// hex, part index), or null.
(String, int)? parsePartFileName(String? name) {
  if (name == null) return null;
  final m = RegExp(r'^([0-9a-f]{32})\.(\d{1,6})\.mnm$').firstMatch(name);
  if (m == null) return null;
  return (m[1]!, int.parse(m[2]!));
}

/// Reads the whole channel in batches (the integrity check and recovery by
/// captions, INDEX_SYNC_SPEC.md 6.5, 10).
Stream<ChannelEntry> readWholeChannel(
  StorageChannel channel, {
  int afterId = 0,
}) async* {
  var after = afterId;
  while (true) {
    final page = await channel.history(afterId: after);
    if (page.isEmpty) return;
    for (final e in page) {
      yield e;
    }
    after = page.last.id;
  }
}
