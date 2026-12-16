// One way to show help (requirements 8.1, designer's review 16.12.2026):
// short help is a bottom sheet no longer than the screen; a separate page
// only when there are actions or the text needs scrolling.

import 'package:material_ui/material_ui.dart';

import '../../l10n/gen/mnemos_localizations.dart';

/// Shows [title] and [paragraphs] in a bottom sheet; [links] go under the
/// text (each one opens its own short screen or sheet).
Future<void> showHelpSheet(
  BuildContext context, {
  required String title,
  required List<String> paragraphs,
  List<Widget> links = const [],
}) => showModalBottomSheet<void>(
  context: context,
  showDragHandle: true,
  // Never longer than the screen (a page is for long help).
  isScrollControlled: true,
  constraints: BoxConstraints(
    maxHeight: MediaQuery.sizeOf(context).height * 0.9,
    maxWidth: 640,
  ),
  builder: (context) =>
      HelpSheet(title: title, paragraphs: paragraphs, links: links),
);

class HelpSheet extends StatelessWidget {
  const HelpSheet({
    super.key,
    required this.title,
    required this.paragraphs,
    this.links = const [],
  });

  final String title;
  final List<String> paragraphs;
  final List<Widget> links;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final t = Theme.of(context).textTheme;
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(header: true, child: Text(title, style: t.titleLarge)),
            for (final p in paragraphs) ...[
              const SizedBox(height: 12),
              Text(p, style: t.bodyMedium),
            ],
            if (links.isNotEmpty) ...[const SizedBox(height: 8), ...links],
            const SizedBox(height: 8),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton(
                key: const ValueKey('help-close'),
                onPressed: () => Navigator.of(context).pop(),
                child: Text(l.close),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
