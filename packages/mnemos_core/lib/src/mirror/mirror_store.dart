/// Where a mirror keeps its copies (INDEX_SYNC_SPEC.md 12.3, 12.4): a folder
/// on a disk or NAS ([DiskMirrorStore], through the host's file system —
/// the core has no `dart:io`) or a channel of a second Telegram account
/// ([ChannelMirrorStore], copies by `send_copy`).
///
/// Copies are the channel's bytes and caption texts as they are: nothing is
/// decrypted (SYNC-12.1-a, INVARIANTS.md #36).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../backend/channel_backend.dart';
import '../backend/channel_errors.dart';
import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../crypto/envelope.dart' show EnvelopeFormat;
import '../crypto/primitives.dart';
import 'mirror_dates.dart' show mirrorDatesPrefix;
import 'mirror_map.dart';

/// A copy as read back from a mirror.
final class MirrorCopy {
  const MirrorCopy({
    required this.loc,
    this.text,
    this.fileName,
    this.caption,
    this.date,
    this.origMsg,
  });

  final Object loc;

  /// Text of a journal record or service text.
  final String? text;

  /// Document name and caption, as in the channel.
  final String? fileName;
  final String? caption;

  /// Date of the copy (a mirror channel), if known.
  final int? date;

  /// Original message id when the store keeps it in the name (disk
  /// journal and service files), for the emergency map (SYNC-12.2-b).
  final int? origMsg;

  /// A record of dates (SYNC-12.2-d), readable or not.
  /// On a disk only its folder tells: a `μd1:` text posted in the storage
  /// channel is copied as a service text.
  bool get isDates => switch (loc) {
    final String path => path.startsWith('meta/dates/'),
    _ => text?.startsWith(mirrorDatesPrefix) ?? false,
  };

  bool get isDocument => fileName != null;

  /// A journal record, even one that no longer looks like it: on a disk its
  /// place tells (SYNC-12.2-c).
  bool get isJournal =>
      (text?.startsWith(EnvelopeFormat.journalPrefix) ?? false) ||
      (loc is String && (loc as String).startsWith('journal/'));
}

/// The bytes of a part do not have its hash.
final class DamagedPart implements Exception {
  const DamagedPart();
}

/// [bytes], ending with [DamagedPart] if they do not have [hash]
/// (CRYPTO-5.3-c): the write that reads them then fails too.
Stream<List<int>> checkedPart(
  CryptoPrimitives crypto,
  Stream<List<int>> bytes,
  Uint8List hash,
) async* {
  final copy = StreamController<List<int>>();
  final digest = crypto.blake2bStream(copy.stream);
  try {
    await for (final chunk in bytes) {
      copy.add(chunk);
      yield chunk;
    }
  } finally {
    unawaited(copy.close());
  }
  if (!bytesEqual(await digest, hash)) throw const DamagedPart();
}

Future<bool> partHasHash(
  CryptoPrimitives crypto,
  Stream<List<int>> bytes,
  Uint8List hash,
) async => bytesEqual(await crypto.blake2bStream(bytes), hash);

abstract interface class MirrorStore {
  /// Copies [entries] of the source channel (ascending). Returns, for each
  /// of them, where the copy lies. Where the bytes pass through this device
  /// a document goes through [checked], and null stands for one whose bytes
  /// are wrong: nothing was written (SYNC-12.1-h).
  Future<List<Object?>> copy(
    List<ChannelEntry> entries, {
    required Stream<List<int>> Function(ChannelEntry, Stream<List<int>>)
    checked,
  });

  /// Changes whenever something was written here (SYNC-12.1-i); 0 while the
  /// store is empty.
  Future<int> stamp();

  /// Stores a record of dates (SYNC-12.2-d); [path] is
  /// [mirrorDatesPath], for a disk.
  Future<void> putDates(String path, String text);

  /// Stores the part files of one map batch.
  Future<void> putMap(List<PartFile> parts);

  /// Removes copies (GC of the mirror, SYNC-12.1-b). Returns the ones that
  /// could not be removed (kept; tried again on the next run). A copy that
  /// is already gone counts as removed.
  Future<List<Object>> remove(List<Object> locs);

  /// Part files of map batches: (file name, caption, loader).
  Future<List<(String, String, Future<Uint8List> Function())>> mapParts();

  /// Bytes of a copied document. Like the two below, throws when the copy
  /// cannot be reached: one [enumerate] gave is never taken for a missing one.
  Future<Uint8List> bytes(Object loc);
  Future<int> length(Object loc);
  Stream<List<int>> stream(Object loc);

