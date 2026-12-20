/// The base of the adapters that hand mirror documents to `uploadObject`
/// and `downloadObject` (sync/object_io.dart): those send or download
/// documents and call nothing else on the channel.
library;

import 'dart:typed_data';

import '../backend/storage_channel.dart';

/// A [StorageChannel] whose subclass overrides [sendDocument] or
/// [downloadDocument]; every other request is a programming error and
/// throws [UnsupportedError] (it never reaches a real channel).
abstract base class DocumentsOnlyChannel implements StorageChannel {
  const DocumentsOnlyChannel();

  // coverage:ignore-start
  // Not reachable: object_io.dart calls only the one method a subclass
  // overrides. These keep an adapter from pinning, editing, listing or
  // deleting anything if that ever changes.
  static Never _unsupported() =>
      throw UnsupportedError('this adapter only moves documents');

  @override
  Future<int> sendDocument(
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) => _unsupported();
  @override
  Future<Uint8List> downloadDocument(int msgId) => _unsupported();
  @override
  Future<void> forgetLocalCopy(int msgId) => _unsupported();
  @override
  Future<void> editCaption(int msgId, String caption) => _unsupported();
  @override
  Future<void> setPinned(int msgId, {required bool pinned}) => _unsupported();
  @override
  Future<List<int>> pinnedMessages() => _unsupported();
  @override
  Future<List<ChannelEntry?>> getMessages(List<int> ids) => _unsupported();
  @override
  Future<List<ChannelEntry>> history({
    int afterId = 0,
    int limit = StorageChannel.batch,
  }) => _unsupported();
  @override
  Future<void> deleteMessages(List<int> ids) => _unsupported();
  // coverage:ignore-end
}
