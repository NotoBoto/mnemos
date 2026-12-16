// SecretWhen: the window is out of captures only while a password is
// shown in clear text (requirements 8.5; notes question 8, 17.12.2026).
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/lock/secret_screen.dart';

void main() {
  testWidgets('held while active, released when not or when gone', (
    tester,
  ) async {
    final window = SecureWindow();
    final told = <bool>[];
    window.sink = told.add;
    Widget at(bool active, {bool shown = true}) => Directionality(
      textDirection: TextDirection.ltr,
      child: shown
          ? SecretWhen(active: active, window: window, child: const Text('x'))
          : const SizedBox(),
    );
    await tester.pumpWidget(at(false));
    expect(window.held, isFalse);
    await tester.pumpWidget(at(true));
    expect(window.held, isTrue);
    await tester.pumpWidget(at(true));
    expect(window.held, isTrue, reason: 'held once, not twice');
    await tester.pumpWidget(at(false));
    expect(window.held, isFalse);
    await tester.pumpWidget(at(true));
    await tester.pumpWidget(at(true, shown: false));
    expect(window.held, isFalse, reason: 'released when the screen goes');
    expect(told, [false, true, false, true, false]);
  });
}
