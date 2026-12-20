/// Transfer scheduling of one profile (docs/ARCHITECTURE.md, section 4):
/// priorities, a parallelism ceiling, the gentle mode, one `FLOOD_WAIT`
/// pause for the whole account and the network type given from outside.
///
/// No timers of its own: waits happen only inside an active task (a flood
/// pause, a retry after a broken connection), through the injected
/// [TransferScheduler.sleep] (INVARIANTS.md #32).
library;

import 'dart:async';
import 'dart:collection';

import '../backend/channel_errors.dart';

/// Interactive (a user action) > backup > maintenance.
enum TransferPriority { interactive, backup, maintenance }

/// The network the device is on, as the host reports it.
enum NetworkType { unknown, wifi, mobile }

final class TransferPolicy {
  const TransferPolicy({
    this.maxParallel = 2,
    this.gentle = false,
    this.gentlePause = const Duration(seconds: 1),
    this.backupWifiOnly = true,
    this.maintenanceWifiOnly = true,
    this.networkRetries = 5,
    this.retryBase = const Duration(seconds: 2),
    this.uploadBytesPerSecond = 0,
    this.downloadBytesPerSecond = 0,
  });

  /// The safe ceiling of parallel transfers whatever the setting says
  /// (MNEMOS_REQUIREMENTS.md 3.9: 2 by default, at most 4).
  static const maxParallelCeiling = 4;

  /// Parallel transfers of the profile (setting), 1..[maxParallelCeiling].
  final int maxParallel;

  /// Gentle mode (stage 1): one transfer and a pause between requests.
  final bool gentle;
  final Duration gentlePause;

  /// Backup and maintenance only on Wi-Fi (defaults, requirement 3.7);
  /// interactive transfers and «Синхронизировать сейчас» ignore this.
  final bool backupWifiOnly;
  final bool maintenanceWifiOnly;

  /// Repeats of one request after [NetworkError], with growing pauses
  /// starting at [retryBase].
  final int networkRetries;
  final Duration retryBase;

  /// Speed limits of the whole profile (settings «Лимит скорости»), bytes
  /// per second; 0 = none.
  final int uploadBytesPerSecond;
  final int downloadBytesPerSecond;

  int get parallel =>
      gentle ? 1 : maxParallel.clamp(1, maxParallelCeiling).toInt();
}

final class _Waiter {
  _Waiter(this.priority, this.seq);
  final TransferPriority priority;
  final int seq;
  final Completer<void> ready = Completer();
}

final class TransferScheduler {
  TransferScheduler({
    this.policy = const TransferPolicy(),
    Future<void> Function(Duration)? sleep,
    int Function()? nowMs,
  }) : sleep = sleep ?? Future<void>.delayed,
       nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  TransferPolicy policy;
  final Future<void> Function(Duration) sleep;
  final int Function() nowMs;

  NetworkType _network = NetworkType.unknown;
  int _running = 0;
  int _seq = 0;
  final SplayTreeSet<_Waiter> _waiting = SplayTreeSet((a, b) {
    final p = a.priority.index.compareTo(b.priority.index);
    return p != 0 ? p : a.seq.compareTo(b.seq);
  });

  /// End of the account-wide flood pause (ms), 0 when none.
  int _floodUntilMs = 0;

  /// The wait (s) of the answer that set [_floodUntilMs].
  int _floodSeconds = 0;

  /// The longest pause a 429 without a number gets (SYNC-13-f).
  static const maxUnknownFloodSeconds = 300;

  /// A stored wait above a year is damaged data, not a pause (SYNC-13-f).
  static const maxStoredFloodSeconds = 366 * 86400;

  /// Flood waits seen (for the log and tests).
  int floodWaits = 0;

  /// Called right after a flood answer moved the end of the pause, before
  /// waiting: the profile stores [floodToMap] locally (SYNC-13-f).
  void Function()? onFlood;

  /// What is left of the flood pause (ms), 0 when none. Never more than
  /// the wait itself: a clock set back moves the end to now + the wait,
  /// and the new end is reported ([onFlood]) so it is stored (SYNC-13-f).
  int get floodRemainingMs => _floodLeftMs();

  int _floodLeftMs() {
    final now = nowMs();
    final left = _floodUntilMs - now;
    if (left <= 0) return 0;
    final cap = _floodSeconds * 1000;
    if (left > cap) {
      _floodUntilMs = now + cap;
      onFlood?.call();
      return cap;
    }
    return left;
  }

  /// The local record of the pause (`sync_state`, SYNC-13-f): never in the
  /// channel.
  Map<String, Object?> floodToMap() => {'u': _floodUntilMs, 'n': _floodSeconds};

  /// Restores [floodToMap] when a profile opens (SYNC-13-f). What is left
  /// is never more than the wait itself: a clock set back does not make
  /// the pause longer, and the capped end is reported ([onFlood]) at once,
  /// so restarts count down instead of starting the whole wait again.
  /// Damaged data reads as "no pause".
  void restoreFlood(Object? saved) {
    if (saved is! Map) return;
    final u = saved['u'];
    final n = saved['n'];
    if (u is! int || n is! int || n <= 0 || n > maxStoredFloodSeconds) return;
    if (u > _floodUntilMs) {
      _floodUntilMs = u;
      _floodSeconds = n;
    }
    _floodLeftMs(); // caps and stores the end when the clock went back
  }

