import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../core/always_online.dart';
import '../lock/app_lock_screen.dart';
import '../lock/outside_app.dart';

/// Custom editors, actions and screens of settings ([SettingDef.editor]).
void openSettingEditor(
  BuildContext context,
  SettingDef def,
  SettingsStore store,
) {
  switch (def.editor ?? def.key) {
    case 'theme_picker':
      context.go('/more/settings/theme');
    case 'hotkeys':
      context.go('/more/settings/hotkeys');
    case 'app_lock':
      context.go('/more/settings/app-lock');
    case 'change_password':
      context.go('/more/settings/change-password');
    case 'new_recovery_key':
      context.go('/more/settings/new-recovery-key');
    case 'verify_recovery_key':
      context.go('/more/settings/verify-recovery-key');
    case 'rotate_main_key':
      // A change already started shows its progress.
      context.go('/more/settings/rotate-key');
    case 'wipe_after_failures':
      editWipeSetting(context);
    case 'settings_export':
      showDialog<void>(
        context: context,
        builder: (_) => ExportSettingsDialog(store: store),
      );
    case 'settings_import':
      showDialog<void>(
        context: context,
        builder: (_) => ImportSettingsDialog(store: store),
      );
    case 'settings_reset':
      _confirmReset(context, store);
    case 'always_online':
      toggleAlwaysOnline(context, store);
    case 'reset_dont_ask':
      final done = MnemosL10n.of(context).askAgainDone;
      store.askAgain();
      ScaffoldMessenger.of(context)
          .replaceSnackBar(SnackBar(content: Text(done)));
    case 'report_bug':
      context.go('/more/report');
    default:
      final l = MnemosL10n.of(context);
      ScaffoldMessenger.of(context)
          .replaceSnackBar(SnackBar(content: Text(l.soonMessage)));
  }
}

Future<void> _confirmReset(BuildContext context, SettingsStore store) async {
  final l = MnemosL10n.of(context);
  final messenger = ScaffoldMessenger.of(context);
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(l.settingsResetTitle),
      content: Text(l.settingsResetBody),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text(l.cancel),
        ),
        TextButton(
          key: const ValueKey('reset-confirm'),
          onPressed: () => Navigator.pop(context, true),
          child: Text(l.settingsReset),
        ),
      ],
    ),
  );
  if (ok != true) return;
  await store.resetAll();
  messenger.replaceSnackBar(SnackBar(content: Text(l.settingsResetDone)));
}

bool get _canSaveFile =>
    Platform.isWindows || Platform.isLinux || Platform.isMacOS;

/// Shows the exported JSON; copy it or (on a PC) save a file.
class ExportSettingsDialog extends StatelessWidget {
  const ExportSettingsDialog({super.key, required this.store});

  final SettingsStore store;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final text = const JsonEncoder.withIndent('  ').convert(store.exportJson());
    final messenger = ScaffoldMessenger.of(context);
    return AlertDialog(
      title: Text(l.settingsExportTitle),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: SelectableText(
            text,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: text));
            messenger.replaceSnackBar(
              SnackBar(content: Text(l.settingsExportCopied)),
            );
          },
          child: Text(l.settingsExportCopy),
        ),
        if (_canSaveFile)
          TextButton(
            onPressed: () async {
              final where = await OutsideApp.run(
                () => getSaveLocation(
                  suggestedName: 'mnemos-settings.json',
                  acceptedTypeGroups: const [
                    XTypeGroup(label: 'JSON', extensions: ['json']),
                  ],
                ),
              );
              if (where == null) return;
              var saved = true;
              try {
                await File(where.path).writeAsString(text, flush: true);
              } on FileSystemException {
                saved = false; // read-only place, no space, locked file
              }
              messenger.replaceSnackBar(
                SnackBar(
                  content: Text(
                    saved ? l.settingsExportSaved : l.settingsExportNotSaved,
                  ),
                ),
              );
            },
            child: Text(l.settingsExportSave),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l.close),
        ),
      ],
    );
  }
}

/// Paste JSON or open a file, then import (unknown and bad values are
/// skipped and counted).
class ImportSettingsDialog extends StatefulWidget {
  const ImportSettingsDialog({super.key, required this.store});

  final SettingsStore store;

  @override
  State<ImportSettingsDialog> createState() => _ImportSettingsDialogState();
}

class _ImportSettingsDialogState extends State<ImportSettingsDialog> {
  final _text = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    final f = await OutsideApp.run(
      () => openFile(
        acceptedTypeGroups: const [
          XTypeGroup(label: 'JSON', extensions: ['json']),
        ],
      ),
    );
    if (f == null) return;
    try {
      _text.text = await f.readAsString();
      setState(() => _error = null);
    } on Exception {
      // Not UTF-8 text, unreadable or gone: not a settings file.
      if (mounted) {
        setState(() => _error = MnemosL10n.of(context).settingsImportBad);
      }
    }
  }

  Future<void> _import() async {
    final l = MnemosL10n.of(context);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final json = jsonDecode(_text.text);
      if (json is! Map<String, Object?>) throw const FormatException();
      final r = await widget.store.importJson(json);
      if (!mounted) return;
      Navigator.pop(context);
      messenger.replaceSnackBar(
        SnackBar(
          content: Text(l.settingsImportDone(r.applied, r.skipped.length)),
        ),
      );
    } on FormatException {
      setState(() => _error = l.settingsImportBad);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return AlertDialog(
      title: Text(l.settingsImportTitle),
      content: SizedBox(
        width: 480,
        child: LiveRegion.field(
          text: _error,
          child: TextField(
            key: const ValueKey('import-text'),
            controller: _text,
            maxLines: 10,
            minLines: 4,
            decoration: InputDecoration(
              hintText: l.settingsImportPaste,
              errorText: _error,
              border: const OutlineInputBorder(),
            ),
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: _open, child: Text(l.settingsImportOpen)),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l.cancel),
        ),
        FilledButton(
          key: const ValueKey('import-apply'),
          onPressed: _import,
          child: Text(l.settingsImportApply),
        ),
      ],
    );
  }
}
