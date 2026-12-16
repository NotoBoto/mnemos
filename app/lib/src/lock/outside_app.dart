// A system screen opened from Mnemos (file picker, camera, «Поделиться»,
// the print dialog) is not leaving the app: auto-lock does not count it
// (requirements 8.5, designer's review 16.12.2026).

/// How many such screens are open now.
final class OutsideApp {
  OutsideApp._();

  static int _open = 0;

  /// A system screen of Mnemos is open.
  static bool get active => _open > 0;

  /// Runs [task], which opens a system screen, with auto-lock paused.
  static Future<T> run<T>(Future<T> Function() task) async {
    _open++;
    try {
      return await task();
    } finally {
      _open--;
    }
  }
}
