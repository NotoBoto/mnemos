import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';
import 'package:sodium/sodium_sumo.dart';

import 'lab_env.dart';
import 'lab_log.dart';
import 'lab_session.dart';
import 'lab_stream.dart';

/// Everything a check needs. [session] may be replaced by a check that
/// restarts TDLib (check 3).
final class LabContext {
  LabContext({
    LabSession? session,
    required this.log,
    required this.state,
    required this.paths,
    required this.sodium,
    this.params = const {},
  }) {
    if (session != null) this.session = session;
  }

  /// Not set when only checks without Telegram run (6, 17).
  late LabSession session;
  bool get hasSession => _hasSession;
  bool _hasSession = false;
  set online(bool v) => _hasSession = v;
  final LabLog log;
  final LabState state;
  final LabPaths paths;
  final SodiumSumo sodium;
  final Map<String, String> params;

  /// Set by check 5 so that the Lab screen can show the video.
  final ValueNotifier<Object?> video = ValueNotifier(null);

  int intParam(String name, int fallback) =>
      int.tryParse(params[name] ?? '') ?? fallback;

  String workPath(String name) =>
      '${paths.work.path}${Platform.pathSeparator}$name';

  /// Chat id of a Lab channel, created on first use. The user approved the
  /// channels "Mnemos Lab", "Mnemos Lab copy" and "Mnemos Lab long" on the
  /// test account (14.12.2026). The titles come from plan/STAGE_01.md; chat ids
  /// stay in the local Lab state, never in the repository.
  Future<int> channel(String key, String title) async {
    final saved = state.get<int>('chat.$key');
    if (saved != null) {
      await _openChat(saved);
      return saved;
    }
    session.requireWhitelisted();
    final chat = await session.call({
      '@type': 'createNewSupergroupChat',
      'title': title,
      'is_forum': false,
      'is_channel': true,
      'description': '',
      'location': null,
      'message_auto_delete_time': 0,
      'for_import': false,
    });
    final id = chat['id'] as int;
    await state.set('chat.$key', id);
    log('channel "$key" created');
    return id;
  }

  /// Opens a saved chat. A fresh TDLib database (a new device, or the same
  /// account on the phone) does not know the chat yet: then the main chat
  /// list is loaded until the chat turns up. A saved chat is never created
  /// again.
  Future<void> _openChat(int id) async {
    try {
      await session.call({'@type': 'getChat', 'chat_id': id});
      return;
    } on TdError catch (e) {
      if (e.code != 400) rethrow;
    }
    log('chat not in the local TDLib database yet, loading the chat list');
    for (var i = 0; i < 50; i++) {
      try {
        await session.call({
          '@type': 'loadChats',
          'chat_list': {'@type': 'chatListMain'},
          'limit': 100,
        });
      } on TdError catch (e) {
        if (e.code != 404) rethrow; // 404: the whole list is loaded
        break;
      }
      try {
        await session.call({'@type': 'getChat', 'chat_id': id});
        return;
      } on TdError catch (e) {
        if (e.code != 400) rethrow;
      }
    }
    await session.call({'@type': 'getChat', 'chat_id': id});
  }

  /// Writes [size] random bytes (libsodium randombytes) to [path] unless a
  /// file of that size is already there.
  Future<File> randomFile(String path, int size) async {
    final file = File(path);
    if (await file.exists() && await file.length() == size) return file;
    final out = await file.open(mode: FileMode.write);
    try {
      var left = size;
      while (left > 0) {
        final n = min(left, LabStream.chunkSize);
        await out.writeFrom(sodium.randombytes.buf(n));
        left -= n;
      }
    } finally {
      await out.close();
    }
    return file;
  }

  String hashHex(Uint8List data) =>
      _hex(sodium.crypto.genericHash(message: data, outLen: 32));
}

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

/// A check of stage 1. Returns numbers for `docs/spikes/RESULTS.md`.
abstract base class LabCheck {
  const LabCheck();
  String get id;
  String get title;
  Future<Map<String, Object?>> run(LabContext c);
}

double _mbps(int bytes, Duration d) =>
    d.inMicroseconds == 0 ? 0 : bytes / d.inMicroseconds; // MB/s (10^6)

