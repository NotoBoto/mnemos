import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'lab_checks.dart';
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