  NetworkType get network => _network;

  /// Unmetered: Wi-Fi, or a PC (unknown counts as unmetered only when the
  /// host says so by reporting Wi-Fi).
  bool get unmetered => _network == NetworkType.wifi;

  /// The host reports a network change; queued tasks that were held back
  /// by «only Wi-Fi» may start now.
  void setNetwork(NetworkType type) {
    _network = type;
    _pump();
  }

  /// Whether a task of [priority] may run on the current network.
  bool allowed(TransferPriority priority) => switch (priority) {
    TransferPriority.interactive => true,
    TransferPriority.backup => !policy.backupWifiOnly || unmetered,
    TransferPriority.maintenance => !policy.maintenanceWifiOnly || unmetered,
  };

  /// New settings on the fly; tasks waiting for a slot may start now.
  void setPolicy(TransferPolicy p) {
    policy = p;
    _pump();
  }

  /// End of the time the bytes sent (received) so far need at the speed
  /// limit (ms), shared by every task of the profile.
  int _upPaceMs = 0;
  int _downPaceMs = 0;

  /// After [bytes] went out ([upload]) or came in, having started at
  /// [startedMs]: waits, inside the active task, until the average speed
  /// of the profile is back under the limit (no-op without one). The time
  /// the transfer itself took counts, so a network as fast as the limit is
  /// not slowed down; the profile never goes faster than the limit.
  Future<void> pace({
    required bool upload,
    required int bytes,
    required int startedMs,
  }) async {
    final rate = upload
        ? policy.uploadBytesPerSecond
        : policy.downloadBytesPerSecond;
    if (rate <= 0 || bytes <= 0) return;
    var from = upload ? _upPaceMs : _downPaceMs;
    if (from < startedMs) from = startedMs;
    final until = from + (bytes * 1000 + rate - 1) ~/ rate;
    if (upload) {
      _upPaceMs = until;
    } else {
      _downPaceMs = until;
    }
    final wait = until - nowMs();
    if (wait > 0) await sleep(Duration(milliseconds: wait));
  }

  int get running => _running;
  int get waiting => _waiting.length;

  /// Runs [task] when a slot is free and the network allows its priority.
  /// Higher priorities start first; within one priority, in order.
  Future<T> run<T>(TransferPriority priority, Future<T> Function() task) async {
    final w = _Waiter(priority, _seq++);
    _waiting.add(w);
    _pump();
    await w.ready.future;
    try {
      return await task();
    } finally {
      _running--;
      _pump();
    }
  }

  void _pump() {
    while (_running < policy.parallel) {
      final next = _waiting.where((w) => allowed(w.priority)).firstOrNull;
      if (next == null) return;
      _waiting.remove(next);
      _running++;
      next.ready.complete();
    }
  }

  /// Waits out the flood pause, again as long as its end moves later while
  /// waiting. Returns the end waited for.
  Future<int> _waitFlood() async {
    var end = -1;
    while (_floodUntilMs > end) {
      final w = floodRemainingMs; // may move the end (a clock set back)
      end = _floodUntilMs;
      if (w <= 0) break;
      await sleep(Duration(milliseconds: w));
    }
    return end;
  }

  /// One backend request inside a task: waits out the account-wide flood
  /// pause first, repeats after [FloodWait] (all tasks pause, no ceiling on
  /// the wait; a 429 without a number or with 0 waits 1, 2, 4… s up to
  /// [maxUnknownFloodSeconds], growing per request: only its own success
  /// resets it) and after [NetworkError] (growing pauses, at
  /// most [TransferPolicy.networkRetries] times); other errors pass
  /// through. The pause is reported through [onFlood] before the wait, so
  /// a restarted process keeps it (SYNC-13-f).
  Future<T> request<T>(Future<T> Function() call) async {
    var networkTries = 0;
    var unknownFloods = 0; // SYNC-13-f: per request
    while (true) {
      // Waited again only when the end moved later meanwhile: another
      // request met a longer pause (SYNC-13-f, review А of PR #116).
      // No await without a pause: the order of tasks stays as it was.
      final waited = floodRemainingMs > 0 ? await _waitFlood() : _floodUntilMs;
      if (policy.gentle) {
        await sleep(policy.gentlePause);
        if (_floodUntilMs > waited && floodRemainingMs > 0) continue;
      }
      try {
        return await call();
      } on FloodWait catch (e) {
        floodWaits++;
        final int seconds;
        if (e.exact && e.seconds > 0) {
          unknownFloods = 0;
          seconds = e.seconds;
        } else {
          // No number, or FLOOD_WAIT_0: never a retry without a pause.
          final grown = 1 << unknownFloods;
          seconds = grown < maxUnknownFloodSeconds
              ? grown
              : maxUnknownFloodSeconds;
          if (grown < maxUnknownFloodSeconds) unknownFloods++;
        }
        final until = nowMs() + seconds * 1000;
        if (until > _floodUntilMs) {
          _floodUntilMs = until;
          _floodSeconds = seconds;
          onFlood?.call();
        }
      } on NetworkError {
        if (networkTries >= policy.networkRetries) rethrow;
        await sleep(policy.retryBase * (1 << networkTries));
        networkTries++;
      }
    }
  }
}
