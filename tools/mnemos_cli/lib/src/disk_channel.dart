import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';

/// [InMemoryChannelBackend] kept in a folder: the demonstration channel
/// without network (docs/ARCHITECTURE.md, section 8). Two "devices" with
/// different `--data` folders see the same channel, one run at a time.
///
/// `channel.json` holds messages, pins and the clock; `docs/<id>.bin` the
/// documents. Everything is rewritten after each change: a demo, not a
/// store for large data.
final class DiskChannelBackend extends InMemoryChannelBackend {
  DiskChannelBackend._(this.dir) : super(random: null);

  final Directory dir;
  var _loading = false;

  File get _index => File('${dir.path}${Platform.pathSeparator}channel.json');
  File _doc(int id) => File(
    '${dir.path}${Platform.pathSeparator}docs${Platform.pathSeparator}$id.bin',
  );

  /// Opens (or creates) the channel in [dir].
  static DiskChannelBackend open(Directory dir) {
    final c = DiskChannelBackend._(dir);
    if (c._index.existsSync()) c._load();
    // The server clock is never behind the wall clock: dates of new
    // messages are real, as in Telegram (SYNC-5.7-b compares them with the
    // device clock, for example for the container registration limit,
    // SYNC-4.5-h).
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (c.clock < now) c.clock = now;
    return c;
  }

  void _load() {
    _loading = true;
    final j = jsonDecode(_index.readAsStringSync()) as Map<String, dynamic>;
    clock = j['clock'] as int;
    lastId = j['last_id'] as int;
    for (final m in (j['messages'] as List).cast<Map<String, dynamic>>()) {
      final id = m['id'] as int;
      messages.add(
        ChannelMessage(
          id: id,
          date: m['date'] as int,
          text: m['text'] as String?,
          fileName: m['file'] as String?,
          caption: m['caption'] as String?,
        ),
      );
      if (m['file'] != null) documents[id] = _doc(id).readAsBytesSync();
    }
    pinned.addAll((j['pinned'] as List).cast<int>());
    _loading = false;
  }

  void _save() {
    if (_loading) return;
    Directory('${dir.path}${Platform.pathSeparator}docs')
        .createSync(recursive: true);
    for (final MapEntry(:key, :value) in documents.entries) {
      final f = _doc(key);
      if (!f.existsSync() || f.lengthSync() != value.length) {
        f.writeAsBytesSync(value, flush: true);
      }
    }
    final tmp = File('${_index.path}.tmp');
    tmp.writeAsStringSync(
      jsonEncode({
        'clock': clock,
        'last_id': lastId,
        'pinned': pinned.toList()..sort(),
        'messages': [
          for (final m in messages)
            {
              'id': m.id,
              'date': m.date,
              'text': ?m.text,
              'file': ?m.fileName,
              'caption': ?m.caption,
            },
        ],
      }),
      flush: true,
    );
    tmp.renameSync(_index.path);
  }

  @override
  int post(
    String? text, {
    int advance = 1,
    String? fileName,
    String? caption,
    Uint8List? bytes,
    bool? service,
  }) {
    final id = super.post(
      text,
      advance: advance,
      fileName: fileName,
      caption: caption,
      bytes: bytes,
      service: service,
    );
    _save();
    return id;
  }

  @override
  void deleteExternally(int id) {
    super.deleteExternally(id);
    final f = _doc(id);
    if (f.existsSync()) f.deleteSync();
    _save();
  }

  @override
  Future<void> editCaption(int msgId, String caption) async {
    await super.editCaption(msgId, caption);
    _save();
  }

  @override
  Future<void> setPinned(int msgId, {required bool pinned}) async {
    await super.setPinned(msgId, pinned: pinned);
    _save();
  }

  @override
  Future<void> replaceDocument(
    int msgId,
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) async {
    await super.replaceDocument(msgId, fileName, bytes, caption: caption);
    _doc(msgId).writeAsBytesSync(bytes, flush: true);
    _save();
  }
}
