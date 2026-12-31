import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'diag_providers.dart';
import 'report.dart';

/// «Сообщить об ошибке» (requirements 8.6) over the app's log and the
/// open profiles' logs as they are when the screen opens.
class ReportScreen extends ConsumerStatefulWidget {
  const ReportScreen({super.key});

  @override
  ConsumerState<ReportScreen> createState() => _ReportScreenState();
}

class _ReportScreenState extends ConsumerState<ReportScreen> {
  late final List<String> _entries = buildReport(
    ref.read(reportInfoProvider),
    ref.read(appDiagProvider),
    ref.read(profileLogsProvider)(),
  ).entries;

  // The header is watched: Android's version comes from the native side
  // a moment after the first frame.
  @override
  Widget build(BuildContext context) => BugReportScreen(
    content: BugReportContent(
      header: reportHeader(ref.watch(reportInfoProvider)),
      entries: _entries,
    ),
    issuesUrl: issuesUrl,
    onOpenIssues: ref.watch(issuesOpenerProvider),
    onSave: ref.watch(reportSaverProvider),
  );
}
