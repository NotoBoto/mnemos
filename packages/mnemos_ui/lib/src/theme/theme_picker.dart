import 'dart:math';

import 'package:material_ui/material_ui.dart';

import '../../l10n/gen/mnemos_localizations.dart';
import '../settings/screens.dart' show changeSetting;
import '../settings/store.dart';
import '../widgets/banners.dart';
import 'build_theme.dart';
import 'muses.dart';

/// «Цветовая тема» (requirements 8.1): mode, then a card per theme with a
/// miniature of the interface in that theme's colors, as in Mihon.
class ThemePickerScreen extends StatelessWidget {
  const ThemePickerScreen({super.key, required this.store});

  final SettingsStore store;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(l.themePickerTitle)),
      body: BannerSlot(
        child: ListenableBuilder(
          listenable: store,
          builder: (context, _) {
            final mode = store.value('theme_mode')! as String;
            final selected =
                MuseTheme.byId(store.value('theme')! as String) ??
                MuseTheme.mnemosyne;
            final platformBrightness = MediaQuery.platformBrightnessOf(context);
            final brightness = switch (mode) {
              'light' => Brightness.light,
              'dark' => Brightness.dark,
              _ => platformBrightness,
            };
            final amoled = store.value('amoled') == true;
            final amoledDef = store.definition('amoled')!;
            final dynamicDef = store.definition('dynamic_color')!;
            return ListView(
              padding: const EdgeInsets.symmetric(vertical: 8),
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: _ModeChoice(
                    mode: mode,
                    label: (m) => store.definition('theme_mode')!.labelOf(l, m),
                    onChanged: (m) =>
                        changeSetting(context, store, 'theme_mode', m),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Wrap(
                    spacing: 12,
                    runSpacing: 16,
                    alignment: WrapAlignment.center,
                    children: [
                      for (final m in MuseTheme.values)
                        MuseCard(
                          muse: m,
                          brightness: brightness,
                          amoled: amoled && brightness == Brightness.dark,
                          selected: m == selected,
                          onTap: () =>
                              changeSetting(context, store, 'theme', m.id),
                        ),
                    ],
                  ),
                ),
                SwitchListTile(
                  title: Text(amoledDef.title(l)),
                  subtitle: Text(amoledDef.description!(l)),
                  value: amoled,
                  onChanged: store.isEnabled(amoledDef)
                      ? (v) => changeSetting(context, store, 'amoled', v)
                      : null,
                ),
                if (dynamicDef.availableOn(
                  store.platform,
                  handset: store.handset,
                ))
                  SwitchListTile(
                    title: Text(dynamicDef.title(l)),
                    subtitle: Text(dynamicDef.description!(l)),
                    value: store.value('dynamic_color') == true,
                    onChanged: (v) =>
                        changeSetting(context, store, 'dynamic_color', v),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// A theme card: a miniature of the app in [muse]'s colors, name and
/// attribute below.
class MuseCard extends StatelessWidget {
  const MuseCard({
    super.key,
    required this.muse,
    required this.brightness,
    required this.selected,
    required this.onTap,
    this.amoled = false,
  });

  final MuseTheme muse;
  final Brightness brightness;
  final bool amoled;
  final bool selected;
  final VoidCallback onTap;

  static const double width = 112;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final outer = Theme.of(context).colorScheme;
    final s = museColorScheme(muse, brightness, amoled: amoled);
    final name = muse.label(l);
    return Semantics(
      button: true,
      selected: selected,
      label: name,
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: SizedBox(
          width: width,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                key: ValueKey('muse-${muse.id}'),
                height: 172,
                decoration: BoxDecoration(
                  color: s.surface,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: selected ? outer.primary : outer.outlineVariant,
                    width: selected ? 3 : 1,
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: _Miniature(scheme: s, selected: selected),
              ),
              const SizedBox(height: 6),
              Text(
                name,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.labelLarge,
              ),
              Text(
                muse.attribute(l),
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelSmall
                    ?.copyWith(color: outer.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Miniature extends StatelessWidget {
  const _Miniature({required this.scheme, required this.selected});
  final ColorScheme scheme;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final s = scheme;
    Widget bar(double w, Color c, [double h = 6]) => Container(
      width: w,
      height: h,
      decoration: BoxDecoration(
        color: c,
        borderRadius: BorderRadius.circular(h / 2),
      ),
    );
    Widget row(Color icon) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      child: Row(
        children: [
          Container(
            width: 14,
            height: 14,
            decoration: BoxDecoration(
              color: icon,
              borderRadius: BorderRadius.circular(4),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                bar(48, s.onSurface, 5),
                const SizedBox(height: 3),
                bar(30, s.onSurfaceVariant, 4),
              ],
            ),
          ),
        ],
      ),
    );
    return Stack(
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              height: 26,
              color: s.surfaceContainer,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              alignment: Alignment.centerLeft,
              child: bar(44, s.onSurface),
            ),
            const SizedBox(height: 4),
            row(s.primary),
            row(s.tertiary),
            row(s.secondary),
            const Spacer(),
            Container(
              height: 26,
              color: s.surfaceContainer,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  Container(
                    width: 22,
                    height: 12,
                    decoration: BoxDecoration(
                      color: s.secondaryContainer,
                      borderRadius: BorderRadius.circular(6),
                    ),
                  ),
                  bar(10, s.onSurfaceVariant),
                  bar(10, s.onSurfaceVariant),
                ],
              ),
            ),
          ],
        ),
        Positioned(
          right: 8,
          bottom: 34,
          child: Container(
            width: 22,
            height: 22,
            decoration: BoxDecoration(
              color: s.primaryContainer,
              borderRadius: BorderRadius.circular(7),
            ),
            child: Icon(Icons.add, size: 14, color: s.onPrimaryContainer),
          ),
        ),
        if (selected)
          Positioned(
            right: 6,
            top: 32,
            child: Icon(Icons.check_circle, size: 18, color: s.primary),
          ),
      ],
    );
  }
}

/// «Как в системе / Светлая / Тёмная»: a segmented button while every
/// label fits on one line; otherwise chips that wrap whole (live phone:
/// «Как в системе» broke into two lines at 110% font).
class _ModeChoice extends StatelessWidget {
  const _ModeChoice({
    required this.mode,
    required this.label,
    required this.onChanged,
  });

  final String mode;
  final String Function(String) label;
  final void Function(String) onChanged;

  static const _modes = ['system', 'light', 'dark'];

  /// Padding of a segment's label, its border and a little slack.
  static const _segmentPadding = 2 * 12.0 + 2 + 8;

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.labelLarge;
    final scaler = MediaQuery.textScalerOf(context);
    final dir = Directionality.of(context);
    double widthOf(String text) {
      final p = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: dir,
        textScaler: scaler,
        maxLines: 1,
      )..layout();
      final w = p.width;
      p.dispose();
      return w;
    }

    return LayoutBuilder(
      builder: (context, c) {
        final widest = _modes.map((m) => widthOf(label(m))).reduce(max);
        final fits = (widest + _segmentPadding) * _modes.length <= c.maxWidth;
        if (fits) {
          return SegmentedButton<String>(
            key: const ValueKey('theme-mode-segments'),
            segments: [
              for (final m in _modes)
                ButtonSegment(
                  value: m,
                  label: Text(
                    label(m),
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            selected: {mode},
            showSelectedIcon: false,
            onSelectionChanged: (s) => onChanged(s.first),
          );
        }
        return Wrap(
          key: const ValueKey('theme-mode-chips'),
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final m in _modes)
              ChoiceChip(
                label: Text(label(m)),
                selected: m == mode,
                onSelected: (_) => onChanged(m),
              ),
          ],
        );
      },
    );
  }
}
