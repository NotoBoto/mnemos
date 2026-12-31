// The bug report (requirements 8.6): versions, the platform and every
// entry of the app's log. Its labels are English: it is written for an
// issue. The user's steps are added by the screen and go nowhere else.

import 'package:flutter/foundation.dart' show mergeSort;
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'app_diag.dart';

final class ReportInfo {
  const ReportInfo({
    required this.appVersion,
    required this.tdlibVersion,
    required this.os,
    required this.platform,
  });

  final String appVersion;

  /// Null: the library could not be loaded.
  final String? tdlibVersion;

  /// The system and its version as [describeOs] words them.
  final String os;

  /// The ABI (`windows_x64`, `android_arm64`).
  final String platform;
}

/// Android's own version: the release («16») and the API level. Dart's
/// `Platform.operatingSystemVersion` is only the firmware's build id there.
final class AndroidVersion {
  const AndroidVersion({required this.release, required this.sdk});

  final String release;
  final int sdk;

  static final _release = RegExp(r'^[0-9A-Za-z][0-9A-Za-z. ]{0,19}$');

  /// The answer of `osVersion` of the diag channel; null when it is not a
  /// short version and a level (the header is not scrubbed, so nothing
  /// else may pass).
  static AndroidVersion? parse(Object? answer) {
    if (answer is! Map) return null;
    final release = answer['release'];
    final sdk = answer['sdk'];
    if (release is! String || !_release.hasMatch(release)) return null;
    if (sdk is! int || sdk < 1 || sdk > 9999) return null;
    return AndroidVersion(release: release, sdk: sdk);
  }
}

final _windowsBuild = RegExp(r'\(Build (\d+)\)');

/// The OS line of the report from Dart's `Platform.operatingSystem` and
/// `operatingSystemVersion`: «Android 16 (SDK 36), build BP2A…»,
/// «Windows 11 Pro 10.0 (Build 22631)». [android] is null when the
/// native side did not answer; other systems stay as Dart names them.
String describeOs(String name, String version, {AndroidVersion? android}) {
  final v = version.replaceAll(RegExp(r'\s+'), ' ').trim();
  switch (name) {
    case 'android':
      final build = v.isEmpty ? '' : ', build $v';
      return android == null
          ? 'Android (version unknown)$build'
          : 'Android ${android.release} (SDK ${android.sdk})$build';
    case 'windows':
      // «"Windows 10 Pro" 10.0 (Build 19045)»; Windows 11 still calls
      // itself Windows 10 there and differs by the build only.
      var text = v.replaceAll('"', '');
      final build = int.tryParse(_windowsBuild.firstMatch(text)?[1] ?? '');
      if (build != null && build >= 22000) {
        text = text.replaceFirst('Windows 10', 'Windows 11');
      }
      return text.startsWith('Windows') ? text : 'Windows $text'.trim();
    default:
      return '$name $v'.trim();
  }
}

/// The report as the screen shows and saves it: the entries of the app's
/// log [diag] and of the open [profiles]' logs, by time. A profile is only
/// a number here (`[profile 1]`), in the order given.
BugReportContent buildReport(
  ReportInfo info,
  AppDiag diag, [
  List<DiagLog> profiles = const [],
]) {
  final all = [
    for (final e in diag.entries()) (e, ''),
    for (final (i, log) in profiles.indexed)
      for (final e in log.entries()) (e, '[profile ${i + 1}] '),
  ];
  // Stable: entries of one time stay in the order they were written.
  mergeSort(all, compare: (a, b) => a.$1.timeMs.compareTo(b.$1.timeMs));
  return BugReportContent(
    header: reportHeader(info),
    entries: [for (final (e, source) in all) formatEntry(e, source)],
  );
}

/// The first lines of the report.
String reportHeader(ReportInfo info) => [
  'Mnemos bug report',
  'App: ${info.appVersion}',
  'TDLib: ${info.tdlibVersion ?? 'unavailable'}',
  'OS: ${info.os}',
  'Platform: ${info.platform}',
].join('\n');

/// One log entry: the time, level, [source] and event on a line, then each
/// field.
String formatEntry(DiagEntry e, [String source = '']) {
  final t = DateTime.fromMillisecondsSinceEpoch(e.timeMs, isUtc: true);
  final b = StringBuffer(
    '${t.toIso8601String()} ${e.level.name} $source${e.event}',
  );
  e.fields.forEach((k, v) {
    final lines = '$v'.split('\n');
    b.write('\n  $k: ${lines.first}');
    for (final l in lines.skip(1)) {
      b.write('\n    ${l.trimLeft()}');
    }
  });
  return b.toString();
}
