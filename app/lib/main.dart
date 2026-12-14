import 'package:material_ui/material_ui.dart';

import 'src/diagnostics.dart';

void main() {
  runApp(const MnemosApp());
}

class MnemosApp extends StatelessWidget {
  const MnemosApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Mnemos',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFD9A93F),
          brightness: Brightness.dark,
        ),
      ),
      home: const PlaceholderScreen(),
    );
  }
}

/// Stage-0 placeholder: shows library versions and the crypto self check.
class PlaceholderScreen extends StatefulWidget {
  const PlaceholderScreen({super.key, this.runDiagnostics = Diagnostics.run});

  final Future<Diagnostics> Function() runDiagnostics;

  @override
  State<PlaceholderScreen> createState() => _PlaceholderScreenState();
}

class _PlaceholderScreenState extends State<PlaceholderScreen> {
  Diagnostics? _diagnostics;
  Object? _error;

  @override
  void initState() {
    super.initState();
    widget.runDiagnostics().then(
      (d) => mounted ? setState(() => _diagnostics = d) : null,
      onError: (Object e) => mounted ? setState(() => _error = e) : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final d = _diagnostics;
    final theme = Theme.of(context);
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Mnemos', style: theme.textTheme.displaySmall),
              const SizedBox(height: 24),
              if (_error != null)
                Text(
                  'Ошибка: $_error',
                  style: TextStyle(color: theme.colorScheme.error),
                )
              else if (d != null) ...[
                _row('libsodium', d.sodiumVersion),
                _row('SQLite', d.sqliteVersion),
                _row('SQLCipher', d.sqlcipherVersion ?? 'НЕ НАЙДЕН'),
                _row('TDLib', d.tdlibVersion ?? 'НЕ НАЙДЕН'),
                _row('TDLib клиент', d.tdlibClient),
                _row('Шифрование', d.cryptoOk ? 'ок' : 'ОШИБКА'),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _row(String name, String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Text('$name: $value', key: ValueKey(name)),
  );
}