double _round(double v) => (v * 100).roundToDouble() / 100;

/// Check 1: login survives a restart. Run it twice (two process starts).
final class LoginCheck extends LabCheck {
  const LoginCheck();
  @override
  String get id => '1';
  @override
  String get title => 'Вход и перезапуск';

  @override
  Future<Map<String, Object?>> run(LabContext c) async {
    c.session.requireWhitelisted();
    final runs = c.state.get<int>('c1.runs') ?? 0;
    await c.state.set('c1.runs', runs + 1);
    return {
      'platform': Platform.operatingSystem,
      'ready_ms': c.session.readyAfter?.inMilliseconds,
      'login_asked_this_run': c.session.askedForLogin,
      'process_starts_with_this_session': runs + 1,
      'premium': c.session.isPremium,
      'passed': !c.session.askedForLogin,
    };
  }
}

/// Check 2: channel, pin and editMessageMedia on the pinned message.
final class PinEditCheck extends LabCheck {
  const PinEditCheck();
  @override
  String get id => '2';
  @override
  String get title => 'Канал, закреп, замена вложения';

  @override
  Future<Map<String, Object?>> run(LabContext c) async {
    final s = c.session..requireWhitelisted();
    final chat = await c.channel('lab', 'Mnemos Lab');
    final a = await c.randomFile(c.workPath('c2-a.0.mnm'), 64 * 1024);
    final b = await c.randomFile(c.workPath('c2-b.0.mnm'), 96 * 1024);
    final sent = await s.sendAndConfirm(chat, LabSession.document(a.path));
    final id = sent['id'] as int;
    final before = _remoteUnique(sent);
    await s.call({
      '@type': 'pinChatMessage',
      'chat_id': chat,
      'message_id': id,
      'disable_notification': true,
      'only_for_self': false,
    });
    final sw = Stopwatch()..start();
    final contentChanged = s.messageEvents.firstWhere(
      (u) =>
          u['@type'] == 'updateMessageContent' &&
          u['chat_id'] == chat &&
          u['message_id'] == id,
    );
    await s.call({
      '@type': 'editMessageMedia',
      'chat_id': chat,
      'message_id': id,
      'reply_markup': null,
      'input_message_content': LabSession.document(b.path),
    });
    await contentChanged.timeout(const Duration(minutes: 5));
    final editMs = sw.elapsedMilliseconds;
    final after = await s.call({
      '@type': 'getMessage',
      'chat_id': chat,
      'message_id': id,
    });
    final pinned = await s.call({
      '@type': 'getChatPinnedMessage',
      'chat_id': chat,
    });
    final afterUnique = _remoteUnique(after);
    final result = {
      'message_id_same': after['id'] == id,
      'pinned_same': pinned['id'] == id,
      'attachment_replaced': afterUnique != null && afterUnique != before,
      'edit_ms': editMs,
    };
    return {
      ...result,
      'passed':
          result['message_id_same'] == true &&
          result['pinned_same'] == true &&
          result['attachment_replaced'] == true,
    };
  }
}

String? _remoteUnique(TdObject message) {
  final doc = (message['content'] as TdObject)['document'] as TdObject?;
  final file = doc?['document'] as TdObject?;
  return (file?['remote'] as TdObject?)?['unique_id'] as String?;
}

TdObject _file(TdObject message) =>
    ((message['content'] as TdObject)['document'] as TdObject)['document']
        as TdObject;

/// Plan: 2 097 000 000 bytes, just under the 2 GB limit.
const bigFileSize = 2097000000;

/// Check 3: ~2 GB document; network loss and TDLib restart during upload.
///
/// The PC cannot switch Wi-Fi off remotely without losing the session, so the
/// network loss is `setNetworkType(networkTypeNone)` for 20 s, and the second
/// interruption closes TDLib and opens it again.
final class BigUploadCheck extends LabCheck {
  const BigUploadCheck();
  @override
  String get id => '3';
  @override
  String get title => 'Документ ~2 ГБ, обрыв и докачка';

