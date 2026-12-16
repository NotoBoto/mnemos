// Screens with secrets are kept out of screenshots, screen capture and the
// app switcher picture always, whatever «Защита экрана» says (requirements
// 8.5; live run 16.12.2026: the recovery key could be captured).

import 'package:flutter/widgets.dart';

/// Whether the window is kept out of captures: the «Защита экрана» setting
/// or a screen with a secret shown now. The lock gate gives the [sink]
/// (Android FLAG_SECURE, Windows display affinity) and the [setting].
final class SecureWindow {
  SecureWindow();

  /// The one of the app.
  static final instance = SecureWindow();

  int _holds = 0;
  bool _setting = false;
  bool? _told;
  void Function(bool secure)? _sink;

  /// A screen with a secret is shown.
  bool get held => _holds > 0;

  bool get secure => _setting || held;

  set sink(void Function(bool secure)? f) {
    _sink = f;
    _told = null;
    _tell();
  }

  set setting(bool on) {
    _setting = on;
    _tell();
  }

  void hold() {
    _holds++;
    _tell();
  }

  void release() {
    if (_holds > 0) _holds--;
    _tell();
  }

  /// Only a change goes to the window; the call itself is asynchronous, so
  /// this is safe during build.
  void _tell() {
    final f = _sink;
    if (f == null || _told == secure) return;
    _told = secure;
    f(secure);
  }
}

/// Wraps a screen or dialog that shows or takes a secret: the recovery key
/// and its check, the storage password, the app PIN or password.
class SecretScreen extends StatefulWidget {
  const SecretScreen({super.key, required this.child, this.window});
  final Widget child;

  /// For tests; [SecureWindow.instance] by default.
  final SecureWindow? window;

  @override
  State<SecretScreen> createState() => _SecretScreenState();
}

class _SecretScreenState extends State<SecretScreen> {
  late final SecureWindow _window = widget.window ?? SecureWindow.instance;

  @override
  void initState() {
    super.initState();
    _window.hold();
  }

  @override
  void dispose() {
    _window.release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
