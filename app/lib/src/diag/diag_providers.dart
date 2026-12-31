// Providers of the app's diagnostic log, the offer after a crash and the
// bug report (requirements 8.6; docs/ARCHITECTURE.md, sections 6 and 10).

import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mnemos_core/mnemos_core.dart' show DiagLog;
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/core_providers.dart';
import '../lock/outside_app.dart';
import '../lock/profile_lock.dart' show profileLocksProvider;
import '../providers.dart';
import '../version.dart';
import 'app_diag.dart';
import 'crash_intake.dart';
import 'report.dart';

/// The app's log. `main` gives the one it opened on disk; without that
/// (tests) the entries stay in memory.
final appDiagProvider = Provider<AppDiag>((ref) {
  final d = AppDiag();
  ref.onDispose(d.dispose);
  return d;
});

/// The logs of the profiles open now; one behind its own lock, or whose lock
/// is not known, is not read. Nothing is opened for it.
final profileLogsProvider = Provider<List<DiagLog> Function()>(
  (ref) => () {
    if (!ref.read(sessionsProvider.exists)) return const [];
    final open = ref.read(sessionsProvider).value?.open;
    if (open == null || open.isEmpty) return const [];
    final locks = ref.read(profileLocksProvider).value;
    if (locks == null) return const [];
    return [
      for (final o in open)
        if (locks.known(o.record.id) && !locks.locked(o.record.id))
          ?o.profile.log,
    ];
  },
);

/// The last run ended with an error and the report was not looked at yet.
/// Shown only while «Предлагать отчёт после сбоя» is on.
class CrashOffer extends Notifier<bool> {
  bool _found = false;
  bool _last = false;

  @override
  bool build() {
    final store = ref.watch(settingsStoreProvider);
    // The store may tell of a change while another provider is being
    // built or disposed, when no state may be set: set a moment later.
    void sync() {
      if (_shown(store) == _last) return;
      Future.microtask(() {
        if (ref.mounted) _set(_shown(store));
      });
    }

    store.addListener(sync);
    ref.onDispose(() => store.removeListener(sync));
    return _last = _shown(store);
  }

  bool _shown(SettingsStore store) =>
      _found && store.value('offer_report_after_crash') == true;

  void _set(bool shown) {
    _last = shown;
    state = shown;
  }

  /// A crash of the last run was found at this start.
  void found() {
    _found = true;
    _set(_shown(ref.read(settingsStoreProvider)));
  }

  /// «Не сейчас», or the report was opened: nothing until the next crash.
  void dismiss() {
    _found = false;
    _set(false);
  }
}

final crashOfferProvider = NotifierProvider<CrashOffer, bool>(CrashOffer.new);

/// TDLib's version for the report, or null when the library is not there.
final tdlibVersionProvider = Provider<String?>((ref) {
  try {
    final td = ref.watch(tdJsonProvider);
    return '${td.version()} (${td.commitHash().substring(0, 7)})';
  } on Object {
    return null;
  }
});

/// Android's release and API level from the diag channel; null when the
/// native side does not answer (an old build, a test).
Future<AndroidVersion?> fetchAndroidVersion([
  MethodChannel channel = CrashIntake.diagChannel,
]) async {
  try {
    return AndroidVersion.parse(
      await channel.invokeMethod<Object?>('osVersion'),
    );
  } on PlatformException {
    return null;
  } on MissingPluginException {
    return null;
  }
}

/// Null on other systems and until Android has answered.
final androidVersionProvider = FutureProvider<AndroidVersion?>(
  (ref) async => Platform.isAndroid ? fetchAndroidVersion() : null,
);

/// The system's name and version as Dart gives them.
final hostOsProvider = Provider<({String name, String version})>(
  (ref) => (
    name: Platform.operatingSystem,
    version: Platform.operatingSystemVersion,
  ),
);

/// What the report says about the app and the device.
final reportInfoProvider = Provider<ReportInfo>(
  (ref) => ReportInfo(
    appVersion: kReleaseMode ? appVersion : '$appVersion (not release)',
    tdlibVersion: ref.watch(tdlibVersionProvider),
    os: describeOs(
      ref.watch(hostOsProvider).name,
      ref.watch(hostOsProvider).version,
      android: ref.watch(androidVersionProvider).value,
    ),
    platform: '${Abi.current()}',
  ),
);

/// Where the report file can be saved: a PC's save dialog, Android's
/// document picker.
final reportSaverProvider = Provider<ReportSaver?>((ref) {
  final platform = ref.watch(platformProvider);
  if (platform.isDesktop) return saveReportWithDialog;
  if (platform == UiPlatform.android) return saveReportOnAndroid;
  return null;
});

const _reportFileName = 'mnemos-report.txt';

Future<ReportSaved> saveReportWithDialog(String text) async {
  final where = await OutsideApp.run(
    () => getSaveLocation(
      suggestedName: _reportFileName,
      acceptedTypeGroups: const [
        XTypeGroup(label: 'Text', extensions: ['txt']),
      ],
    ),
  );
  if (where == null) return ReportSaved.cancelled;
  return writeReportFile(where.path, text);
}

Future<ReportSaved> writeReportFile(String path, String text) async {
  try {
    await File(path).writeAsString(text, flush: true);
    return ReportSaved.saved;
  } on FileSystemException {
    return ReportSaved.failed; // read-only place, no space, locked file
  }
}

Future<ReportSaved> saveReportOnAndroid(String text) async {
  try {
    final r = await OutsideApp.run(
      () => CrashIntake.diagChannel.invokeMethod<String>('saveText', {
        'name': _reportFileName,
        'text': text,
      }),
    );
    return switch (r) {
      'saved' => ReportSaved.saved,
      'cancelled' => ReportSaved.cancelled,
      _ => ReportSaved.failed,
    };
  } on Object {
    return ReportSaved.failed;
  }
}

/// The page where the user files the report himself.
const issuesUrl = 'https://github.com/NotoBoto/mnemos/issues';

/// Opens [issuesUrl] in the browser; false when that did not work.
final issuesOpenerProvider = Provider<Future<bool> Function()>(
  (ref) => () async {
    try {
      return await launchUrl(
        Uri.parse(issuesUrl),
        mode: LaunchMode.externalApplication,
      );
    } on Object {
      return false;
    }
  },
);
