import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/first_run/key_clipboard.dart';

final class _Clip implements SecretClipboard {
  String? text;

  /// Android 10+ in the background: the clipboard reads as nothing.
  bool background = false;
  bool busy = false;
  int secret = 0;
  int cleared = 0;
  @override
  Future<void> copySecret(String t) async {
    secret++;
    text = t;
  }

  @override
  Future<String?> read() async {
    if (busy) throw StateError('busy');
    return background ? null : text;
  }

  @override
  Future<void> clear() async {
    cleared++;
    text = null;
  }
}

List<int> _hash(List<int> b) => [b.length, ...b.reversed];

// The 5 minutes, scaled down: 100 ms here, on the fake clock of testWidgets.
const _after = Duration(milliseconds: 100);

void main() {
  testWidgets(
    '8.4: the key is copied as a secret and cleared when the time is up',
    (tester) async {
      final clip = _Clip();
      final k = KeyClipboard(clip, clearAfter: _after);
      await k.copy('abandon ability', _hash);
      expect(clip.secret, 1);
      await tester.pump(const Duration(milliseconds: 40));
      expect(clip.cleared, 0);
      await tester.pump(const Duration(milliseconds: 120));
      expect(clip.cleared, 1);
      expect(clip.text, isNull);
    },
  );

  testWidgets('8.4: something else copied meanwhile is left alone', (
    tester,
  ) async {
    final clip = _Clip();
    final k = KeyClipboard(clip, clearAfter: _after);
    await k.copy('abandon ability', _hash);
    clip.text = 'my own note';
    await tester.pump(const Duration(milliseconds: 160));
    expect(clip.cleared, 0);
    expect(clip.text, 'my own note');
  });

  testWidgets('a second copy restarts the time', (tester) async {
    final clip = _Clip();
    final k = KeyClipboard(clip, clearAfter: _after);
    await k.copy('one', _hash);
    await tester.pump(const Duration(milliseconds: 60));
    await k.copy('one', _hash);
    await tester.pump(const Duration(milliseconds: 60));
    expect(clip.cleared, 0);
    await tester.pump(const Duration(milliseconds: 100));
    expect(clip.cleared, 1);
  });

  test('the default is 5 minutes', () {
    expect(KeyClipboard(_Clip()).clearAfter, const Duration(minutes: 5));
  });

  testWidgets('review of D5: Android in the background cannot read; the key is '
      'cleared when the app comes back', (tester) async {
    final clip = _Clip();
    final k = KeyClipboard(clip, clearAfter: _after);
    await k.copy('abandon ability', _hash);
    clip.background = true;
    await tester.pump(const Duration(milliseconds: 160));
    expect(clip.cleared, 0);
    expect(clip.text, 'abandon ability');
    clip.background = false;
    await k.checkNow();
    expect(clip.cleared, 1);
    expect(clip.text, isNull);
  });

  testWidgets('a busy clipboard is no crash; the next check clears', (
    tester,
  ) async {
    final clip = _Clip()..busy = true;
    final k = KeyClipboard(clip, clearAfter: _after);
    await k.copy('one', _hash);
    await tester.pump(const Duration(milliseconds: 160));
    expect(clip.cleared, 0);
    clip.busy = false;
    await k.checkNow();
    expect(clip.cleared, 1);
  });

  testWidgets('nothing is checked before the time is up', (tester) async {
    final clip = _Clip();
    final k = KeyClipboard(clip, clearAfter: _after);
    await k.copy('one', _hash);
    await k.checkNow();
    expect(clip.cleared, 0);
    await tester.pump(const Duration(milliseconds: 160));
    expect(clip.cleared, 1);
  });
}