  @override
  Future<Map<String, Object?>> run(LabContext c) async {
    c.session.requireWhitelisted();
    final chat = await c.channel('lab', 'Mnemos Lab');
    final path = c.workPath('big2g.0.mnm');
    c.log('generating $bigFileSize random bytes');
    final big = await c.randomFile(path, bigFileSize);
    // Expected hash of segment 1000 for check 4.
    final raf = await big.open();
    await raf.setPosition(1000 * LabStream.chunkSize);
    final seg = await raf.read(LabStream.chunkSize);
    await raf.close();
    await c.state.set('c3.seg1000', c.hashHex(seg));

    final result = <String, Object?>{'size': bigFileSize};
    final temp = await c.session.call({
      '@type': 'sendMessage',
      'chat_id': chat,
      'input_message_content': LabSession.document(path),
    });
    final tempId = temp['id'] as int;
    var fileId = LabSession.documentFileId(temp)!;
    final total = Stopwatch()..start();
    var paused = Duration.zero;

    // Phase 1: upload to 25 %, measure speed from 5 % to 25 %.
    final at5 = await _waitFile(c.session, fileId, tempId, 0.05);
    final t5 = total.elapsed;
    final at25 = await _waitFile(c.session, fileId, tempId, 0.25);
    final t25 = total.elapsed;
    result['speed_mb_s_5_to_25'] = _round(_mbps(at25 - at5, t25 - t5));

    // Interruption 1: no network for 20 s.
    final pause = Stopwatch()..start();
    await c.session.call({
      '@type': 'setNetworkType',
      'type': {'@type': 'networkTypeNone'},
    });
    await Future<void>.delayed(const Duration(seconds: 20));
    final beforeNet = _uploaded(c.session.files[fileId]);
    final nextAfterNet = _nextFile(c.session, fileId, tempId);
    await c.session.call({
      '@type': 'setNetworkType',
      'type': {'@type': 'networkTypeWiFi'},
    });
    paused += pause.elapsed;
    final afterNet = await nextAfterNet;
    result['net_off_uploaded_before'] = beforeNet;
    result['net_off_first_after'] = afterNet;
    result['net_off_resumed'] = afterNet >= beforeNet * 0.9;
    c.log('network back: $beforeNet → $afterNet');

    // Interruption 2: close TDLib at 60 % and open it again.
    await _waitFile(c.session, fileId, tempId, 0.60);
    final beforeRestart = _uploaded(c.session.files[fileId]);
    final restart = Stopwatch()..start();
    await c.session.close();
    c.session = await LabSession.open(
      c.paths,
      c.log,
      account: c.session.account,
    );
    await c.session.waitStep((s) => s == AuthStep.ready);
    c.session.requireWhitelisted();
    // File ids are per TDLib instance: take it again from the pending message.
    final done = c.session.messageEvents
        .firstWhere(
          (u) =>
              (u['@type'] == 'updateMessageSendSucceeded' ||
                  u['@type'] == 'updateMessageSendFailed') &&
              u['old_message_id'] == tempId,
        )
        .timeout(const Duration(hours: 3));
    final pending = await c.session.call({
      '@type': 'getMessage',
      'chat_id': chat,
      'message_id': tempId,
    });
    fileId = LabSession.documentFileId(pending)!;
    final afterRestart = await _nextFile(c.session, fileId, tempId);
    paused += restart.elapsed;
    result['restart_uploaded_before'] = beforeRestart;
    result['restart_first_after'] = afterRestart;
    result['restart_resumed'] = afterRestart >= beforeRestart * 0.9;
    c.log('after restart: $beforeRestart → $afterRestart');

    final end = await done;
    if (end['@type'] == 'updateMessageSendFailed') {
      result['error'] = (end['error'] as TdObject)['message'];
      result['passed'] = false;
      return result;
    }
    final message = end['message'] as TdObject;
    await c.state.set('c3.message', message['id']);
    final active = total.elapsed - paused;
    result['total_s'] = total.elapsed.inSeconds;
    result['active_s'] = active.inSeconds;
    result['avg_speed_mb_s'] = _round(_mbps(bigFileSize, active));
    result['passed'] =
        result['net_off_resumed'] == true && result['restart_resumed'] == true;
    return result;
  }

