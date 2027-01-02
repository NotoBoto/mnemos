// The warning before something that costs battery or traffic (requirements
// 3.7; docs/ARCHITECTURE.md, section 10, «CostWarning»). Laid out as the
// mockup «Синхронизировать сейчас?» (design package 3).

import 'package:material_ui/material_ui.dart';

import '../../l10n/gen/mnemos_localizations.dart';
import '../settings/store.dart';

/// Asks before a costly change; true: go on. Without a dialog when the
/// warnings are off (`cost_warnings`) or this one was ticked «Больше не
/// спрашивать» ([SettingsStore.asks]). The tick counts only with a yes.
Future<bool> confirmCost(
  BuildContext context,
  SettingsStore store, {
  required String id,
  required String title,
  required String body,
  required List<(IconData, String)> costs,
  required String action,
}) async {
  if (store.value('cost_warnings') != true || !store.asks(id)) return true;
  final dontAsk = await showDialog<bool>(
    context: context,
    builder: (_) =>
        CostWarning(title: title, body: body, costs: costs, action: action),
  );
  if (dontAsk == null) return false;
  if (dontAsk) await store.stopAsking(id);
  return true;
}

/// The dialog of [confirmCost]. Pops whether «Больше не спрашивать» was
/// ticked, or null when the user said no.
class CostWarning extends StatefulWidget {
  const CostWarning({
    super.key,
    required this.title,
    required this.body,
    required this.costs,
    required this.action,
  });

  final String title;
  final String body;

  /// What it costs, a line each.
  final List<(IconData, String)> costs;

  /// The label of the button that goes on.
  final String action;

  @override
  State<CostWarning> createState() => _CostWarningState();
}

class _CostWarningState extends State<CostWarning> {
  bool _dontAsk = false;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return AlertDialog(
      // A large font on a small screen: everything can be reached.
      scrollable: true,
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(widget.body),
          const SizedBox(height: 8),
          for (final (icon, text) in widget.costs)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(icon, size: 20),
                  const SizedBox(width: 12),
                  Expanded(child: Text(text)),
                ],
              ),
            ),
          CheckboxListTile(
            key: const ValueKey('cost-dont-ask'),
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: _dontAsk,
            onChanged: (v) => setState(() => _dontAsk = v!),
            title: Text(
              l.cwDontAsk,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          key: const ValueKey('cost-cancel'),
          onPressed: () => Navigator.pop(context),
          child: Text(l.cancel),
        ),
        TextButton(
          key: const ValueKey('cost-confirm'),
          onPressed: () => Navigator.pop(context, _dontAsk),
          child: Text(widget.action),
        ),
      ],
    );
  }
}
