// The bug report (requirements 8.6): versions, the platform and every
// entry of the app's log. Its labels are English: it is written for an
// issue. The user's steps are added by the screen and go nowhere else.

import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'app_diag.dart';

final class ReportInfo {
  const ReportInfo({
    required this.appVersion,
    required this.tdlibVersion,
    required this.os,
    required this.osVersion,
    required this.platform,
  });

  final String appVersion;

  /// Null: the library could not be loaded.
  final String? tdlibVersion;
  final String os;
  final String osVersion;

  /// The ABI (`windows_x64`, `android_arm64`).
  final String platform;
}

/// The report of [diag] as the screen shows and saves it.
BugReportContent buildReport(ReportInfo info, AppDiag diag) => BugReportContent(
  header: [
    'Mnemos bug report',
    'App: ${info.appVersion}',
    'TDLib: ${info.tdlibVersion ?? 'unavailable'}',
    'OS: ${info.os} ${info.osVersion}',
    'Platform: ${info.platform}',
  ].join('\n'),
  entries: [for (final e in diag.entries()) formatEntry(e)],
);

/// One log entry: the time, level and event on a line, then each field.
String formatEntry(DiagEntry e) {
  final t = DateTime.fromMillisecondsSinceEpoch(e.timeMs, isUtc: true);
  final b = StringBuffer('${t.toIso8601String()} ${e.level.name} ${e.event}');
  e.fields.forEach((k, v) {
    final lines = '$v'.split('\n');
    b.write('\n  $k: ${lines.first}');
    for (final l in lines.skip(1)) {
      b.write('\n    ${l.trimLeft()}');
    }
  });
  return b.toString();
}
