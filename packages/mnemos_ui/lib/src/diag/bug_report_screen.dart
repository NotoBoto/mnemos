// «Сообщить об ошибке» (requirements 8.6): the user describes the steps,
// sees the whole report, saves or copies it and files it himself. Mnemos
// sends nothing. The screen knows nothing of the core: the report and the
// actions come from the app. Also the banner that offers the report after
// a crash of the last run.

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../l10n/gen/mnemos_localizations.dart';
import '../widgets/banners.dart';
import '../widgets/severity.dart';

/// The report without the user's steps: a header (versions, platform) and
/// the log entries, each possibly of several lines.
@immutable
final class BugReportContent {
  const BugReportContent({required this.header, required this.entries});

  final String header;
  final List<String> entries;

  /// The header and [steps], as the report starts.
  String head(String steps) {
    final s = steps.trim();
    return '$header\n\nSteps:\n${s.isEmpty ? '(not described)' : s}\n\n'
        'Log (${entries.length}):';
  }

  /// The whole report: what the screen shows is what is saved.
  String text(String steps) => [
    head(steps),
    if (entries.isEmpty) '(empty)' else ...entries,
    '',
  ].join('\n');
}

/// How saving the report file ended.
enum ReportSaved { saved, cancelled, failed }

/// Saves the report text where the user chooses.
typedef ReportSaver = Future<ReportSaved> Function(String text);

class BugReportScreen extends StatefulWidget {
  const BugReportScreen({
    super.key,
    required this.content,
    required this.issuesUrl,
    required this.onOpenIssues,
    this.onSave,
  });

  final BugReportContent content;

  /// The page where the user files the report; copied when
  /// [onOpenIssues] could not open it.
  final String issuesUrl;
  final Future<bool> Function() onOpenIssues;

  /// Null where the platform has no way to save a file: copying is left.
  final ReportSaver? onSave;

  @override
  State<BugReportScreen> createState() => _BugReportScreenState();
}

class _BugReportScreenState extends State<BugReportScreen> {
  final _steps = TextEditingController();

  @override
  void initState() {
    super.initState();
    _steps.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _steps.dispose();
    super.dispose();
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .replaceSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _copy() async {
    final l = MnemosL10n.of(context);
    await Clipboard.setData(
      ClipboardData(text: widget.content.text(_steps.text)),
    );
    _toast(l.reportCopied);
  }

  Future<void> _save() async {
    final l = MnemosL10n.of(context);
    ReportSaved r;
    try {
      r = await widget.onSave!(widget.content.text(_steps.text));
    } on Object {
      r = ReportSaved.failed;
    }
    switch (r) {
      case ReportSaved.saved:
        _toast(l.reportSaved);
      case ReportSaved.failed:
        _toast(l.reportNotSaved);
      case ReportSaved.cancelled:
        break;
    }
  }

  Future<void> _openIssues() async {
    final l = MnemosL10n.of(context);
    var opened = false;
    try {
      opened = await widget.onOpenIssues();
    } on Object {
      opened = false;
    }
    if (opened) return;
    await Clipboard.setData(ClipboardData(text: widget.issuesUrl));
    _toast(l.reportIssuesFailed);
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mono = theme.textTheme.bodySmall?.copyWith(
      fontFamily: 'monospace',
      fontFamilyFallback: const ['Consolas', 'Courier New'],
      color: scheme.onSurface,
    );
    final entries = widget.content.entries;
    // Always built, so the keyboard reaches every control; the report
    // below is built line by line: a long log is laid out only where it
    // is looked at.
    final top = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(l.reportNote),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton.icon(
            key: const ValueKey('report-issues'),
            icon: const Icon(Icons.open_in_new),
            label: Text(l.reportOpenIssues),
            onPressed: _openIssues,
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey('report-steps'),
          controller: _steps,
          minLines: 3,
          maxLines: 8,
          textCapitalization: TextCapitalization.sentences,
          decoration: InputDecoration(
            labelText: l.reportSteps,
            helperText: l.reportStepsHelp,
            helperMaxLines: 3,
            alignLabelWithHint: true,
            border: const OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 16),
        // Above the report, not under it: a long log would hide them,
        // and a toast covers the bottom of the screen.
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (widget.onSave != null)
              FilledButton.icon(
                key: const ValueKey('report-save'),
                icon: const Icon(Icons.save_alt),
                label: Text(l.reportSave),
                onPressed: _save,
              ),
            OutlinedButton.icon(
              key: const ValueKey('report-copy'),
              icon: const Icon(Icons.copy),
              label: Text(l.reportCopy),
              onPressed: _copy,
            ),
          ],
        ),
        const SizedBox(height: 24),
        Semantics(
          header: true,
          child: Text(l.reportContent, style: theme.textTheme.titleMedium),
        ),
        Text(l.reportContentNote, style: theme.textTheme.bodySmall),
        const SizedBox(height: 8),
      ],
    );
    Widget line(String text, {bool first = false, bool last = false}) =>
        Material(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.vertical(
            top: first ? const Radius.circular(12) : Radius.zero,
            bottom: last ? const Radius.circular(12) : Radius.zero,
          ),
          child: Padding(
            padding: EdgeInsets.fromLTRB(12, first ? 12 : 2, 12, last ? 12 : 2),
            child: Text(text, style: mono),
          ),
        );
    final body = entries.isEmpty ? const ['(empty)'] : entries;
    return Scaffold(
      appBar: AppBar(title: Text(l.sReportBug)),
      body: BannerSlot(
        except: const {BannerTopic.crashReport},
        child: SelectionArea(
          child: CustomScrollView(
            key: const ValueKey('report-list'),
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                sliver: SliverToBoxAdapter(child: top),
              ),
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, toastClearance),
                sliver: SliverList.builder(
                  itemCount: 1 + body.length,
                  itemBuilder: (context, i) => i == 0
                      ? line(widget.content.head(_steps.text), first: true)
                      : line(body[i - 1], last: i == body.length),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// «В прошлый раз в Mnemos произошла ошибка. Посмотреть отчёт?»: shown
/// with the other banners, blocks nothing.
class CrashOfferBanner extends StatelessWidget {
  const CrashOfferBanner({
    super.key,
    required this.onView,
    required this.onLater,
  });

  final VoidCallback onView;
  final VoidCallback onLater;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return SeverityBanner(
      severity: Severity.info,
      text: l.crashOfferText,
      actions: [
        TextButton(
          key: const ValueKey('crash-offer-later'),
          onPressed: onLater,
          child: Text(l.crashOfferLater),
        ),
        TextButton(
          key: const ValueKey('crash-offer-view'),
          onPressed: onView,
          child: Text(l.crashOfferView),
        ),
      ],
    );
  }
}
