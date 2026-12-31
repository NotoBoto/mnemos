import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

import 'lab_checks.dart';
import 'lab_session.dart';

/// Native side of the Lab on Android (LabBridge.kt, debug and profile builds).
const labChannel = MethodChannel('mnemos/lab');

/// Lab arguments given to the Android activity:
/// `am start ... --es lab_args "--lab-run=19 --lab-param=bg=close"`.
///
/// Any app on the phone can start the exported activity with this extra, so
/// it may only run checks that write nothing to Telegram (6, 17, 19s, mem) and
/// the background probe of check 19; everything else needs the Lab screen.
Future<List<String>> androidLabArgs() async {
  try {
    final s = await labChannel.invokeMethod<String>('intentArgs');
    if (s == null || s.isEmpty) return const [];
    return [
      for (final a in s.split(' '))
        if (!a.startsWith('--lab-run=') ||
            a.substring(10).split(',').every(intentRunAllowed.contains))
          a,
    ];
  } on MissingPluginException {
    return const [];
  }
}

/// Checks that do not touch Telegram: the only ones the Android intent may
/// start (see [androidLabArgs]).
const intentRunAllowed = {'6', '17', '19s', 'mem'};

/// Check 17: original photo bytes through MediaStore with
/// ACCESS_MEDIA_LOCATION + setRequireOriginal() and without it.
///
/// The photo is pushed by `tools/lab/c17.sh` (a JPEG with GPS made
/// on the PC); params: `name`, `sha256` of the file on the PC.
final class OriginalPhotoCheck extends LabCheck {
  const OriginalPhotoCheck();
  @override
  String get id => '17';
  @override
  String get title => 'Оригиналы фото на Android (GPS)';

  @override
  Future<Map<String, Object?>> run(LabContext c) async {
    final name = c.params['name'] ?? 'mnemos_gps_test.jpg';
    final expected = c.params['sha256'];
    Future<Map<String, Object?>> read(bool original) async {
      final r = await labChannel.invokeMapMethod<String, Object?>('readImage', {
        'name': name,
        'original': original,
      });
      return {...?r, 'matches_pc_file': r?['sha256'] == expected};
    }

    final withOriginal = await read(true);
    final plain = await read(false);
    final permission = withOriginal['location_permission'] == true;
    return {
      'location_permission': permission,
      'require_original': withOriginal,
      'without_require_original': plain,
      // With the permission the original must match byte for byte; without
      // it the plain read must have lost the GPS tags (bytes differ).
      'passed': permission
          ? withOriginal['matches_pc_file'] == true
          : plain['sha256'] != null && plain['matches_pc_file'] == false,
    };
  }
}

/// Check 19, app side: what TDLib does while the app is in the background.
///
/// `bg=connected`: the client stays connected. `bg=close`: the client is
/// closed ~[closeAfter] after the app is hidden and opened again on resume;
/// the time to ready and TDLib's traffic for the reconnect are printed as a
/// `MNEMOS_LAB c19 {json}` line (read by tools/battery/meas from logcat).
final class BackgroundProbe {
  BackgroundProbe(this.c, {required this.closeMode, this.closeAfter});

  final LabContext c;
  final bool closeMode;
  final Duration? closeAfter;
  AppLifecycleListener? _listener;
  Timer? _closeTimer;
  bool _closed = false;
  Future<void>? _closing;

  Duration get _delay => closeAfter ?? const Duration(minutes: 1);

  void start() {
    _emit({'event': 'start', 'mode': closeMode ? 'close' : 'connected'});
    _listener = AppLifecycleListener(onHide: _onHide, onShow: _onShow);
  }

  void _onHide() {
    if (!closeMode || _closed) return;
    _closeTimer?.cancel();
    // A one-shot delay while the process is alive anyway; this is the
    // behaviour under test (requirements 3.7), not a periodic poll.
    _closeTimer = Timer(_delay, () {
      _closing = c.session.close().then((_) {
        _closed = true;
        _emit({'event': 'closed', 'after_s': _delay.inSeconds});
      });
    });
  }

  Future<void> _onShow() async {
    _closeTimer?.cancel();
    // A close that is still running finishes first, then TDLib is reopened.
    await _closing;
    _closing = null;
    if (!_closed) return;
    final sw = Stopwatch()..start();
    c.session = await LabSession.open(
      c.paths,
      c.log,
      account: c.session.account,
    );
    await c.session.waitStep((s) => s == AuthStep.ready);
    final readyMs = sw.elapsedMilliseconds;
    _closed = false;
    // Let the reconnect finish its catch-up before counting traffic.
    await Future<void>.delayed(const Duration(seconds: 10));
    final stats = await c.session.call({
      '@type': 'getNetworkStatistics',
      'only_current': true,
    });
    var sent = 0;
    var received = 0;
    for (final e in (stats['entries'] as List).cast<TdObject>()) {
      sent += (e['sent_bytes'] as num).toInt();
      received += (e['received_bytes'] as num).toInt();
    }
    _emit({
      'event': 'reopened',
      'ready_ms': readyMs,
      'sent_bytes': sent,
      'received_bytes': received,
    });
  }

  void _emit(Map<String, Object?> data) {
    final line = 'MNEMOS_LAB c19 ${jsonEncode(data)}';
    c.log(line);
    debugPrint(line);
  }

  void dispose() {
    _closeTimer?.cancel();
    _listener?.dispose();
  }
}

/// Check 19, service part: `action=start|status|stop` for the `specialUse`
/// foreground service. Needs no Telegram.
final class KeepAliveCheck extends LabCheck {
  const KeepAliveCheck();
  @override
  String get id => '19s';
  @override
  String get title => 'Сервис specialUse (Всегда на связи)';

  @override
  Future<Map<String, Object?>> run(LabContext c) async {
    final action = switch (c.params['action']) {
      'start' => 'startKeepAlive',
      'stop' => 'stopKeepAlive',
      _ => 'keepAliveStatus',
    };
    final status = await keepAlive(action);
    final hours = (status['running_or_last_hours'] as num?)?.toDouble() ?? 0;
    return {
      ...status,
      'passed': action == 'keepAliveStatus'
          ? hours > 6 && status['timeouts'] == 0 && status['stopped'] != true
          : null,
    };
  }
}

/// Starts or stops the `specialUse` foreground service of "Always online"
/// (check 19: does it run longer than 6 h and never get onTimeout?).
Future<Map<String, Object?>> keepAlive(String action) async =>
    await labChannel.invokeMapMethod<String, Object?>(action) ?? const {};
