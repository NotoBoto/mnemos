import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/main.dart';
import 'package:mnemos/src/diagnostics.dart';

void main() {
  testWidgets('placeholder shows versions and crypto status', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: PlaceholderScreen(
          runDiagnostics: () async => const Diagnostics(
            sodiumVersion: '1.0.22',
            cryptoOk: true,
            sqliteVersion: '3.50.0',
            sqlcipherVersion: '4.10.0 community',
            tdlibVersion: '1.8.71 (b04fce4)',
            tdlibClient: 'ок',
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('libsodium: 1.0.22'), findsOneWidget);
    expect(find.text('SQLCipher: 4.10.0 community'), findsOneWidget);
    expect(find.text('TDLib: 1.8.71 (b04fce4)'), findsOneWidget);
    expect(find.text('TDLib клиент: ок'), findsOneWidget);
    expect(find.text('Шифрование: ок'), findsOneWidget);
  });
}
