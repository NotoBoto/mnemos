import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../brand/brand.dart';
import '../version.dart';

/// «О программе → Лицензии» (requirements 9, «Лицензии сторонних
/// компонентов»): the full text of every licence of what ships in the app.
///
/// Every text goes through [LicenseRegistry]: Flutter adds the Dart and
/// Flutter packages (and the engine) itself, [registerAppLicenses] adds
/// Mnemos, the native libraries and the bundled data. The screen groups
/// them: Mnemos, built-in libraries, data and fonts, packages.

/// The package name Mnemos's own licence is registered under.
const mnemosPackage = 'Mnemos';

/// One licence text bundled as an asset of the app.
@immutable
final class BundledLicense {
  const BundledLicense(this.name, this.licence, this.asset, {this.ships = ''});

  /// The component, as the licences screen names it.
  final String name;

  /// SPDX-style licence name, shown under [name].
  final String licence;

  /// Flutter asset path of the text.
  final String asset;

  /// What of the build carries it (for the test that every native library
  /// has a text): library file names without extension.
  final String ships;
}

/// Mnemos itself: the repository's LICENSE (a test keeps the copy equal).
const mnemosLicense = BundledLicense(
  mnemosPackage,
  'GPL-3.0',
  'assets/licenses/Mnemos-GPL-3.0.txt',
);

/// The native libraries in the Android and Windows builds and what they link
/// statically. `libflutter`/`flutter_windows`, `libapp` and `dartjni` are
/// covered by Flutter's own notices (the engine and package:jni).
///
/// - `tdjson`: TDLib, with OpenSSL 3 (Android, Windows) and zlib (Windows)
///   inside (`tools/tdlib/licenses/README.md`);
/// - `sodium`: libsodium, built by package:sodium's hook;
/// - `sqlcipher`: SQLCipher (with SQLite) from package:sqlite3's hook,
///   OpenSSL 3 inside.
const nativeLicenses = <BundledLicense>[
  BundledLicense(
    'TDLib',
    'BSL-1.0',
    'assets/licenses/TDLib-BSL-1.0.txt',
    ships: 'tdjson',
  ),
  BundledLicense(
    'OpenSSL',
    'Apache-2.0',
    'assets/licenses/OpenSSL-Apache-2.0.txt',
    ships: 'tdjson sqlcipher',
  ),
  BundledLicense('zlib', 'Zlib', 'assets/licenses/zlib.txt', ships: 'tdjson'),
  BundledLicense(
    'libsodium',
    'ISC',
    'assets/licenses/libsodium-ISC.txt',
    ships: 'sodium',
  ),
  BundledLicense(
    'SQLCipher',
    'BSD-3-Clause',
    'assets/licenses/SQLCipher-BSD-3-Clause.txt',
    ships: 'sqlcipher',
  ),
];

/// The Material Icons font Flutter bundles (`uses-material-design`): its
/// licence is not among Flutter's notices. A copy of
/// `<flutter>/bin/cache/artifacts/material_fonts/materialicons_license.txt`.
const materialIconsLicense = BundledLicense(
  'Material Icons',
  'CC-BY-4.0',
  'assets/licenses/MaterialIcons-CC-BY-4.0.txt',
);

/// The data sets of mnemos_core and the fonts.
final List<BundledLicense> dataLicenses = [
  for (final n in thirdPartyDataNotices)
    BundledLicense(
      n.name,
      n.licence,
      'packages/mnemos_core/assets/licenses/${n.licenceFile}',
    ),
  const BundledLicense(brandFontPackage, 'OFL-1.1', brandFontLicense),
  materialIconsLicense,
];

/// Adds Mnemos, the native libraries and the data to [LicenseRegistry].
/// Once per process; [registerBrandLicenses] adds the font.
void registerAppLicenses() {
  registerBrandLicenses();
  if (_registered) return;
  _registered = true;
  LicenseRegistry.addLicense(() async* {
    for (final b in [mnemosLicense, ...nativeLicenses, ...dataLicenses]) {
      if (b.asset == brandFontLicense) continue;
      yield LicenseEntryWithLineBreaks([
        b.name,
      ], await rootBundle.loadString(b.asset));
    }
  });
}

var _registered = false;

/// One component on the licences screen and its texts.
final class LicenseGroup {
  LicenseGroup(this.name, this.licence);

  final String name;

  /// SPDX-style name for our own components; empty for packages.
  final String licence;
  final List<LicenseEntry> entries = [];
}

/// Everything in [LicenseRegistry], grouped for the screen.
final class LicenseCatalog {
  const LicenseCatalog({
    required this.mnemos,
    required this.native,
    required this.data,
    required this.packages,
  });

  final LicenseGroup? mnemos;
  final List<LicenseGroup> native;
  final List<LicenseGroup> data;

  /// The Dart and Flutter packages, by name.
  final List<LicenseGroup> packages;

  /// The group named [name], or null.
  LicenseGroup? byName(String name) {
    if (mnemos?.name == name) return mnemos;
    for (final g in [...native, ...data, ...packages]) {
      if (g.name == name) return g;
    }
    return null;
  }