  /// The caption of a copied part, as it lies here now.
  Future<String?> caption(Object loc);

  /// Every copy and record of dates, in copy order (SYNC-12.2-b). What is not
  /// here is not in the mirror (SYNC-12.2-c).
  Future<List<MirrorCopy>> enumerate();
}

// ================================================================== disk

/// The host's view of the mirror folder: paths are relative and use `/`.
abstract interface class MirrorFileSystem {
  /// Writes a whole file atomically (a temporary `*.tmp`, then rename):
  /// a half-written file never counts as a copy (SYNC-12.3-a).
  Future<void> write(String path, Stream<List<int>> data);
  Future<Uint8List> read(String path);
  Stream<List<int>> openRead(String path);
  Future<int> length(String path);
  Future<bool> exists(String path);
  Future<void> delete(String path);

  /// Every file below [dir] (relative to the mirror folder), any order;
  /// temporary files are not listed.
  Future<List<String>> list(String dir);
}

/// A mirror folder in memory (tests, demonstration).
final class MemoryMirrorFileSystem implements MirrorFileSystem {
  final Map<String, Uint8List> files = {};

  @override
  Future<void> write(String path, Stream<List<int>> data) async {
    final b = BytesBuilder(copy: false);
    await for (final c in data) {
      b.add(c);
    }
    files[path] = b.takeBytes();
  }

  Uint8List _get(String path) =>
      files[path] ?? (throw StateError('no file in the mirror'));

  @override
  Future<Uint8List> read(String path) async => _get(path);

  @override
  Stream<List<int>> openRead(String path) => Stream.value(_get(path));

  @override
  Future<int> length(String path) async => _get(path).length;

  @override
  Future<bool> exists(String path) async => files.containsKey(path);

  @override
  Future<void> delete(String path) async => files.remove(path);

  @override
  Future<List<String>> list(String dir) async => [
    for (final k in files.keys)
      if (k.startsWith('$dir/')) k,
  ];
}

/// Chunk of a part read from the channel while copying to disk: big parts
/// (up to ~2 GB) are never held in memory.
const int mirrorChunk = 8 << 20;

/// Mirror in a folder (INDEX_SYNC_SPEC.md 12.3, SYNC-12.3-a).
final class DiskMirrorStore implements MirrorStore {
  DiskMirrorStore(this.fs, {this.source});

  final MirrorFileSystem fs;

  /// The storage channel, to read documents while copying (not needed to
  /// read the mirror back).
  final ChannelBackend? source;

  static final _safeName = RegExp(r'^[A-Za-z0-9._-]{1,100}$');

  /// Path of a copy of [e] (by its id and name only).
  static String pathFor(ChannelEntry e) {
    final text = e.text;
    if (text != null) {
      return text.startsWith(EnvelopeFormat.journalPrefix)
          ? 'journal/${e.id}.mnj'
          : 'meta/${e.id}.txt';
    }
    final part = parsePartFileName(e.fileName);
    if (part != null) return 'objects/${part.$1}/${part.$2}.mnm';
    final name = e.fileName ?? 'doc';
    return 'meta/${e.id}-${_safeName.hasMatch(name) && name != '.' && name != '..' ? name : 'doc'}';
  }

  @override
  Future<int> stamp() async => (await fs.list('meta')).length;

  @override
  Future<List<Object?>> copy(
    List<ChannelEntry> entries, {
    required Stream<List<int>> Function(ChannelEntry, Stream<List<int>>)
    checked,
  }) async {
    final out = <Object?>[];
    for (final e in entries) {
      final path = pathFor(e);
      final text = e.text;
      if (text != null) {
        await fs.write(path, Stream.value(utf8.encode(text)));
      } else {
        final src = source ?? (throw StateError('no source channel'));
        final size = await src.documentSize(e.id);
        try {
          await fs.write(path, checked(e, _readDocument(src, e.id, size)));
        } on DamagedPart {
          out.add(null);
          continue;
        }
        if (path.endsWith('.mnm')) {
          await fs.write(
            '$path.cap',
            Stream.value(utf8.encode(e.caption ?? '')),
          );
        }
      }
      out.add(path);
    }
    return out;
  }

  static Stream<List<int>> _readDocument(
    ChannelBackend src,
    int id,
    int size,
  ) async* {
    for (var at = 0; at < size; at += mirrorChunk) {
      final n = size - at < mirrorChunk ? size - at : mirrorChunk;
      yield await src.readRange(id, at, n);
    }
  }

