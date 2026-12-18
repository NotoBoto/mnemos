import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:mnemos_tdlib/mnemos_tdlib.dart';

import 'lab_checks.dart';
import 'lab_env.dart';
import 'lab_session.dart';

/// Check 14: 5 000 files of 0.1–1 MB over 2–4 days in gentle mode, each
/// followed by a journal record (a short text message, like an encrypted
/// operation). Resumes after a restart from the counter in the Lab state.
///
/// The same long run also does the delayed parts of other checks: the edit of
/// check 15 once its message is 48 h old, and up to three more runs of
/// check 16 at other times of day (every 8 h).
///
/// The "device after vacation" read from zero needs a fresh login and is done
/// after the upload (plan/STAGE_01.md, check 14).
final class LongCheck extends LabCheck {
  const LongCheck();
  @override
  String get id => '14';
  @override
  String get title => 'Долгий тест: 5000 мелких файлов';

  @override
  Future<Map<String, Object?>> run(LabContext c) async {
    final s = c.session..requireWhitelisted();
    final chat = await c.channel('long', 'Mnemos Lab long');
    final target = c.intParam('count', 5000);
    final interval = Duration(seconds: c.intParam('interval_s', 45));
    final rnd = Random.secure();
    // Files and journal records are counted separately, so that a failed
    // journal record is retried without sending the file again.
    var sent = c.state.get<int>('c14.sent') ?? 0;
    var journalPending = c.state.get<bool>('c14.journal_pending') ?? false;
    final started = DateTime.parse(
      c.state.get<String>('c14.started') ?? DateTime.now().toIso8601String(),
    );
    await c.state.set('c14.started', started.toIso8601String());
    // FLOOD_WAITs of earlier runs (before a restart) are kept.
    await c.state.set('c14.floods_before', c.state.get<Object>('c14.floods'));
    var hourStart = DateTime.now();
    var hourMessages = 0;
    var hourSends = s.sendTimes.length;
    var errorsInRow = 0;
    String? stopped;
    c.log('long run: $sent / $target sent, interval ${interval.inSeconds} s');
    while (sent < target || journalPending) {
      final cycle = Stopwatch()..start();
      try {
        if (!journalPending) {
          final size = 100000 + rnd.nextInt(900001);
          final f = await c.randomFile(c.workPath('c14.0.mnm'), size);
          await s.sendAndConfirm(
            chat,
            LabSession.document(
              f.path,
              caption: base64Encode(c.sodium.randombytes.buf(72)),
            ),
          );
          await f.delete();
          sent++;
          hourMessages++;
          journalPending = true;
          await c.state.set('c14.sent', sent);
          await c.state.set('c14.journal_pending', true);
        }
        // Journal record: an envelope-sized text (INDEX_SYNC_SPEC.md §4).
        await s.sendAndConfirm(chat, {
          '@type': 'inputMessageText',
          'text': {
            '@type': 'formattedText',
            'text': base64Encode(c.sodium.randombytes.buf(180)),
          },
          'link_preview_options': null,
          'clear_draft': false,
        });
        hourMessages++;
        journalPending = false;
        await c.state.set('c14.journal_pending', false);
        errorsInRow = 0;
      } on FloodStop catch (e) {
        stopped = '$e';
        break;
      } on NotWhitelisted catch (e) {
        stopped = '$e';
        break;
      } on Object catch (e) {
        errorsInRow++;
        c.log('long run: error $errorsInRow in a row: $e');
        if (errorsInRow >= 10) {
          stopped = '10 errors in a row, last: $e';
          break;
        }
        await Future<void>.delayed(const Duration(minutes: 5));
        continue;
      }
      if (DateTime.now().difference(hourStart) >= const Duration(hours: 1)) {
        await _hourly(c, s, hourMessages, hourSends);
        hourStart = DateTime.now();
        hourMessages = 0;
        hourSends = s.sendTimes.length;
      }
      try {
        await _delayedChecks(c);
      } on Object catch (e) {
        c.log('long run: delayed check failed: $e');
      }
      final left = interval - cycle.elapsed;
      if (left > Duration.zero) await Future<void>.delayed(left);
    }
    // The edit of check 15 (48 h after its message) and the last repeats of
    // check 16 may fall after the last file: wait for them.
    // At most a day: a check 16 that keeps failing must not hold the run.
    final waitUntil = DateTime.now().add(const Duration(hours: 24));
    while (stopped == null &&
        _delayedPending(c) &&
        DateTime.now().isBefore(waitUntil)) {
      try {
        await _delayedChecks(c);
      } on Object catch (e) {
        c.log('long run: delayed check failed: $e');
      }
      if (!_delayedPending(c)) break;
      await Future<void>.delayed(const Duration(minutes: 10));
    }
    await _hourly(c, s, hourMessages, hourSends);
    final floods = [...?c.state.get<List<dynamic>>('c14.floods')];
    final result = {
      'sent_files': sent,
      'hours': DateTime.now().difference(started).inMinutes / 60,
      'flood_waits': floods.length,
      'max_flood_wait_s': floods.isEmpty
          ? 0
          : floods.map((f) => (f as Map)['s'] as int).reduce(max),
      'tdlib_db_bytes': await _dbSize(c),
      'stopped': ?stopped,
      'passed': stopped == null ? null : false,
    };
    await c.state.set('c14.done', result);
    return result;
  }