  /// Reads [LicenseRegistry] (its own texts are parsed off the UI isolate by
  /// Flutter).
  static Future<LicenseCatalog> load() async {
    final own = {
      for (final b in [mnemosLicense, ...nativeLicenses, ...dataLicenses])
        b.name: b,
    };
    final groups = <String, LicenseGroup>{};
    await for (final entry in LicenseRegistry.licenses) {
      for (final p in entry.packages) {
        groups
            .putIfAbsent(p, () => LicenseGroup(p, own[p]?.licence ?? ''))
            .entries
            .add(entry);
      }
    }
    List<LicenseGroup> ours(Iterable<BundledLicense> list) => [
      for (final b in list) ?groups.remove(b.name),
    ];
    final mnemos = groups.remove(mnemosPackage);
    final native = ours(nativeLicenses);
    final data = ours(dataLicenses);
    final packages = groups.values.toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return LicenseCatalog(
      mnemos: mnemos,
      native: native,
      data: data,
      packages: packages,
    );
  }
}

/// The catalog, read once per process.
final licenseCatalogProvider = FutureProvider<LicenseCatalog>(
  (ref) => LicenseCatalog.load(),
);

/// The route of one component's texts.
String licenseRoute(String name) =>
    '/more/about/licenses/${Uri.encodeComponent(name)}';

/// The list of components.
class LicensesScreen extends ConsumerWidget {
  const LicensesScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = MnemosL10n.of(context);
    final catalog = ref.watch(licenseCatalogProvider);
    return Scaffold(
      appBar: AppBar(title: Text(l.aboutLicenses)),
      body: BannerSlot(
        child: switch (catalog) {
          AsyncData(:final value) => _List(value),
          AsyncError() => Center(child: Text(l.licensesError)),
          _ => Center(child: Text(l.licensesLoading)),
        },
      ),
    );
  }
}

class _List extends StatelessWidget {
  const _List(this.catalog);

  final LicenseCatalog catalog;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final theme = Theme.of(context);
    Widget header(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 8),
      child: Semantics(
        header: true,
        child: Text(
          text,
          style: theme.textTheme.titleSmall?.copyWith(
            color: theme.colorScheme.primary,
          ),
        ),
      ),
    );
    Widget tile(LicenseGroup g) => ListTile(
      key: ValueKey('license-${g.name}'),
      title: Text(g.name),
      subtitle: Text(
        g.licence.isNotEmpty ? g.licence : l.licensesCount(g.entries.length),
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => context.go(licenseRoute(g.name)),
    );
    final mnemos = catalog.mnemos;
    return ListView(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 24, 16, 8),
          child: Column(
            children: [
              const BrandImage(BrandArt.coin, width: 64),
              const SizedBox(height: 8),
              Text(
                'Mnemos $appVersion',
                style: theme.textTheme.titleMedium,
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
        if (mnemos != null)
          ListTile(
            key: const ValueKey('license-$mnemosPackage'),
            leading: const Icon(Icons.gavel_outlined),
            title: Text(l.aboutLicense),
            subtitle: Text(l.licensesMnemos),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => context.go(licenseRoute(mnemosPackage)),
          ),
        if (catalog.native.isNotEmpty) header(l.licensesNative),
        ...catalog.native.map(tile),
        if (catalog.data.isNotEmpty) header(l.licensesData),
        ...catalog.data.map(tile),
        if (catalog.packages.isNotEmpty) header(l.licensesPackages),
        ...catalog.packages.map(tile),
        const SizedBox(height: 16),
      ],
    );
  }
}

/// The full texts of one component.
class LicenseTextScreen extends ConsumerWidget {
  const LicenseTextScreen({super.key, required this.name});

  final String name;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = MnemosL10n.of(context);
    final catalog = ref.watch(licenseCatalogProvider);
    return Scaffold(
      appBar: AppBar(title: Text(name)),
      body: BannerSlot(
        child: switch (catalog) {
          AsyncData(:final value) => switch (value.byName(name)) {
            final g? => _Texts(g),
            null => Center(child: Text(l.licensesError)),
          },
          AsyncError() => Center(child: Text(l.licensesError)),
          _ => Center(child: Text(l.licensesLoading)),
        },
      ),
    );
  }
}

class _Texts extends StatelessWidget {
  const _Texts(this.group);

  final LicenseGroup group;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // Paragraphs of every text, a divider between texts; built lazily (the
    // GPL alone is some 700 paragraphs).
    final items = <Widget>[];
    for (final (i, entry) in group.entries.indexed) {
      if (i > 0) items.add(const Divider(height: 32));
      for (final p in entry.paragraphs) {
        final centered = p.indent == LicenseParagraph.centeredIndent;
        items.add(
          Padding(
            padding: EdgeInsetsDirectional.only(
              top: 8,
              start: centered ? 0 : 16.0 * p.indent,
            ),
            child: Text(
              p.text,
              textAlign: centered ? TextAlign.center : TextAlign.start,
              style: theme.textTheme.bodyMedium,
            ),
          ),
        );
      }
    }
    return SelectionArea(
      child: ListView.builder(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        itemCount: items.length,
        itemBuilder: (_, i) => items[i],
      ),
    );
  }
}
