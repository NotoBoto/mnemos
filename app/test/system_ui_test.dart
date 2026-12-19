// The app and the system's drawing (requirements 8.2; the user's check of
// 19.12.2026): side insets in landscape, the navigation bar's colours.

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/system_ui.dart';

void main() {
  testWidgets('landscape: nothing goes under the navigation bar or a '
      'cut-out at a side', (tester) async {
    final key = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(800, 400),
            padding: EdgeInsets.only(left: 32, right: 48, top: 24),
          ),
          child: SystemBars(child: SizedBox.expand(key: key)),
        ),
      ),
    );
    final box = tester.getRect(find.byKey(key));
    expect(box.left, 32);
    expect(box.right, 800 - 48);
    // The top inset stays for the app bar to take.
    expect(box.top, 0);
  });

  testWidgets('the navigation bar in the app theme, without the grey scrim', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(brightness: Brightness.dark),
        home: const SystemBars(child: SizedBox.expand()),
      ),
    );
    final region = tester.widget<AnnotatedRegion<SystemUiOverlayStyle>>(
      find.byType(AnnotatedRegion<SystemUiOverlayStyle>).first,
    );
    final scheme = ThemeData(brightness: Brightness.dark).colorScheme;
    expect(region.value.systemNavigationBarColor, scheme.surfaceContainer);
    expect(region.value.systemNavigationBarIconBrightness, Brightness.light);
    expect(region.value.systemNavigationBarContrastEnforced, isFalse);
  });
}