  static Future<void> _hourly(
    LabContext c,
    LabSession s,
    int messages,
    int sendsFrom,
  ) async {
    final hours = [...?c.state.get<List<dynamic>>('c14.hours')];
    hours.add({
      'at': DateTime.now().toIso8601String(),
      'messages': messages,
      ...s.sendStats(sendsFrom),
      'db_bytes': await _dbSize(c),
    });
    await c.state.set('c14.hours', hours);
    final floods = [
      for (final f in s.floodWaits)
        {'at': f.at.toIso8601String(), 's': f.seconds, 'req': f.request},
    ];
    await c.state.set('c14.floods', [
      ...?c.state.get<List<dynamic>>('c14.floods_before'),
      ...floods,
    ]);
  }

  /// TDLib database files only (`db.sqlite`, `td.binlog`), not cached files.
  static Future<int> _dbSize(LabContext c) async {
    var total = 0;
    await for (final e in c.paths.tdlib(c.session.account).list()) {
      if (e is File) total += await e.length();
    }
    return total;
  }

  static bool _delayedPending(LabContext c) {
    final c15 =
        c.state.get<String>('c15.sent_at') != null &&
        c.state.get<Object>('c15.result') == null;
    final c16 =
        c.state.get<String>('c16.last') != null &&
        (c.state.get<List<dynamic>>('c16.runs')?.length ?? 0) < 4;
    return c15 || c16;
  }

  static Future<void> _delayedChecks(LabContext c) async {
    final c15 = c.state.get<String>('c15.sent_at');
    if (c15 != null &&
        c.state.get<Object>('c15.result') == null &&
        DateTime.now().difference(DateTime.parse(c15)) >=
            const Duration(hours: 48)) {
      c.log('long run: check 15 edit');
      final chat = await c.channel('lab', 'Mnemos Lab');
      final r = await OldEditCheck.editOld(c, chat, c.session);
      c.log('check 15: $r');
    }
    final last = c.state.get<String>('c16.last');
    final runs = c.state.get<List<dynamic>>('c16.runs')?.length ?? 0;
    if (last != null &&
        runs < 4 &&
        DateTime.now().difference(DateTime.parse(last)) >=
            const Duration(hours: 8)) {
      c.log('long run: check 16 repeat');
      try {
        final r = await const SpeedCheck().run(c);
        c.log('check 16: $r');
      } on Object catch (e) {
        c.log('check 16 failed: $e');
        await c.state.set('c16.last', DateTime.now().toIso8601String());
      }
    }
  }
}

/// Check 14, second part: "device after vacation". A fresh TDLib database
/// (run under a new account name, e.g. `prod-test2-r`, so that the folder of
/// the upload stays untouched) logs in and reads the whole long-run channel
/// from zero the way the core does: `getChatHistory` pages of 100 from the
/// newest message down (plan/STAGE_01.md, check 14).
///
/// `--lab-param=from=<account>` names the account whose Lab state knows the
/// channel; nothing is sent or changed in Telegram.
final class ReadFromZeroCheck extends LabCheck {
  const ReadFromZeroCheck();
  @override
  String get id => '14r';
  @override
  String get title => 'Проверка 14: дочитывание канала с нуля';