  static int _uploaded(TdObject? f) => f == null
      ? 0
      : ((f['remote'] as TdObject)['uploaded_size'] as num).toInt();

  /// Fails as soon as TDLib reports the message as not sent.
  static Future<int> _failedSend(LabSession s, int tempId) => s.messageEvents
      .firstWhere(
        (u) =>
            u['@type'] == 'updateMessageSendFailed' &&
            u['old_message_id'] == tempId,
      )
      .then<int>(
        (u) => throw StateError(
          'send failed: ${(u['error'] as TdObject)['message']}',
        ),
      );

  static Future<int> _waitFile(
    LabSession s,
    int fileId,
    int tempId,
    double fraction,
  ) async {
    final target = (bigFileSize * fraction).round();
    final now = _uploaded(s.files[fileId]);
    if (now >= target) return now;
    final progress = s.fileUpdates
        .firstWhere((f) => f['id'] == fileId && _uploaded(f) >= target)
        .then(_uploaded);
    final value = await Future.any([progress, _failedSend(s, tempId)])
        .timeout(const Duration(minutes: 45));
    s.log('uploaded ${(fraction * 100).round()} %');
    return value;
  }

  /// First upload progress above zero reported from now on.
  static Future<int> _nextFile(LabSession s, int fileId, int tempId) =>
      Future.any([
        s.fileUpdates
            .firstWhere((f) => f['id'] == fileId && _uploaded(f) > 0)
            .then(_uploaded),
        _failedSend(s, tempId),
      ]).timeout(const Duration(minutes: 10));
}

/// Removes the local copy of a remote file from TDLib's cache, so that the
/// next read really goes to Telegram. For a file this process uploaded, the
/// local copy is the [source] itself: TDLib reads it instead of downloading,
/// so it is deleted first; TDLib notices that on the next access. Use
/// [inTdlibCache] after the download to be sure the bytes came from Telegram.
Future<void> dropLocal(LabSession s, int fileId, {File? source}) async {
  if (source != null && await source.exists()) await source.delete();
  await s.call({'@type': 'deleteFile', 'file_id': fileId});
}

/// Whether the local copy of the file lies in TDLib's own folder (downloaded),
/// not at the path of an uploaded source.
Future<bool> inTdlibCache(LabSession s, int fileId) async {
  final local =
      (await s.call({'@type': 'getFile', 'file_id': fileId}))['local']
          as TdObject;
  final path = (local['path'] as String).toLowerCase();
  return path.startsWith(s.paths.tdlib(s.account).path.toLowerCase());
}

/// Check 4: read one segment from the middle without the beginning.
final class PartialReadCheck extends LabCheck {
  const PartialReadCheck();
  @override
  String get id => '4';
  @override
  String get title => 'Чтение куска (сегмент №1000)';

