import 'package:clock/clock.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../brand/brand.dart';
import '../diagnostics.dart';
import '../providers.dart';
import '../version.dart';
import 'easter_egg.dart';

/// «О программе» (requirements 9): version (with the «Мнемосина» easter
/// egg), «Mnemos использует Telegram API», components, licenses.
class AboutScreen extends ConsumerStatefulWidget {
  const AboutScreen({super.key});

  @override
  ConsumerState<AboutScreen> createState() => _AboutScreenState();
}

class _AboutScreenState extends ConsumerState<AboutScreen> {
  final _taps = EasterEggCounter();

  void _onVersionTap() {
    final l = MnemosL10n.of(context);
    final messenger = ScaffoldMessenger.of(context);
    switch (_taps.tap(clock.now())) {
      case TapNothing():
        break;
      case TapHint(:final left):
        messenger.replaceSnackBar(
          SnackBar(
            content: Text(l.aboutTapsLeft(left)),
            duration: const Duration(milliseconds: 900),
          ),
        );
      case TapOpen():
        messenger.hideCurrentSnackBar();
        showMnemosynePoem(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(l.navAbout)),
      body: BannerSlot(
        child: ListView(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 24, 16, 8),
              child: Column(
                children: [
                  Text(
                    'Mnemos',
                    style: theme.textTheme.headlineMedium?.copyWith(
                      color: theme.colorScheme.primary,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(l.aboutTagline, textAlign: TextAlign.center),
                ],
              ),
            ),
            ListTile(
              key: const ValueKey('about-version'),
              leading: const Icon(Icons.info_outline),
              title: Text(l.aboutVersion),
              subtitle: const Text(appVersion),
              onTap: _onVersionTap,
            ),
            ListTile(
              leading: const Icon(Icons.send_outlined),
              title: Text(l.aboutTelegramApi),
              subtitle: Text(l.aboutNotOfficial),
            ),
            ListTile(
              leading: const Icon(Icons.gavel_outlined),
              title: Text(l.aboutLicenses),
              subtitle: Text(l.aboutLicense),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => showLicensePage(
                context: context,
                applicationName: 'Mnemos',
                applicationVersion: appVersion,
                applicationIcon: const Padding(
                  padding: EdgeInsets.all(8),
                  child: BrandImage(BrandArt.coin, width: 64),
                ),
              ),
            ),
            ListTile(
              key: const ValueKey('about-report'),
              leading: const Icon(Icons.bug_report_outlined),
              title: Text(l.sReportBug),
              subtitle: Text(l.dReportBug),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => context.go('/more/report'),
            ),
            ExpansionTile(
              leading: const Icon(Icons.memory_outlined),
              title: Text(l.aboutComponents),
              children: const [_Components()],
            ),
          ],
        ),
      ),
    );
  }
}

class _Components extends ConsumerWidget {
  const _Components();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = MnemosL10n.of(context);
    final d = ref.watch(diagnosticsProvider);
    return switch (d) {
      AsyncData(:final value) => _rows(l, value),
      AsyncError(:final error) => ListTile(
        title: Text(l.componentsError),
        subtitle: Text('$error'),
      ),
      _ => ListTile(title: Text(l.componentsChecking)),
    };
  }

  Widget _rows(MnemosL10n l, Diagnostics d) {
    Widget row(String name, String value) =>
        ListTile(dense: true, title: Text(name), trailing: Text(value));
    return Column(
      children: [
        row('TDLib', d.tdlibVersion ?? l.componentsNotFound),
        row(
          l.componentsTdlibClient,
          d.tdlibClientOk ? l.componentsOk : l.componentsError,
        ),
        row('libsodium', d.sodiumVersion),
        row('SQLCipher', d.sqlcipherVersion ?? l.componentsNotFound),
        row('SQLite', d.sqliteVersion),
        row(
          l.componentsCrypto,
          d.cryptoOk ? l.componentsOk : l.componentsError,
        ),
      ],
    );
  }
}
