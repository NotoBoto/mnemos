// The app and the system's own drawing: splash, bars, night mode
// (requirements 8.2 «Системные панели», 8.4 «Заставка»; the user's check
// of 19.12.2026).

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'lock/lock_screen.dart' show windowChannel;

/// The Android splash is held until the first screen is settled: no frame
/// of the interface, then an empty one, then the interface again.
final class SplashRelease {
  SplashRelease._();

  static bool _done = false;

  /// Whether the release was asked for (tests).
  static bool get done => _done;

  /// The first screen that will stay is built: the splash goes after this
  /// frame. Once; the Android side also lets it go by itself after 2.5 s.
  static void ready() {
    if (_done) return;
    _done = true;
    if (defaultTargetPlatform != TargetPlatform.android) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(
        windowChannel
            .invokeMethod<void>('firstScreen')
            .catchError((Object _) {}),
      );
    });
  }

  @visibleForTesting
  static void reset() => _done = false;
}

/// Tells Android 13+ the theme mode chosen in Mnemos (`system`, `light`,
/// `dark`), so that the splash and the bars follow it; sent on a change.
final class NightMode {
  NightMode._();

  static String? _sent;

  static void sync(String? mode) {
    if (defaultTargetPlatform != TargetPlatform.android || mode == _sent) {
      return;
    }
    _sent = mode;
    unawaited(
      windowChannel
          .invokeMethod<void>('setNightMode', mode)
          .catchError((Object _) {}),
    );
  }
}

/// [child] clear of the side insets (landscape: the navigation bar or a
/// cut-out at a side), over the app's background; the navigation bar in
/// the app's colours, without the system's grey scrim (requirements 8.2).
class SystemBars extends StatelessWidget {
  const SystemBars({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    final dark = s.brightness == Brightness.dark;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle(
        // Below Android 15; from 15 on the bar is see-through and the
        // app's own bottom bar shows under it.
        systemNavigationBarColor: s.surfaceContainer,
        systemNavigationBarDividerColor: s.surfaceContainer,
        systemNavigationBarIconBrightness: dark
            ? Brightness.light
            : Brightness.dark,
        systemNavigationBarContrastEnforced: false,
      ),
      child: ColoredBox(
        color: s.surface,
        child: SafeArea(top: false, bottom: false, child: child),
      ),
    );
  }
}

/// Whether a device whose screen is [display] (logical pixels) on [p] is a
/// phone, not a tablet: its short side under 600 dp (requirements 8.2). An
/// unknown size (empty) is not a phone: nothing is held then.
bool isHandset(UiPlatform p, Size display) =>
    (p == UiPlatform.android || p == UiPlatform.ios) &&
    !display.isEmpty &&
    display.shortestSide < 600;

/// The logical size of the screen the app is on; empty when not known.
Size displaySize() {
  final views = PlatformDispatcher.instance.views;
  if (views.isEmpty) return Size.zero;
  final d = views.first.display;
  if (d.devicePixelRatio <= 0) return Size.zero;
  return d.size / d.devicePixelRatio;
}

/// Requirements 8.2, «Положение экрана»: a phone keeps the interface
/// upright unless «Поворот экрана» is on; tablets and PCs are never held.
/// The full-screen photo and video viewer (stage 4) turns with the phone
/// even when it is off (the user's decision of 20.12.2026).
final class ScreenRotation {
  ScreenRotation._();

  /// The orientations allowed for [store]'s values; empty: any.
  static List<DeviceOrientation> of(SettingsStore store) =>
      store.handset && store.value('rotate_screen') != true
      ? const [DeviceOrientation.portraitUp]
      : const [];

  static List<DeviceOrientation>? _sent;

  /// Applies [store]'s values now and on every change.
  static void follow(SettingsStore store) {
    void apply() {
      final o = of(store);
      if (_sent != null && listEquals(_sent, o)) return;
      _sent = o;
      unawaited(
        SystemChrome.setPreferredOrientations(o).catchError((Object _) {}),
      );
    }

    apply();
    store.addListener(apply);
  }

  @visibleForTesting
  static void reset() => _sent = null;
}
