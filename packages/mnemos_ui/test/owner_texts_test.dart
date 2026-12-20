// Stage 3 review, minor 11 of «Мастер и профили» (owner's text of
// 19.12.2026): the wipe after wrong tries says that changes not yet sent
// to Telegram are lost with the local data.
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

void main() {
  test('the wipe setting says unsent changes are lost', () {
    expect(
      lookupMnemosL10n(const Locale('ru')).dWipeAfterFailures,
      endsWith(
        'Изменения, которые ещё не отправлены в\u00a0Telegram, пропадут.',
      ),
    );
    expect(
      lookupMnemosL10n(const Locale('en')).dWipeAfterFailures,
      endsWith('Changes not yet sent to Telegram are lost.'),
    );
  });

  test('FLOOD_WAIT without a time: the owner\'s text (19.12.2026)', () {
    expect(
      lookupMnemosL10n(const Locale('ru')).frFloodWait,
      'Telegram просит подождать. Попробуйте позже.',
    );
    expect(
      lookupMnemosL10n(const Locale('en')).frFloodWait,
      'Telegram asks to wait. Try again later.',
    );
  });
}
