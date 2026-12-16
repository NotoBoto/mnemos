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

// The 5 minutes, scaled down: 100 ms here.
const _after = Duration(milliseconds: 100);
Future<void> _wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  test(
    '8.4: the key is copied as a secret and cleared when the time is up',
    () async {
      final clip = _Clip();
      final k = KeyClipboard(clip, clearAfter: _after);
      await k.copy('abandon ability', _hash);
      expect(clip.secret, 1);
      await _wait(40);
      expect(clip.cleared, 0);
      await _wait(120);
      expect(clip.cleared, 1);
      expect(clip.text, isNull);
    },
  );

  test('8.4: something else copied meanwhile is left alone', () async {
    final clip = _Clip();
    final k = KeyClipboard(clip, clearAfter: _after);
    await k.copy('abandon ability', _hash);
    clip.text = 'my own note';
    await _wait(160);
    expect(clip.cleared, 0);
    expect(clip.text, 'my own note');
  });

  test('a second copy restarts the time', () async {
    final clip = _Clip();
    final k = KeyClipboard(clip, clearAfter: _after);
    await k.copy('one', _hash);
    await _wait(60);
    await k.copy('one', _hash);
    await _wait(60);
    expect(clip.cleared, 0);
    await _wait(100);
    expect(clip.cleared, 1);
  });

  test('the default is 5 minutes', () {
    expect(KeyClipboard(_Clip()).clearAfter, const Duration(minutes: 5));
  });

  test('review of D5: Android in the background cannot read; the key is '
      'cleared when the app comes back', () async {
    final clip = _Clip();
    final k = KeyClipboard(clip, clearAfter: _after);
    await k.copy('abandon ability', _hash);
    clip.background = true;
    await _wait(160);
    expect(clip.cleared, 0);
    expect(clip.text, 'abandon ability');
    clip.background = false;
    await k.checkNow();
    expect(clip.cleared, 1);
    expect(clip.text, isNull);
  });

  test('a busy clipboard is no crash; the next check clears', () async {
    final clip = _Clip()..busy = true;
    final k = KeyClipboard(clip, clearAfter: _after);
    await k.copy('one', _hash);
    await _wait(160);
    expect(clip.cleared, 0);
    clip.busy = false;
    await k.checkNow();
    expect(clip.cleared, 1);
  });

  test('nothing is checked before the time is up', () async {
    final clip = _Clip();
    final k = KeyClipboard(clip, clearAfter: _after);
    await k.copy('one', _hash);
    await k.checkNow();
    expect(clip.cleared, 0);
    await _wait(160);
    expect(clip.cleared, 1);
  });
}
