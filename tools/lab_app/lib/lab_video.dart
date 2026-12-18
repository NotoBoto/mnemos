import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:sodium/sodium_sumo.dart';

import 'lab_checks.dart';
import 'lab_session.dart';
import 'lab_stream.dart';

/// Check 5: STREAM-encrypted video ~1 GB in Telegram, played through a local
/// HTTP server (127.0.0.1, Range) in media_kit; seek time is measured.
///
/// `phase=prepare` (Windows, needs ffmpeg): makes the video, encrypts and
/// uploads it. Without a phase: plays it (Windows or Android).
final class VideoCheck extends LabCheck {
  const VideoCheck();
  @override
  String get id => '5';
  @override
  String get title => 'STREAM-шифрование и перемотка видео';

  @override
  Future<Map<String, Object?>> run(LabContext c) async {
    c.session.requireWhitelisted();
    final chat = await c.channel('lab', 'Mnemos Lab');
    if (c.params['phase'] == 'prepare' ||
        c.state.get<int>('c5.message') == null) {
      if (!Platform.isWindows) throw StateError('prepare runs on the PC');
      return _prepare(c, chat);
    }
    return _play(c, chat);
  }

  Future<Map<String, Object?>> _prepare(LabContext c, int chat) async {
    final video = File(c.workPath('video.mp4'));
    if (!await video.exists()) {
      c.log('ffmpeg: making a 1080p test video (~1 GB)');
      final r = await Process.run('ffmpeg', [
        '-y', '-hide_banner', '-loglevel', 'error', //
        '-f', 'lavfi', '-i', 'testsrc2=size=1920x1080:rate=30',
        '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000',
        '-t', '600',
        '-c:v', 'libx264', '-preset', 'veryfast', '-b:v', '13M',
        '-maxrate', '13M', '-bufsize', '26M', '-g', '60',
        '-c:a', 'aac', '-b:a', '128k',
        '-movflags', '+faststart',
        video.path,
      ]);
      if (r.exitCode != 0) throw StateError('ffmpeg: ${r.stderr}');
    }
    final plainSize = await video.length();
    final fk = c.sodium.crypto.kdf.keygen();
    final stream = LabStream(c.sodium, fk);
    final enc = File(c.workPath('video.0.mnm'));
    final sw = Stopwatch()..start();
    final header = await stream.encryptFile(video, enc);
    final encMs = sw.elapsedMilliseconds;
    sw.reset();
    final m = await c.session.sendAndConfirm(
      chat,
      LabSession.document(enc.path),
    );
    final upMs = sw.elapsedMilliseconds;
    // The test key stays in the local Lab state, never in the repository.
    await c.state.set('c5.fk', base64Encode(fk.extractBytes()));
    await c.state.set('c5.header', base64Encode(header));
    await c.state.set('c5.size', plainSize);
    await c.state.set('c5.message', m['id']);
    await enc.delete();
    return {
      'phase': 'prepared',
      'plain_bytes': plainSize,
      'encrypt_ms': encMs,
      'encrypt_mb_s': (plainSize / (encMs * 1000)).toStringAsFixed(1),
      'upload_ms': upMs,
      'passed': null,
    };
  }

  Future<Map<String, Object?>> _play(LabContext c, int chat) async {
    final s = c.session;
    final message = await s.call({
      '@type': 'getMessage',
      'chat_id': chat,
      'message_id': c.state.get<int>('c5.message'),
    });
    final doc = (message['content'] as TdObject)['document'] as TdObject;
    final fileId = (doc['document'] as TdObject)['id'] as int;
    await dropLocal(s, fileId);
    final fk = SecureKey.fromList(
      c.sodium,
      base64Decode(c.state.get<String>('c5.fk')!),
    );
    final header = base64Decode(c.state.get<String>('c5.header')!);
    final source = _SegmentSource(
      s,
      fileId,
      LabStream(c.sodium, fk),
      header,
      c.state.get<int>('c5.size')!,
    );
    if (!source.stream.checkCommit(header)) {
      throw StateError('key_commit mismatch (CRYPTO-5.3-a)');
    }
    final server = await shelf_io.serve(
      source.handle,
      InternetAddress.loopbackIPv4,
      0,
    );
    final url = 'http://127.0.0.1:${server.port}/video.mp4';
    final player = Player();
    final errors = player.stream.error.listen((e) => c.log('player: $e'));
    // mpv gives up on a slow HTTP source after a few seconds by default.
    final native = player.platform;
    if (native is NativePlayer) {
      await native.setProperty('network-timeout', '60');
    }
    c.video.value = VideoController(player);
    final result = <String, Object?>{};
    try {
      await player.setVolume(0);
      final start = Stopwatch()..start();
      await player.open(Media(url));
      final duration = await player.stream.duration
          .firstWhere((d) => d > Duration.zero)
          .timeout(const Duration(minutes: 2));
      await _playing(player, Duration.zero);
      result['startup_ms'] = start.elapsedMilliseconds;
      final seeks = <Map<String, Object?>>[];
      for (final f in [0.5, 0.25, 0.75, 0.9, 0.1]) {
        final target = duration * f;
        final sw = Stopwatch()..start();
        await player.seek(target);
        await _playing(player, target);
        seeks.add({'at': f, 'ms': sw.elapsedMilliseconds});
        c.log('seek to ${(f * 100).round()} %: ${sw.elapsedMilliseconds} ms');
        await Future<void>.delayed(const Duration(seconds: 3));
      }
      final worst = seeks.map((e) => e['ms']! as int).reduce(max);
      result['seeks'] = seeks;
      result['worst_seek_ms'] = worst;
      result['served_bytes'] = source.servedBytes;
      result['segments_decrypted'] = source.decrypted;
      result['passed'] = worst <= 3000;
    } finally {
      c.video.value = null;
      await errors.cancel();
      await player.dispose();
      await server.close(force: true);
      await dropLocal(s, fileId);
    }
    return result;
  }