  @override
  Future<Map<String, Object?>> run(LabContext c) async {
    final s = c.session..requireWhitelisted();
    final chat = await c.channel('lab', 'Mnemos Lab');
    final id = c.state.get<int>('c3.message');
    if (id == null) throw StateError('run check 3 first');
    final source = File(c.workPath('big2g.0.mnm'));
    final sourceBefore = await source.exists();
    // The segment hash of check 3 is in the state; the source goes so that
    // TDLib has to download (dropLocal).
    // getMessage before every download refreshes the file reference.
    final message = await s.call({
      '@type': 'getMessage',
      'chat_id': chat,
      'message_id': id,
    });
    final fileId = _file(message)['id'] as int;
    await dropLocal(s, fileId, source: source);
    final sourceAfterDelete = await source.exists();
    final probe = <Map<String, Object?>>[];
    for (final segment in [1000, 37, 1500, 1999]) {
      final offset = segment * LabStream.chunkSize;
      final limit = min(LabStream.chunkSize, bigFileSize - offset);
      if (limit <= 0) continue;
      final sw = Stopwatch()..start();
      await s.call({
        '@type': 'downloadFile',
        'file_id': fileId,
        'priority': 32,
        'offset': offset,
        'limit': limit,
        'synchronous': true,
      });
      final ms = sw.elapsedMilliseconds;
      final part = await s.call({
        '@type': 'readFilePart',
        'file_id': fileId,
        'offset': offset,
        'count': limit,
      });
      final data = base64Decode(part['data'] as String);
      final prefix = await s.call({
        '@type': 'getFileDownloadedPrefixSize',
        'file_id': fileId,
        'offset': 0,
      });
      probe.add({
        'segment': segment,
        'ms': ms,
        'bytes': data.length,
        // fileDownloadedPrefixSize.size (TDLib 1.8.x).
        'prefix_from_0': prefix['size'],
        if (segment == 1000)
          'hash_ok': c.hashHex(data) == c.state.get<String>('c3.seg1000'),
      });
    }
    final fromTelegram = await inTdlibCache(s, fileId);
    final file = await s.call({'@type': 'getFile', 'file_id': fileId});
    final downloaded = ((file['local'] as TdObject)['downloaded_size'] as num)
        .toInt();
    await dropLocal(s, fileId);
    final first = probe.first;
    return {
      'segments': probe,
      'downloaded_from_telegram': fromTelegram,
      'downloaded_total_bytes': downloaded,
      'source_exists_before_deleteFile': sourceBefore,
      'source_exists_after_deleteFile': sourceAfterDelete,
      'passed':
          fromTelegram &&
          first['hash_ok'] == true &&
          first['prefix_from_0'] == 0 &&
          downloaded < 64 * LabStream.chunkSize,
    };
  }
}

/// Check 6: crypto speed — 200 × 1 MiB STREAM segments and Argon2id
/// 128 MiB / 3.
final class CryptoSpeedCheck extends LabCheck {
  const CryptoSpeedCheck();
  @override
  String get id => '6';
  @override
  String get title => 'Скорость криптографии';

  @override
  Future<Map<String, Object?>> run(LabContext c) async {
    final sodium = c.sodium;
    final stream = LabStream(sodium, sodium.crypto.kdf.keygen());
    final header = stream.header(
      objectId: sodium.randombytes.buf(16),
      noncePrefix: sodium.randombytes.buf(16),
    );
    final plain = sodium.randombytes.buf(LabStream.chunkSize);
    final sw = Stopwatch()..start();
    Uint8List? last;
    for (var i = 0; i < 200; i++) {
      last = stream.encryptChunk(header, i, i == 199, plain);
    }
    final encMs = sw.elapsedMilliseconds;
    sw.reset();
    for (var i = 0; i < 200; i++) {
      stream.decryptChunk(header, 199, true, last!);
    }
    final decMs = sw.elapsedMilliseconds;
    final hashSw = Stopwatch()..start();
    for (var i = 0; i < 200; i++) {
      sodium.crypto.genericHash(message: plain, outLen: 32);
    }
    final hashMs = hashSw.elapsedMilliseconds;
    final argon = <int>[];
    for (var i = 0; i < 3; i++) {
      final a = Stopwatch()..start();
      sodium.crypto.pwhash
          .callRaw(
            outLen: 32,
            password: Int8List.fromList(utf8.encode('correct horse battery')),
            salt: sodium.randombytes.buf(sodium.crypto.pwhash.saltBytes),
            opsLimit: 3,
            memLimit: 128 * 1024 * 1024,
            alg: CryptoPwhashAlgorithm.argon2id13,
          )
          .dispose();
      argon.add(a.elapsedMilliseconds);
    }
    final encSpeed = 200 * LabStream.chunkSize / (encMs * 1000);
    return {
      'platform': Platform.operatingSystem,
      'encrypt_200_mib_ms': encMs,
      'encrypt_mb_s': _round(encSpeed),
      'decrypt_200_mib_ms': decMs,
      'blake2b_200_mib_ms': hashMs,
      'argon2id_128mib_ops3_ms': argon,
      'passed': argon.reduce(max) <= 2000,
    };
  }
}

/// Check 7: a batch of N files of 2–5 MB, one after another with pauses.
final class BatchCheck extends LabCheck {
  const BatchCheck();
  @override
  String get id => '7';
  @override
  String get title => 'Пачка фото (по умолчанию 100, count=500)';

