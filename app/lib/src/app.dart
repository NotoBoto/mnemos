import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'app_shortcuts.dart';
import 'providers.dart';
import 'router.dart';

/// The router, built once (start section from the settings at launch).
final routerProvider = Provider<GoRouter>((ref) {
  final r = buildRouter(ref);
  ref.onDispose(r.dispose);
  return r;
});

class MnemosApp extends ConsumerWidget {
  const MnemosApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final store = ref.watch(settingsStoreProvider);
    final router = ref.watch(routerProvider);
    final platform = ref.watch(platformProvider);
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final muse =
            MuseTheme.byId(store.value('theme')! as String) ??
            MuseTheme.mnemosyne;
        final wallpaper = store.value('dynamic_color') == true
            ? ref.watch(wallpaperAccentProvider).value
            : null;
        final density = UiDensity.byId(store.value('density'));
        final animations = store.value('animations') == true;
        ThemeData theme(Brightness b) => buildMnemosTheme(
          muse,
          b,
          amoled: store.value('amoled') == true,
          dynamicAccent: wallpaper,
          density: density,
          animations: animations,
        );
        final language = store.value('language');
        return MaterialApp.router(
          title: 'Mnemos',
          debugShowCheckedModeBanner: false,
          routerConfig: router,
          theme: theme(Brightness.light),
          darkTheme: theme(Brightness.dark),
          themeMode: switch (store.value('theme_mode')) {
            'light' => ThemeMode.light,
            'dark' => ThemeMode.dark,
            _ => ThemeMode.system,
          },
          locale: language == 'ru' || language == 'en'
              ? Locale(language! as String)
              : null,
          supportedLocales: MnemosL10n.supportedLocales,
          localizationsDelegates: const [
            MnemosL10n.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          // Russian unless the system asks for English.
          localeResolutionCallback: (locale, supported) =>
              locale?.languageCode == 'en'
              ? const Locale('en')
              : const Locale('ru'),
          builder: (context, child) {
            final mq = MediaQuery.of(context);
            final scale = (store.value('text_scale')! as int) / 100;
            return MediaQuery(
              data: mq.copyWith(
                textScaler: _ScaledTextScaler(mq.textScaler, scale),
                disableAnimations: mq.disableAnimations || !animations,
              ),
              child: _AppActions(
                router: router,
                child: PhysicalShortcuts(
                  platform: platform,
                  bindings: {...textEditingBindings(), ...appBindings},
                  child: child!,
                ),
              ),
            );
          },
        );
      },
    );
  }
}

/// Text size setting on top of the system scale.
final class _ScaledTextScaler extends TextScaler {
  const _ScaledTextScaler(this.base, this.factor);
  final TextScaler base;
  final double factor;

  @override
  double scale(double fontSize) => base.scale(fontSize) * factor;

  @override
  // ignore: deprecated_member_use
  double get textScaleFactor => base.textScaleFactor * factor;

  @override
  bool operator ==(Object other) =>
      other is _ScaledTextScaler &&
      other.base == base &&
      other.factor == factor;

  @override
  int get hashCode => Object.hash(base, factor);
}

class _AppActions extends ConsumerWidget {
  const _AppActions({required this.router, required this.child});

  final GoRouter router;
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Actions(
    actions: {
      GoToSectionIntent: CallbackAction<GoToSectionIntent>(
        onInvoke: (i) => router.go(i.section.path),
      ),
      OpenSettingsIntent: CallbackAction<OpenSettingsIntent>(
        onInvoke: (_) => router.go('/settings'),
      ),
      SearchIntent: CallbackAction<SearchIntent>(
        onInvoke: (_) => ref.read(searchFocusProvider).current?.requestFocus(),
      ),
    },
    child: child,
  );
}
