import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';

import 'lab_checks.dart';

/// Memory of a container read whole (SYNC-4.5-d; stage 2, session 3c):
/// `parallel` containers of 32 MiB at once, as so many download slots do.
/// `parallel=0` writes the encrypted container first, in its own process:
/// building it would hide what reading takes. The bytes come from a file by
/// segments, as from TDLib; the nested files are not cut out (under 1 MiB
/// each). Without Telegram. Run by tools/lab/container_memory.sh.
final class ContainerMemoryCheck extends LabCheck {
  const ContainerMemoryCheck();
  @override
  String get id => 'mem';
  @override
  String get title => 'Память: контейнер 32 МиБ целиком (container_memory.sh)';

  @override
  Future<Map<String, Object?>> run(LabContext c) async {
    final crypto = CryptoPrimitives(c.sodium);
    final file = File(c.workPath('container.mnm'));
    final about = File(c.workPath('container.json'));
    // Any app on the phone may start this check: 4 is the most download slots.
    final parallel = c.intParam('parallel', 1).clamp(0, 4);
    // The writer closes a container at 32 MiB (SYNC-4.5-f); the limit of the
    // format, ObjectFormat.maxContainerSize, is four times that.
    const size = 32 << 20;
    if (parallel == 0) {
      final fk = crypto.randomKey();
      final enc = ObjectEncryptor(crypto);
      final header = enc.newHeader(
        fk: fk,
        type: ObjectType.container,
        padded: true,
      );
      final part = BytesBuilder(copy: false);
      await for (final piece in enc.encrypt(
        fk: fk,
        header: header,
        dataLength: size,
        data: Stream.value(c.sodium.randombytes.buf(size)),
      )) {
        part.add(piece.bytes);
      }
      final bytes = part.takeBytes();
      await file.writeAsBytes(bytes);
      await about.writeAsString(
        jsonEncode({
          'id': base64.encode(header.objectId),
          'fk': base64.encode(fk.extractBytes()),
          'hash': base64.encode(partHash(crypto, bytes)),
        }),
      );
      fk.dispose();
      return {'container_bytes': bytes.length, 'passed': true};
    }
    final a = (jsonDecode(await about.readAsString()) as Map)
        .cast<String, String>();
    Future<WholeContainer> read() async {
      final fk = crypto.secureCopy(base64.decode(a['fk']!));
      try {
        return await WholeContainer.read(
          crypto,
          source: _FilePart(file),
          containerObjectId: base64.decode(a['id']!),
          containerFk: fk,
          containerSize: size,
          partHash: base64.decode(a['hash']!),
        );
      } finally {
        fk.dispose();
      }
    }

    final sw = Stopwatch()..start();
    final (before, peak) = await _peakRss(
      () => Future.wait([for (var i = 0; i < parallel; i++) read()]),
    );
    return {
      'parallel': parallel,
      'before_mib': before >> 20,
      'peak_growth_mib': (peak - before) >> 20,
      'read_ms': sw.elapsedMilliseconds,
      'passed': true,
    };
  }
}

final class _FilePart implements PartSource {
  _FilePart(this.file);
  final File file;

  @override
  Future<int> partLength(int partIndex) => file.length();

  @override
  Future<Uint8List> read(int partIndex, int offset, int length) async {
    final out = Uint8List(length);
    final f = await file.open();
    try {
      for (var at = 0; at < length;) {
        final n = min(length - at, ObjectFormat.encryptedChunkSize);
        await f.setPosition(offset + at);
        out.setAll(at, await f.read(n));
        at += n;
      }
    } finally {
      await f.close();
    }
    return out;
  }
}

/// Memory of the process before [run] and at its highest, sampled every
/// 2 ms by another isolate (decryption blocks this one).
Future<(int, int)> _peakRss(Future<Object?> Function() run) async {
  final port = ReceivePort();
  final messages = port.asBroadcastStream();
  final ready = messages.first;
  await Isolate.spawn(_sampleRss, port.sendPort);
  final stop = await ready as SendPort;
  await run();
  final result = messages.first;
  stop.send(null);
  final r = await result as (int, int);
  port.close();
  return r;
}

Future<void> _sampleRss(SendPort out) async {
  final stop = ReceivePort();
  final first = ProcessInfo.currentRss;
  var top = first, going = true;
  stop.listen((_) => going = false);
  out.send(stop.sendPort);
  while (going) {
    top = max(top, ProcessInfo.currentRss);
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
  out.send((first, top));
  stop.close();
}