  @override
  Future<Map<String, Object?>> run(LabContext c) async {
    final s = c.session..requireWhitelisted();
    // Which whitelisted production account must be logged in (1-based, in
    // the order of test_accounts.json). Another one is logged out at once,
    // before anything is read.
    // allowedUsers is a set literal (a LinkedHashSet): file order is kept.
    final ids = LabConfig.allowedUsers.toList();
    final n = ids.indexOf(s.userId!) + 1;
    c.log('logged in: production test account #$n');
    final want = c.intParam('user_n', 0);
    if (want != 0 && want != n) {
      await s.client.send({'@type': 'logOut'});
      throw StateError('account #$n is not #$want: logged out');
    }
    final from = c.params['from'];
    if (from == null || from == s.account) {
      throw StateError('give --lab-param=from=<account of the upload>');
    }
    if (c.state.get<int>('chat.long') == null) {
      final source = await LabState.load(c.paths, from);
      final id = source.get<int>('chat.long');
      if (id == null) throw StateError('no long-run channel in state of $from');
      await c.state.set('chat.long', id);
    }
    final opening = Stopwatch()..start();
    await _findChat(c, s, c.state.get<int>('chat.long')!);
    final chat = await c.channel('long', 'Mnemos Lab long');
    final openMs = opening.elapsedMilliseconds;
    final net0 = await _netBytes(s);
    final floodsBefore = s.floodWaits.length;
    final total = Stopwatch()..start();
    var fromId = 0;
    var messages = 0;
    var documents = 0;
    var texts = 0;
    var pages = 0;
    var emptyInRow = 0;
    var slowestPageMs = 0;
    String? stopped;
    while (true) {
      final page = Stopwatch()..start();
      final TdObject r;
      try {
        r = await s.call({
          '@type': 'getChatHistory',
          'chat_id': chat,
          'from_message_id': fromId,
          'offset': 0,
          'limit': 100,
          'only_local': false,
        });
      } on FloodStop catch (e) {
        stopped = '$e';
        break;
      }
      pages++;
      slowestPageMs = max(slowestPageMs, page.elapsedMilliseconds);
      final list = (r['messages'] as List<dynamic>? ?? const [])
          .cast<Map<String, dynamic>>();
      if (list.isEmpty) {
        // TDLib may answer an empty page once before the server reply.
        if (++emptyInRow >= 3) break;
        continue;
      }
      emptyInRow = 0;
      for (final m in list) {
        messages++;
        switch ((m['content'] as Map)['@type']) {
          case 'messageDocument':
            documents++;
          case 'messageText':
            texts++;
        }
      }
      // With offset 0 the page holds messages older than from_message_id,
      // without it: no message is counted twice.
      fromId = list.last['id'] as int;
      if (pages % 10 == 0) {
        c.log('read from zero: $messages messages, ${total.elapsed}');
      }
    }
    final seconds = total.elapsedMilliseconds / 1000;
    final net1 = await _netBytes(s);
    final floods = s.floodWaits.skip(floodsBefore).toList();
    final result = {
      'account_dir': 'fresh',
      'open_channel_ms': openMs,
      'seconds': seconds,
      'pages': pages,
      'messages': messages,
      'documents': documents,
      'texts': texts,
      'messages_per_s': seconds == 0 ? null : messages / seconds,
      'slowest_page_ms': slowestPageMs,
      'flood_waits': floods.length,
      'flood_wait_s': [for (final f in floods) f.seconds],
      'tdlib_db_bytes': await LongCheck._dbSize(c),
      if (net0 != null && net1 != null) ...{
        'net_received_bytes': net1.$1 - net0.$1,
        'net_sent_bytes': net1.$2 - net0.$2,
        'net_session_received_bytes': net1.$1,
        'net_session_sent_bytes': net1.$2,
      },
      'stopped': ?stopped,
    };
    await c.state.set('c14r.done', result);
    return result;
  }

  /// A fresh database knows only the chats it has loaded. The main list may
  /// not hold the channel (archived, or the list was loaded by an earlier
  /// run): load the archive too and ask the server by title.
  static Future<void> _findChat(LabContext c, LabSession s, int id) async {
    Future<bool> known() async {
      try {
        await s.call({'@type': 'getChat', 'chat_id': id});
        return true;
      } on TdError {
        return false;
      }
    }

    if (await known()) return;
    for (final list in ['chatListMain', 'chatListArchive']) {
      for (var i = 0; i < 50; i++) {
        try {
          await s.call({
            '@type': 'loadChats',
            'chat_list': {'@type': list},
            'limit': 100,
          });
        } on TdError {
          break;
        }
        if (await known()) return;
      }
    }
    final found = await s.call({
      '@type': 'searchChatsOnServer',
      'query': 'Mnemos Lab long',
      'limit': 20,
    });
    c.log('read from zero: server search found ${found['total_count']}');
    if (await known()) return;
    final r = await s.call({'@type': 'getChats', 'limit': 1000});
    c.log('read from zero: ${(r['chat_ids'] as List).length} chats known');
  }

  /// Bytes received and sent by this TDLib session, all networks.
  static Future<(int, int)?> _netBytes(LabSession s) async {
    try {
      final r = await s.call({
        '@type': 'getNetworkStatistics',
        'only_current': true,
      });
      var rx = 0;
      var tx = 0;
      for (final e
          in (r['entries'] as List<dynamic>).cast<Map<String, dynamic>>()) {
        rx += (e['received_bytes'] as num).toInt();
        tx += (e['sent_bytes'] as num).toInt();
      }
      return (rx, tx);
    } on Object {
      return null;
    }
  }
}