  @override
  Future<Map<String, Object?>> run(LabContext c) async {
    final s = c.session..requireWhitelisted();
    final chat = await c.channel('lab', 'Mnemos Lab');
    final count = c.intParam('count', 100);
    final pauseMs = c.intParam('pause_ms', 1000);
    final rnd = Random.secure();
    final total = Stopwatch()..start();
    var bytes = 0;
    var sent = 0;
    final floodsBefore = s.floodWaits.length;
    final sendsBefore = s.sendTimes.length;
    String? stopped;
    try {
      for (var i = 0; i < count; i++) {
        final size = 2000000 + rnd.nextInt(3000001);
        final f = await c.randomFile(c.workPath('c7-$i.0.mnm'), size);
        await s.sendAndConfirm(chat, LabSession.document(f.path));
        await f.delete();
        bytes += size;
        sent++;
        if (sent % 25 == 0) c.log('batch: $sent / $count');
        await Future<void>.delayed(Duration(milliseconds: pauseMs));
      }
    } on FloodStop catch (e) {
      stopped = e.toString();
    }
    final floods = s.floodWaits.sublist(floodsBefore);
    return {
      'count': count,
      'sent': sent,
      'pause_ms': pauseMs,
      'total_s': total.elapsed.inSeconds,
      'avg_s_per_file': sent == 0
          ? null
          : _round(total.elapsed.inSeconds / sent),
      'mb': bytes ~/ 1000000,
      'avg_speed_mb_s': _round(_mbps(bytes, total.elapsed)),
      'flood_waits': floods.length,
      'flood_wait_seconds': [for (final f in floods) f.seconds],
      ...s.sendStats(sendsBefore),
      'stopped': ?stopped,
      'passed': stopped == null && sent == count,
    };
  }
}

/// Check 8: server-side copy of the 2 GB document into another channel.
final class CopyCheck extends LabCheck {
  const CopyCheck();
  @override
  String get id => '8';
  @override
  String get title => 'Копия 2 ГБ без перезагрузки';

  @override
  Future<Map<String, Object?>> run(LabContext c) async {
    final s = c.session..requireWhitelisted();
    final chat = await c.channel('lab', 'Mnemos Lab');
    final copyChat = await c.channel('copy', 'Mnemos Lab copy');
    final id = c.state.get<int>('c3.message');
    if (id == null) throw StateError('run check 3 first');
    final original = await s.call({
      '@type': 'getMessage',
      'chat_id': chat,
      'message_id': id,
    });
    final sw = Stopwatch()..start();
    final res = await s.call({
      '@type': 'forwardMessages',
      'chat_id': copyChat,
      'from_chat_id': chat,
      'message_ids': [id],
      'options': null,
      'send_copy': true,
      'remove_caption': true,
    });
    final temp = (res['messages'] as List).first as TdObject;
    final done = await s.messageEvents
        .firstWhere(
          (u) =>
              (u['@type'] == 'updateMessageSendSucceeded' ||
                  u['@type'] == 'updateMessageSendFailed') &&
              u['old_message_id'] == temp['id'],
        )
        .timeout(const Duration(minutes: 10));
    final ms = sw.elapsedMilliseconds;
    if (done['@type'] == 'updateMessageSendFailed') {
      return {'error': (done['error'] as TdObject)['message'], 'passed': false};
    }
    final copy = done['message'] as TdObject;
    await c.state.set('c8.message', copy['id']);
    final same = _remoteUnique(copy) == _remoteUnique(original);
    return {
      'copy_ms': ms,
      'same_file': same,
      'size': (_file(copy)['size'] as num).toInt(),
      'passed': same && ms < 30000,
    };
  }
}

/// Check 15: send a captioned document now, edit it 2–3 days later.
final class OldEditCheck extends LabCheck {
  const OldEditCheck();
  @override
  String get id => '15';
  @override
  String get title => 'Правка старого сообщения (send, затем edit)';