  /// Waits until playback runs past [target] (position moved after the seek).
  /// Positions far past the target are stale ones from before a backward
  /// seek: they are skipped, or the wait would compare against them forever.
  static Future<void> _playing(Player player, Duration target) async {
    final floor = target - const Duration(seconds: 1);
    final ceiling = target + const Duration(seconds: 10);
    Duration? first;
    await player.stream.position
        .firstWhere((p) {
          if (p < floor || p > ceiling) return false;
          if (first == null || p < first!) first = p;
          return p - first! >= const Duration(milliseconds: 300);
        })
        .timeout(const Duration(minutes: 1));
  }
}

/// Serves decrypted bytes of the uploaded object with HTTP Range, fetching
/// sealed segments from TDLib on demand (downloadFile with offset/limit).
final class _SegmentSource {
  _SegmentSource(
    this.session,
    this.fileId,
    this.stream,
    this.header,
    this.plainSize,
  ) : count = LabStream.chunkCount(plainSize);

  final LabSession session;
  final int fileId;
  final LabStream stream;
  final Uint8List header;
  final int plainSize;
  final int count;
  int servedBytes = 0;
  int decrypted = 0;
  final Map<int, Uint8List> _cache = {};
  Future<void> _lock = Future.value();

  /// Segments fetched by one synchronous download (the needed one included).
  static const readAhead = 2;

  /// Bumped by every HTTP request: after a seek the player opens a new
  /// request, and the bodies of older ones stop fetching segments.
  int _generation = 0;

  int _sealedLen(int i) {
    final plain = i == count - 1
        ? plainSize - i * LabStream.chunkSize
        : LabStream.chunkSize;
    return plain + LabStream.tagSize;
  }

  Future<Uint8List> segment(int i) {
    final cached = _cache[i];
    if (cached != null) return Future.value(cached);
    final next = _lock.then((_) => _fetch(i));
    _lock = next.then((_) {}, onError: (_) {});
    return next;
  }

  Future<Uint8List> _fetch(int i) async {
    final cached = _cache[i];
    if (cached != null) return cached;
    final sw = Stopwatch()..start();
    try {
      final plain = await _fetchSealed(i);
      session.log('segment $i: ${sw.elapsedMilliseconds} ms');
      return plain;
    } on Object catch (e) {
      session.log('segment $i failed after ${sw.elapsedMilliseconds} ms: $e');
      rethrow;
    }
  }

  Future<Uint8List> _fetchSealed(int i) async {
    final offset = LabStream.chunkOffset(i);
    final len = _sealedLen(i);
    final prefix = await session.call({
      '@type': 'getFileDownloadedPrefixSize',
      'file_id': fileId,
      'offset': offset,
    });
    if ((prefix['size'] as num) < len) {
      final last = min(count, i + readAhead) - 1;
      final limit = LabStream.chunkOffset(last) + _sealedLen(last) - offset;
      await session.call({
        '@type': 'downloadFile',
        'file_id': fileId,
        'priority': 32,
        'offset': offset,
        'limit': limit,
        'synchronous': true,
      });
    }
    final part = await session.call({
      '@type': 'readFilePart',
      'file_id': fileId,
      'offset': offset,
      'count': len,
    });
    final plain = stream.decryptChunk(
      header,
      i,
      i == count - 1,
      base64Decode(part['data'] as String),
    );
    decrypted++;
    if (_cache.length > 16) _cache.remove(_cache.keys.first);
    _cache[i] = plain;
    return plain;
  }

  Future<Response> handle(Request request) async {
    session.log(
      'http ${request.method} range ${request.headers['range'] ?? '-'}',
    );
    var start = 0;
    var end = plainSize - 1;
    final range = request.headers['range'];
    final m = range == null
        ? null
        : RegExp(r'bytes=(\d*)-(\d*)').firstMatch(range);
    if (m != null) {
      if (m.group(1)!.isNotEmpty) {
        start = int.parse(m.group(1)!);
        if (m.group(2)!.isNotEmpty) end = int.parse(m.group(2)!);
      } else if (m.group(2)!.isNotEmpty) {
        start = max(0, plainSize - int.parse(m.group(2)!));
      }
    }
    end = min(end, plainSize - 1);
    if (start > end) {
      return Response(416, headers: {'content-range': 'bytes */$plainSize'});
    }
    final headers = {
      'content-type': 'video/mp4',
      'accept-ranges': 'bytes',
      'content-length': '${end - start + 1}',
      if (m != null) 'content-range': 'bytes $start-$end/$plainSize',
    };
    if (request.method == 'HEAD') {
      return Response(m != null ? 206 : 200, headers: headers);
    }
    return Response(
      m != null ? 206 : 200,
      headers: headers,
      body: _body(start, end, ++_generation),
      context: {'shelf.io.buffer_output': false},
    );
  }

  Stream<List<int>> _body(int start, int end, int generation) async* {
    var pos = start;
    while (pos <= end && generation == _generation) {
      final i = pos ~/ LabStream.chunkSize;
      final plain = await segment(i);
      final base = i * LabStream.chunkSize;
      final to = min(plain.length, end - base + 1);
      final slice = Uint8List.sublistView(plain, pos - base, to);
      servedBytes += slice.length;
      yield slice;
      pos = base + to;
    }
  }
}