  @override
  Future<void> putDates(String path, String text) =>
      fs.write(path, Stream.value(utf8.encode(text)));

  @override
  Future<void> putMap(List<PartFile> parts) async {
    for (final p in parts) {
      final name = parsePartFileName(p.fileName)!;
      final path = 'meta/map/${name.$1}/${name.$2}.mnm';
      await fs.write(path, Stream.value(p.bytes));
      await fs.write('$path.cap', Stream.value(utf8.encode(p.caption)));
    }
  }

  @override
  Future<List<Object>> remove(List<Object> locs) async {
    final failed = <Object>[];
    for (final l in locs) {
      final path = l as String;
      try {
        if (await fs.exists(path)) await fs.delete(path);
        if (path.endsWith('.mnm') && await fs.exists('$path.cap')) {
          await fs.delete('$path.cap');
        }
      } on Object {
        failed.add(l);
      }
    }
    return failed;
  }

  @override
  Future<List<(String, String, Future<Uint8List> Function())>>
  mapParts() async {
    final out = <(String, String, Future<Uint8List> Function())>[];
    final listed = await _list(const ['meta']);
    for (final p in listed) {
      final m = RegExp(r'^meta/map/([0-9a-f]{32})/(\d{1,6})\.mnm$')
          .firstMatch(p);
      if (m == null || !listed.contains('$p.cap')) continue;
      final caption = utf8.decode(
        await fs.read('$p.cap'),
        allowMalformed: true,
      );
      out.add(('${m[1]}.${m[2]}.mnm', caption, () => fs.read(p)));
    }
    return out;
  }

  String? _anchor;

  /// The files below [dirs]. A drive that went away may answer with an empty
  /// list instead of an error, so each is listed twice and a file seen before
  /// must still be there in between (SYNC-12.2-c); nothing in `meta/` is ever
  /// removed.
  Future<Set<String>> _list(List<String> dirs) async {
    final out = <String>{};
    for (final d in dirs) {
      final once = (await fs.list(d)).toSet();
      _anchor ??= once.where((p) => p.startsWith('meta/')).firstOrNull;
      if (_anchor case final a?) await fs.length(a);
      final again = await fs.list(d);
      if (again.length != once.length || !once.containsAll(again)) {
        throw StateError('the mirror folder changed while it was read');
      }
      out.addAll(once);
    }
    return out;
  }

  /// The copy at [path], one of the [listed] files; null if it is no copy.
  Future<MirrorCopy?> _read(String path, Set<String> listed) async {
    final j = RegExp(r'^journal/(\d{1,19})\.mnj$').firstMatch(path);
    if (j != null) {
      return MirrorCopy(
        loc: path,
        text: utf8.decode(await fs.read(path), allowMalformed: true),
        origMsg: int.tryParse(j[1]!),
      );
    }
    if (RegExp(r'^meta/dates/[0-9a-f]{32}\.txt$').hasMatch(path)) {
      return MirrorCopy(
        loc: path,
        text: utf8.decode(await fs.read(path), allowMalformed: true),
      );
    }
    final t = RegExp(r'^meta/(\d{1,19})\.txt$').firstMatch(path);
    if (t != null) {
      return MirrorCopy(
        loc: path,
        text: utf8.decode(await fs.read(path), allowMalformed: true),
        origMsg: int.tryParse(t[1]!),
      );
    }
    final o = RegExp(r'^objects/([0-9a-f]{32})/(\d{1,6})\.mnm$')
        .firstMatch(path);
    if (o != null) {
      final cap = listed.contains('$path.cap')
          ? utf8.decode(await fs.read('$path.cap'), allowMalformed: true)
          : null;
      return MirrorCopy(
        loc: path,
        fileName: '${o[1]}.${o[2]}.mnm',
        caption: cap, // empty: of a message whose caption is (SYNC-12.2-c)
      );
    }
    final d = RegExp(r'^meta/(\d{1,19})-([A-Za-z0-9._-]{1,100})$')
        .firstMatch(path);
    if (d != null) {
      return MirrorCopy(
        loc: path,
        fileName: d[2],
        origMsg: int.tryParse(d[1]!),
      );
    }
    return null;
  }

  @override
  Future<Uint8List> bytes(Object loc) => fs.read(loc as String);

  @override
  Future<int> length(Object loc) async {
    final path = loc as String;
    // SYNC-12.3-a: a part without its caption is no copy.
    if (path.endsWith('.mnm')) await fs.length('$path.cap');
    return fs.length(path);
  }

