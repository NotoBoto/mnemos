import 'package:test/test.dart';

/// Strings that must never appear in a log (INVARIANTS.md #25).
const baits = [
  'IMG_2034_secret_holiday.jpg',
  'Отпуск в Сочи',
  r'C:\Users\alice\Pictures\IMG_2034_secret_holiday.jpg',
  '/home/alice/Отпуск в Сочи/scan.pdf',
  'content://media/external/images/media/48213',
  '+99966 2 1234',
  '9996621234',
  '-1001234567890',
  'https://t.me/+AbCdEfGhIjKl12',
  'notoboto.github.io/mnemos/s#k=Qm9hcmRpbmdQYXNzMTIz',
  '3f2a9c0d1e4b5a6978877665544332211',
  'dGhpcyBpcyBhIHNlY3JldCB0b2tlbjEyMw',
];

void expectNoBaits(String text, {List<String> extra = const []}) {
  for (final b in [...baits, ...extra]) {
    expect(text.contains(b), isFalse, reason: 'bait "$b" in: $text');
  }
}
