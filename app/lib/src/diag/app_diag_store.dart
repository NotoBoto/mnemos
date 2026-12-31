// The file of the app's diagnostic log (docs/ARCHITECTURE.md, section 6;
// requirements 8.6): sealed records, each after its 4-byte big-endian
// length. The records are kept in memory too, so that a write reads
// nothing; old ones leave the file in batches, not at every write.

import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';

final class AppDiagStore implements DiagStore {
  /// The folder of [file] is not made here: a log still open must not bring
  /// back a profile's folder that the wipe deleted. [maxFileBytes]: the file is rewritten without its dropped records
  /// once it is larger than this.
  AppDiagStore(this.file, {required this.maxFileBytes});

  final File file;
  int maxFileBytes;

  /// A record of the log is one event; anything longer is damage.
  static const int maxRecordBytes = 256 * 1024;

  List<Uint8List>? _records;
  int _fileBytes = 0;

  List<Uint8List> _load() {
    final known = _records;
    if (known != null) return known;
    final out = <Uint8List>[];
    var good = 0;
    if (file.existsSync()) {
      final b = file.readAsBytesSync();
      while (good + 4 <= b.length) {
        final n = ByteData.sublistView(b, good, good + 4).getUint32(0);
        // A torn or damaged tail: dropped with everything after it.
        if (n > maxRecordBytes || good + 4 + n > b.length) break;
        out.add(Uint8List.sublistView(b, good + 4, good + 4 + n));
        good += 4 + n;
      }
      if (good != b.length) {
        // Cut off, so that new records are not written after the damage.
        final raf = file.openSync(mode: FileMode.append);
        try {
          raf.truncateSync(good);
        } finally {
          raf.closeSync();
        }
      }
    }
    _fileBytes = good;
    return _records = out;
  }

  @override
  List<Uint8List> read() => UnmodifiableListView(_load());

  static Uint8List _frame(Uint8List r) {
    final out = Uint8List(4 + r.length);
    ByteData.sublistView(out).setUint32(0, r.length);
    out.setRange(4, out.length, r);
    return out;
  }

  @override
  void append(Uint8List record) {
    final records = _load();
    final framed = _frame(record);
    file.writeAsBytesSync(framed, mode: FileMode.append, flush: true);
    records.add(record);
    _fileBytes += framed.length;
  }

  @override
  void dropOldest(int count) {
    final records = _load();
    records.removeRange(0, count.clamp(0, records.length));
    if (_fileBytes > maxFileBytes) compact();
  }

  /// Rewrites the file with the records that are left: a new file, then
  /// moved over the old one, so a cut leaves one of the two whole.
  void compact() {
    final records = _load();
    final b = BytesBuilder(copy: false);
    for (final r in records) {
      b.add(_frame(r));
    }
    final bytes = b.takeBytes();
    final tmp = File('${file.path}.tmp');
    tmp.writeAsBytesSync(bytes, flush: true);
    tmp.renameSync(file.path);
    _fileBytes = bytes.length;
  }
}

/// A log over [store] within the setting «Размер журнала ошибок»
/// ([limitKib]); wipes [key].
DiagLog openDiagLog(
  CryptoPrimitives crypto,
  Uint8List key,
  AppDiagStore store,
  int limitKib,
  int Function() nowMs,
) {
  try {
    final log = DiagLog(
      crypto: crypto,
      key: crypto.secureCopy(key),
      store: store,
      nowMs: nowMs,
    );
    setDiagLimit(log, limitKib);
    return log;
  } finally {
    key.fillRange(0, key.length, 0);
  }
}

/// Applies the setting «Размер журнала ошибок» to [log].
void setDiagLimit(DiagLog log, int kib) {
  // A quarter of the file is room for records already dropped
  // (AppDiagStore.compact), so the file stays within the setting.
  log.limitBytes = kib * 1024 * 3 ~/ 4;
  if (log.store case final AppDiagStore s) s.maxFileBytes = kib * 1024;
}