  @override
  Future<Map<String, Object?>> run(LabContext c) async {
    final s = c.session..requireWhitelisted();
    final chat = await c.channel('lab', 'Mnemos Lab');
    final sentAt = c.state.get<String>('c15.sent_at');
    if (sentAt == null || c.params['phase'] == 'send') {
      final f = await c.randomFile(c.workPath('c15-a.0.mnm'), 32 * 1024);
      final m = await s.sendAndConfirm(
        chat,
        LabSession.document(f.path, caption: 'mnms-cap-v1'),
      );
      await c.state.set('c15.message', m['id']);
      await c.state.set('c15.sent_at', DateTime.now().toIso8601String());
      return {'phase': 'sent', 'passed': null};
    }
    return editOld(c, chat, s);
  }

  static Future<Map<String, Object?>> editOld(
    LabContext c,
    int chat,
    LabSession s,
  ) async {
    final id = c.state.get<int>('c15.message')!;
    final age = DateTime.now().difference(
      DateTime.parse(c.state.get<String>('c15.sent_at')!),
    );
    final result = <String, Object?>{'age_hours': age.inHours};
    try {
      await s.call({
        '@type': 'editMessageCaption',
        'chat_id': chat,
        'message_id': id,
        'reply_markup': null,
        'caption': {'@type': 'formattedText', 'text': 'mnms-cap-v2'},
        'show_caption_above_media': false,
      });
      result['caption_edit'] = 'ok';
    } on TdError catch (e) {
      result['caption_edit'] = e.message;
    }
    final f = await c.randomFile(c.workPath('c15-b.0.mnm'), 48 * 1024);
    final changed = s.messageEvents.firstWhere(
      (u) => u['@type'] == 'updateMessageContent' && u['message_id'] == id,
    );
    try {
      await s.call({
        '@type': 'editMessageMedia',
        'chat_id': chat,
        'message_id': id,
        'reply_markup': null,
        'input_message_content': LabSession.document(
          f.path,
          caption: 'mnms-cap-v3',
        ),
      });
      await changed.timeout(const Duration(minutes: 5));
      result['media_edit'] = 'ok';
    } on Object catch (e) {
      result['media_edit'] = '$e';
    }
    await c.state.set('c15.result', result);
    result['passed'] =
        result['caption_edit'] == 'ok' && result['media_edit'] == 'ok';
    return result;
  }
}

/// Check 16: upload and download of 500 MB without Premium.
final class SpeedCheck extends LabCheck {
  const SpeedCheck();
  @override
  String get id => '16';
  @override
  String get title => 'Скорость 500 МБ туда и обратно';

  @override
  Future<Map<String, Object?>> run(LabContext c) async {
    final s = c.session..requireWhitelisted();
    final chat = await c.channel('lab', 'Mnemos Lab');
    const size = 500 * 1000 * 1000;
    final f = await c.randomFile(c.workPath('c16.0.mnm'), size);
    final up = Stopwatch()..start();
    final m = await s.sendAndConfirm(chat, LabSession.document(f.path));
    final upTime = up.elapsed;
    final fileId = _file(m)['id'] as int;
    await dropLocal(s, fileId, source: f);
    final fresh = await s.call({
      '@type': 'getMessage',
      'chat_id': chat,
      'message_id': m['id'],
    });
    final freshId = _file(fresh)['id'] as int;
    final down = Stopwatch()..start();
    await s.call({
      '@type': 'downloadFile',
      'file_id': freshId,
      'priority': 32,
      'offset': 0,
      'limit': 0,
      'synchronous': true,
    });
    final downTime = down.elapsed;
    final fromTelegram = await inTdlibCache(s, freshId);
    await dropLocal(s, freshId);
    final result = {
      'at': DateTime.now().toIso8601String(),
      'premium': s.isPremium,
      'upload_mb_s': _round(_mbps(size, upTime)),
      'download_mb_s': _round(_mbps(size, downTime)),
      'upload_s': upTime.inSeconds,
      'download_s': downTime.inSeconds,
      'downloaded_from_telegram': fromTelegram,
    };
    final history = [
      ...?c.state.get<List<dynamic>>('c16.runs'),
      if (fromTelegram) result,
    ];
    await c.state.set('c16.runs', history);
    await c.state.set('c16.last', result['at']);
    return {
      ...result,
      'runs_so_far': history.length,
      // A download faster than 1 s for 500 MB was read from a local copy.
      'passed': fromTelegram,
    };
  }
}