  @override
  Stream<List<int>> stream(Object loc) => fs.openRead(loc as String);

  @override
  Future<String?> caption(Object loc) async =>
      utf8.decode(await fs.read('$loc.cap'), allowMalformed: true);

  @override
  Future<List<MirrorCopy>> enumerate() async {
    final listed = await _list(const ['meta', 'journal', 'objects']);
    final out = <MirrorCopy>[];
    for (final dir in const ['meta/', 'journal/', 'objects/']) {
      final paths = [
        for (final p in listed)
          if (p.startsWith(dir) &&
              !p.startsWith('meta/map/') &&
              !p.endsWith('.cap'))
            p,
      ]..sort();
      for (final p in paths) {
        final c = await _read(p, listed);
        if (c != null) out.add(c);
      }
    }
    return out;
  }
}

// ======================================================= second account

/// Mirror in a channel of a second Telegram account (12.4): the main
/// account copies there with `send_copy` and posts map batches; reading
/// back (restore) goes through a backend of the mirror channel itself.
final class ChannelMirrorStore implements MirrorStore {
  ChannelMirrorStore({required this.mirror, this.source, this.mirrorChatId});

  /// The mirror channel (as the main account while copying, as the second
  /// account while restoring).
  final ChannelBackend mirror;

  /// The storage channel, for copying.
  final ChannelBackend? source;
  final int? mirrorChatId;

  @override
  Future<int> stamp() => mirror.topMessageId();

  @override
  Future<List<Object?>> copy(
    List<ChannelEntry> entries, {
    required Stream<List<int>> Function(ChannelEntry, Stream<List<int>>)
    checked,
  }) async {
    final src = source ?? (throw StateError('no source channel'));
    final ids = await src.copyMessages([
      for (final e in entries) e.id,
    ], mirrorChatId ?? (throw StateError('no mirror chat')));
    if (ids.length != entries.length) {
      throw const ChannelError(0, 'copy returned a different count');
    }
    return ids;
  }

  @override
  Future<void> putDates(String path, String text) => mirror.sendText(text);

  @override
  Future<void> putMap(List<PartFile> parts) async {
    for (final p in parts) {
      await mirror.sendDocument(p.fileName, p.bytes, caption: p.caption);
    }
  }

  @override
  Future<List<Object>> remove(List<Object> locs) async {
    final failed = <Object>[];
    final ids = locs.cast<int>();
    for (var i = 0; i < ids.length; i += StorageChannel.batch) {
      final end = i + StorageChannel.batch < ids.length
          ? i + StorageChannel.batch
          : ids.length;
      try {
        await mirror.deleteMessages(ids.sublist(i, end));
      } on ChannelException {
        // The main account may lack the right to delete (check 20 of
        // stage 1): the copies stay, which is the safe side.
        failed.addAll(ids.sublist(i, end));
      }
    }
    return failed;
  }

  @override
  Future<List<(String, String, Future<Uint8List> Function())>>
  mapParts() async => [
    await for (final e in readWholeChannel(mirror))
      if (e.caption != null && parsePartFileName(e.fileName) != null)
        (e.fileName!, e.caption!, () => mirror.downloadDocument(e.id)),
  ];

  @override
  Future<Uint8List> bytes(Object loc) => mirror.downloadDocument(loc as int);

  @override
  Future<int> length(Object loc) => mirror.documentSize(loc as int);

  /// From the server (SYNC-12.1-h): the local copy is dropped before, and
  /// after, or the cache would grow to the size of the mirror.
  @override
  Stream<List<int>> stream(Object loc) async* {
    final id = loc as int;
    await mirror.forgetLocalCopy(id);
    try {
      final size = await mirror.documentSize(id);
      for (var at = 0; at < size; at += mirrorChunk) {
        final n = size - at < mirrorChunk ? size - at : mirrorChunk;
        yield await mirror.readRange(id, at, n);
      }
    } finally {
      try {
        await mirror.forgetLocalCopy(id);
      } on ChannelException {
        // It takes room until the next read of it.
      }
    }
  }

  @override
  Future<String?> caption(Object loc) async =>
      (await mirror.getMessages([loc as int])).single?.caption;

  @override
  Future<List<MirrorCopy>> enumerate() async => [
    await for (final e in readWholeChannel(mirror))
      MirrorCopy(
        loc: e.id,
        text: e.text,
        fileName: e.fileName,
        caption: e.caption,
        date: e.date,
      ),
  ];
}
