import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'diag_providers.dart';
import 'report.dart';

/// «Сообщить об ошибке» (requirements 8.6) over the app's log as it is
/// when the screen opens.
class ReportScreen extends ConsumerStatefulWidget {
  const ReportScreen({super.key});

  @override
  ConsumerState<ReportScreen> createState() => _ReportScreenState();
}

class _ReportScreenState extends ConsumerState<ReportScreen> {
  late final BugReportContent _content = buildReport(
    ref.read(reportInfoProvider),
    ref.read(appDiagProvider),
  );

  @override
  Widget build(BuildContext context) => BugReportScreen(
    content: _content,
    issuesUrl: issuesUrl,
    onOpenIssues: ref.watch(issuesOpenerProvider),
    onSave: ref.watch(reportSaverProvider),
  );
}
