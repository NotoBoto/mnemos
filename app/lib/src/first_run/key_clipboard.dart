// Copying the recovery key (requirements 8.4, CRYPTO_SPEC.md 4.2): the
// clipboard is marked sensitive (Android 13+) or kept out of the clipboard
// history and the cloud clipboard (Windows), and cleared after 5 minutes
// only if it still holds this key.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The system clipboard, with a «secret» copy where the platform has one.
abstract interface class SecretClipboard {
  Future<void> copySecret(String text);
  Future<String?> read();
  Future<void> clear();
}

/// `copySecret` / `clearClipboard` on the window channel (MainActivity.kt,
/// flutter_window.cpp); a plain copy where the channel has no such call.
final class ChannelSecretClipboard implements SecretClipboard {
  const ChannelSecretClipboard([
    this._channel = const MethodChannel('io.github.notoboto.mnemos/window'),
  ]);
  final MethodChannel _channel;

  @override
  Future<void> copySecret(String text) async {
    try {
      final ok = await _channel.invokeMethod<bool>('copySecret', text);
      if (ok == true) return;
    } on MissingPluginException {
      // Linux, macOS, iOS: no secret copy yet.
    } on PlatformException {
      // Copied plainly below.
    }
    await Clipboard.setData(ClipboardData(text: text));
  }

  @override
  Future<String?> read() async =>
      (await Clipboard.getData(Clipboard.kTextPlain))?.text;

  @override
  Future<void> clear() async {
    try {
      await _channel.invokeMethod<void>('clearClipboard');
      return;
    } on MissingPluginException {
      // Below.
    } on PlatformException {
      // Below.
    }
    await Clipboard.setData(const ClipboardData(text: ''));
  }
}

/// One copied key at a time. Only its hash stays in memory, never the key;
/// if the app is closed before the 5 minutes, the clipboard is not cleared
/// (requirements 8.4, a known limit).
///
/// Android 10+ does not let an app in the background read the clipboard:
/// when the time is up while the user is in another app, nothing can be
/// checked, and the clipboard is checked and cleared when Mnemos comes back
/// ([checkNow] on resume; review of D5).
final class KeyClipboard {
  KeyClipboard(this.clipboard, {this.clearAfter = const Duration(minutes: 5)});

  final SecretClipboard clipboard;
  final Duration clearAfter;
  Timer? _timer;
  List<int>? _hash;
  List<int> Function(List<int>)? _hasher;

  /// The time is up, but the clipboard could not be read yet.
  bool _due = false;

  /// [hash]: a hash of the key's bytes (BLAKE2b of the wizard's crypto).
  Future<void> copy(String key, List<int> Function(List<int>) hash) async {
    // An old timer must not clear the new copy (review of D5).
    _timer?.cancel();
    _timer = null;
    _due = false;
    _hash = hash(utf8.encode(key));
    _hasher = hash;
    await clipboard.copySecret(key);
    _timer = Timer(clearAfter, () {
      _timer = null;
      _due = true;
      unawaited(checkNow(timeUp: true));
    });
  }

  /// Clears the clipboard if the time is up and it still holds the key.
  /// [timeUp]: called by the timer, maybe while the app is in the
  /// background, where an empty answer means «not allowed to read».
  Future<void> checkNow({bool timeUp = false}) async {
    final mine = _hash;
    final hash = _hasher;
    if (!_due || mine == null || hash == null) return;
    try {
      final now = await clipboard.read();
      if (now == null || now.isEmpty) {
        // In the background: try again when the app comes back.
        if (!timeUp) _forget();
        return;
      }
      if (_same(hash(utf8.encode(now)), mine)) await clipboard.clear();
      _forget();
    } on Object {
      // The clipboard is busy (another app holds it on Windows): the next
      // resume tries again.
    }
  }

  void _forget() {
    _hash = null;
    _hasher = null;
    _due = false;
  }

  static bool _same(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var d = 0;
    for (var i = 0; i < a.length; i++) {
      d |= a[i] ^ b[i];
    }
    return d == 0;
  }

  void dispose() => _timer?.cancel();
}

/// Lives with the app, not with the wizard's screen: the 5 minutes go on
/// after the key step is left; a pending check runs when the app resumes.
final keyClipboardProvider = Provider<KeyClipboard>((ref) {
  final c = KeyClipboard(const ChannelSecretClipboard());
  final life = AppLifecycleListener(onResume: () => unawaited(c.checkNow()));
  ref.onDispose(() {
    life.dispose();
    c.dispose();
  });
  return c;
});
