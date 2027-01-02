// «Всегда на связи» (requirements 3.7; INVARIANTS.md #31, #32;
// docs/ARCHITECTURE.md, section 10): the setting keeps the Telegram clients
// open in the background (ProfileSessions); on Android a foreground service
// keeps the process alive for it. The service runs only while the setting
// is on and there is a profile to keep online, and no longer than Dart.

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../lock/outside_app.dart';
import '../providers.dart';
import 'core_providers.dart';
import 'sessions.dart';

const alwaysOnlineChannel = MethodChannel(
  'io.github.notoboto.mnemos/always_online',
);

/// The setting, where it exists: an import may bring it to iOS.
bool alwaysOnlineOf(SettingsStore s) =>
    s.definition('always_online')!.availableOn(s.platform) &&
    s.value('always_online') == true;

/// The switch in the settings: turned on only after the warning.
Future<void> toggleAlwaysOnline(
  BuildContext context,
  SettingsStore store,
) async {
  final on = store.value('always_online') != true;
  if (on) {
    final l = MnemosL10n.of(context);
    final android = store.platform == UiPlatform.android;
    final yes = await confirmCost(
      context,
      store,
      id: 'always_online',
      title: l.cwAlwaysTitle,
      body: l.cwAlwaysBody,
      costs: [
        (Icons.battery_alert_outlined, l.cwAlwaysBattery),
        (Icons.swap_vert, l.cwAlwaysTraffic),
        if (android) (Icons.notifications_outlined, l.cwAlwaysNotification),
      ],
      action: l.cwTurnOn,
    );
    if (!yes) return;
    // Refused: the service runs all the same, the system only hides its
    // notification. Asked before the start: one shown without the
    // permission does not appear later.
    if (android) {
      await OutsideApp.run(() => _call('askNotifications'));
    }
  }
  if (!context.mounted) return;
  await changeSetting(context, store, 'always_online', on);
}

/// A refusal of the system is no error: there is no service then.
Future<void> _call(String method, [Object? arguments]) async {
  try {
    await alwaysOnlineChannel.invokeMethod<void>(method, arguments);
  } on PlatformException catch (e) {
    debugPrint('always online, $method: ${e.code}');
  } on MissingPluginException {
    debugPrint('always online, $method: no plugin');
  }
}

/// Starts and stops the Android service. Above the lock: a locked app stays
/// online.
class AlwaysOnline extends ConsumerStatefulWidget {
  const AlwaysOnline({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<AlwaysOnline> createState() => _AlwaysOnlineState();
}

class _AlwaysOnlineState extends ConsumerState<AlwaysOnline> {
  late final SettingsStore _settings = ref.read(settingsStoreProvider);
  late final AppLifecycleListener _life;
  ProviderSubscription<AsyncValue<ProfileSessions>>? _watch;
  ProfileSessions? _sessions;
  bool _started = false;

  @override
  void initState() {
    super.initState();
    _life = AppLifecycleListener(onResume: _update);
    _settings.addListener(_update);
  }

  /// Also at the start, and when the language changes.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _update();
  }

  void _update() {
    if (_settings.platform != UiPlatform.android) return;
    final on = alwaysOnlineOf(_settings);
    // The sessions are not built for this while the setting is off.
    if (on && _watch == null) {
      _watch = ref.listenManual(sessionsProvider, (_, next) {
        if (next.value == _sessions) return;
        _sessions?.removeListener(_update);
        _sessions = next.value?..addListener(_update);
        _update();
      });
      _sessions = _watch!.read().value?..addListener(_update);
    }
    if (on && (_sessions?.anyAlive ?? false)) {
      // Android 12+ refuses a start from the background: [onResume] tries
      // again. Already running with these texts, it is left alone.
      if (!_visible) return;
      _started = true;
      final l = MnemosL10n.of(context);
      unawaited(
        _call('start', {
          'title': l.sAlwaysOnline,
          'text': l.alwaysOnlineNotification,
        }),
      );
    } else if (_started) {
      _started = false;
      unawaited(_call('stop'));
    }
  }

  bool get _visible => switch (WidgetsBinding.instance.lifecycleState) {
    null || AppLifecycleState.resumed || AppLifecycleState.inactive => true,
    _ => false,
  };

  @override
  void dispose() {
    _life.dispose();
    _settings.removeListener(_update);
    _sessions?.removeListener(_update);
    _watch?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
