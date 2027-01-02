import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'app_shortcuts.dart';
import 'core/always_online.dart';
import 'core/background_close.dart';
import 'core/channel_recheck.dart';
import 'lock/lock_providers.dart';
import 'lock/lock_screen.dart';
import 'navigation_history.dart';
import 'providers.dart';
import 'router.dart';
import 'system_ui.dart';

/// The router, built once (start section from the settings at launch).
final routerProvider = Provider<GoRouter>((ref) {
  final r = buildRouter(ref);
  ref.onDispose(r.dispose);
  return r;
});

/// Back and forward for the side mouse buttons (requirements 8.3).
final navigationHistoryProvider = Provider<NavigationHistory>((ref) {
  final h = NavigationHistory(
    ref.watch(routerProvider),
    popups: ref.watch(popupTrackerProvider),
  );
  ref.onDispose(h.dispose);
  return h;
});

class MnemosApp extends ConsumerWidget {
  const MnemosApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Before the router's back dispatcher: asked first (lock_screen.dart).
    LockBackGuard.ensure();
    final store = ref.watch(settingsStoreProvider);
    final router = ref.watch(routerProvider);
    final platform = ref.watch(platformProvider);
    // The Consumer inside, so the wallpaper provider is watched during a
    // build of its own (not inside the ListenableBuilder's).
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) => Consumer(
        builder: (context, ref, _) =>
            _app(context, ref, store, router, platform),
      ),
    );
  }

  Widget _app(
    BuildContext context,
    WidgetRef ref,
    SettingsStore store,
    GoRouter router,
    UiPlatform platform,
  ) {
    final muse =
        MuseTheme.byId(store.value('theme')! as String) ?? MuseTheme.mnemosyne;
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
    NightMode.sync(store.value('theme_mode') as String?);
    // Text editing shortcuts sit above the app, so Flutter's own text
    // shortcuts (inside WidgetsApp) come first: with a Latin layout
    // (QWERTY, QWERTZ, AZERTY…) they act on the labelled letter; with
    // any other layout, Cyrillic included, events fall through to these
    // physical bindings (INVARIANTS.md rule 37).
    return PhysicalShortcuts(
      platform: platform,
      bindings: textEditingBindings(),
      child: MaterialApp.router(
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
            // The lock sits above the shortcuts and the mouse buttons:
            // while locked they do not reach the hidden app.
            child: SystemBars(
              // Above the lock: a locked app closes its client too.
              child: BackgroundClose(
                child: AlwaysOnline(
                  // SYNC-13-g: above the lock, so a locked app checks too.
                  child: ChannelRecheckOnResume(
                    child: LockGate(
                      child: MouseBackForward(
                        history: ref.read(navigationHistoryProvider),
                        enabled:
                            platform.isDesktop &&
                            store.value('mouse_back_forward') == true,
                        child: _AppActions(
                          router: router,
                          child: PhysicalShortcuts(
                            platform: platform,
                            bindings: appBindings,
                            child: child!,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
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
        onInvoke: (_) => router.go('/more/settings'),
      ),
      LockAppIntent: CallbackAction<LockAppIntent>(
        onInvoke: (_) => ref.read(appLockProvider).value?.lock(),
      ),
      SearchIntent: CallbackAction<SearchIntent>(
        onInvoke: (_) => ref.read(searchFocusProvider).current?.requestFocus(),
      ),
    },
    child: child,
  );
}
