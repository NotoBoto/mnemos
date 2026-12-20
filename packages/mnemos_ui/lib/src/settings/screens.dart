import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../widgets/banners.dart';

import '../../l10n/gen/mnemos_localizations.dart';
import 'model.dart';
import 'store.dart';

/// Opens a custom editor, an action or a screen of a setting
/// ([SettingDef.editor] or its key).
typedef SettingEditorCallback = void Function(
  BuildContext context,
  SettingDef def,
);

String categoryTitle(MnemosL10n l, SettingCategory c) => switch (c) {
  SettingCategory.appearance => l.catAppearance,
  SettingCategory.interface => l.catInterface,
  SettingCategory.photos => l.catPhotos,
  SettingCategory.photoBackup => l.catPhotoBackup,
  SettingCategory.deviceBackup => l.catDeviceBackup,
  SettingCategory.pcBackup => l.catPcBackup,
  SettingCategory.transfer => l.catTransfer,
  SettingCategory.storage => l.catStorage,
  SettingCategory.sharing => l.catSharing,
  SettingCategory.trash => l.catTrash,
  SettingCategory.security => l.catSecurity,
  SettingCategory.profiles => l.catProfiles,
  SettingCategory.devices => l.catDevices,
  SettingCategory.notifications => l.catNotifications,
  SettingCategory.window => l.catWindow,
  SettingCategory.data => l.catData,
  SettingCategory.energy => l.catEnergy,
  SettingCategory.diagnostics => l.catDiagnostics,
};

/// Settings this build shows on [store]'s platform: «скоро» only in debug
/// builds (or when [showSoon] says so).
Iterable<SettingDef> visibleSettings(SettingsStore store, {bool? showSoon}) {
  final soon = showSoon ?? !kReleaseMode;
  return store.definitions.where(
    (d) =>
        d.availableOn(store.platform, handset: store.handset) &&
        (d.ready || soon),
  );
}

/// Lower case, no-break spaces as plain ones (the strings use them for
/// typography, requirements 8.1; people type plain spaces).
String _norm(String s) => s.replaceAll('\u00a0', ' ').toLowerCase();

/// Settings whose title or description contains [query] (case ignored).
List<SettingDef> searchSettings(
  SettingsStore store,
  MnemosL10n l,
  String query, {
  bool? showSoon,
}) {
  final q = _norm(query.trim());
  if (q.isEmpty) return const [];
  return [
    for (final d in visibleSettings(store, showSoon: showSoon))
      if (_norm(d.title(l)).contains(q) ||
          (d.description != null && _norm(d.description!(l)).contains(q)))
        d,
  ];
}

/// Settings: search on top, then the list of categories.
class SettingsHomeScreen extends StatefulWidget {
  const SettingsHomeScreen({
    super.key,
    required this.store,
    required this.onOpenCategory,
    required this.onEditor,
    this.showSoon,
    this.actions,
    this.marked = const {},
  });

  final SettingsStore store;

  /// Categories with a dot: something there waits for the user (the
  /// recovery key put off with «Позже», requirements 4.1); the value is
  /// what a screen reader says of the dot.
  final Map<SettingCategory, String> marked;
  final void Function(BuildContext context, SettingCategory c) onOpenCategory;

  /// App bar actions (the app adds «О программе»).
  final List<Widget>? actions;
  final SettingEditorCallback onEditor;
  final bool? showSoon;

  @override
  State<SettingsHomeScreen> createState() => SettingsHomeScreenState();
}

class SettingsHomeScreenState extends State<SettingsHomeScreen> {
  final _query = TextEditingController();
  final searchFocus = FocusNode(debugLabel: 'settings search');

  @override
  void dispose() {
    _query.dispose();
    searchFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final store = widget.store;
    final visible = visibleSettings(store, showSoon: widget.showSoon).toList();
    final categories = [
      for (final c in SettingCategory.values)
        if (visible.any((d) => d.category == c)) c,
    ];
    return Scaffold(
      appBar: AppBar(title: Text(l.navSettings), actions: widget.actions),
      body: BannerSlot(
        child: ListenableBuilder(
          listenable: Listenable.merge([store, _query]),
          builder: (context, _) {
            final found = searchSettings(
              store,
              l,
              _query.text,
              showSoon: widget.showSoon,
            );
            final searching = _query.text.trim().isNotEmpty;
            return ListView(
              // A toast does not hide the last item (8.1).
              padding: const EdgeInsets.only(bottom: toastClearance),
              children: [
                if (store.saveFailed)
                  ListTile(
                    key: const ValueKey('settings-save-failed'),
                    leading: Icon(
                      Icons.error_outline,
                      color: Theme.of(context).colorScheme.error,
                    ),
                    title: Text(l.settingsSaveFailed),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: SearchBar(
                    key: const ValueKey('settings-search'),
                    controller: _query,
                    focusNode: searchFocus,
                    hintText: l.settingsSearch,
                    leading: const Icon(Icons.search),
                    trailing: [
                      if (searching)
                        IconButton(
                          tooltip: l.close,
                          icon: const Icon(Icons.close),
                          onPressed: _query.clear,
                        ),
                    ],
                  ),
                ),
                if (searching && found.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(24),
                    child: Center(child: Text(l.settingsNothingFound)),
                  ),
                if (searching)
                  for (final d in found)
                    SettingTile(
                      def: d,
                      store: store,
                      onEditor: widget.onEditor,
                      showCategory: true,
                    )
                else
                  for (final c in categories)
                    ListTile(
                      key: ValueKey('category-${c.id}'),
                      leading: MarkDot(
                        label: widget.marked[c],
                        child: Icon(
                          c.icon,
                          color: c.iconColor(Theme.of(context).brightness),
                        ),
                      ),
                      title: Text(categoryTitle(l, c)),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => widget.onOpenCategory(context, c),
                    ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// One category, built from the registry.
class SettingsCategoryScreen extends StatelessWidget {
  const SettingsCategoryScreen({
    super.key,
    required this.store,
    required this.category,
    required this.onEditor,
    this.showSoon,
    this.header = const [],
  });

  final SettingsStore store;
  final SettingCategory category;
  final SettingEditorCallback onEditor;
  final bool? showSoon;

  /// Shown over the settings (a notice of the app about them).
  final List<Widget> header;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final defs = visibleSettings(
      store,
      showSoon: showSoon,
    ).where((d) => d.category == category).toList();
    return Scaffold(
      appBar: AppBar(title: Text(categoryTitle(l, category))),
      body: BannerSlot(
        child: ListenableBuilder(
          listenable: store,
          builder: (context, _) => ListView(
            // A toast does not hide the last item (8.1).
            padding: const EdgeInsets.only(bottom: toastClearance),
            children: [
              ...header,
              for (final d in defs)
                SettingTile(def: d, store: store, onEditor: onEditor),
            ],
          ),
        ),
      ),
    );
  }
}

/// Changes a setting from a widget. A refusal (for example a read-only
/// profile) is shown to the user, not thrown into the widget callback.
Future<void> changeSetting(
  BuildContext context,
  SettingsStore store,
  String key,
  Object? value,
) async {
  final l = MnemosL10n.of(context);
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    await store.set(key, value);
  } on StateError {
    _failed(messenger, l);
  } on ArgumentError {
    _failed(messenger, l);
  }
}

void _failed(ScaffoldMessengerState? messenger, MnemosL10n l) {
  messenger?.replaceSnackBar(SnackBar(content: Text(l.settingsChangeFailed)));
}

/// The generic editor of one setting.
class SettingTile extends StatelessWidget {
  const SettingTile({
    super.key,
    required this.def,
    required this.store,
    required this.onEditor,
    this.showCategory = false,
  });

  final SettingDef def;
  final SettingsStore store;
  final SettingEditorCallback onEditor;
  final bool showCategory;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final scheme = Theme.of(context).colorScheme;
    final needsStorage = def.scope == SettingScope.profile && !store.hasStorage;
    final enabled = def.ready && !needsStorage && store.isEnabled(def);
    final lines = <String>[
      if (showCategory) categoryTitle(l, def.category),
      if (def.hasValue && def.kind != SettingKind.toggle) _valueText(l),
      if (def.description != null) def.description!(l),
      if (needsStorage) l.settingsNeedsStorage,
      if (!needsStorage && def.dependsOn != null && !store.isEnabled(def))
        l.settingsDependsOn(store.definition(def.dependsOn!)!.title(l)),
    ];
    final title = Row(
      children: [
        Flexible(child: Text(def.title(l))),
        if (def.synced) ...[
          const SizedBox(width: 6),
          Tooltip(
            message: l.settingsSynced,
            child: Icon(
              Icons.sync,
              size: 16,
              color: scheme.onSurfaceVariant,
              semanticLabel: l.settingsSynced,
            ),
          ),
        ],
        if (!def.ready) ...[
          const SizedBox(width: 8),
          _SoonChip(label: l.settingsSoon),
        ],
      ],
    );
    final subtitle = lines.isEmpty ? null : Text(lines.join('\n'));
    final key = ValueKey('setting-${def.key}');
    if (def.kind == SettingKind.toggle) {
      return SwitchListTile(
        key: key,
        title: title,
        subtitle: subtitle,
        value: store.value(def.key) == true,
        // A toggle with an editor (wiping after wrong tries) is changed by
        // the app, which asks first.
        onChanged: !enabled
            ? null
            : def.editor != null
            ? (_) => onEditor(context, def)
            : (v) => changeSetting(context, store, def.key, v),
      );
    }
    return ListTile(
      key: key,
      title: title,
      subtitle: subtitle,
      enabled: enabled || !def.ready,
      trailing:
          def.kind == SettingKind.screen ||
              (def.kind == SettingKind.action && def.editor == null)
          ? const Icon(Icons.chevron_right)
          : null,
      onTap: !def.ready
          ? () => _soon(context, l)
          : enabled
          ? () => _edit(context, l)
          : null,
    );
  }

  String _valueText(MnemosL10n l) {
    final v = store.value(def.key);
    return switch (def.kind) {
      SettingKind.folders =>
        (v as List).isEmpty
            ? l.settingsFoldersNone
            : l.settingsFoldersCount(v.length),
      SettingKind.text => (v as String?) ?? '',
      _ => v == null ? '' : def.labelOf(l, v),
    };
  }

  void _soon(BuildContext context, MnemosL10n l) {
    ScaffoldMessenger.maybeOf(context)
        ?.replaceSnackBar(SnackBar(content: Text(l.soonMessage)));
  }

  Future<void> _edit(BuildContext context, MnemosL10n l) async {
    if (def.editor != null ||
        def.kind == SettingKind.action ||
        def.kind == SettingKind.screen) {
      onEditor(context, def);
      return;
    }
    switch (def.kind) {
      case SettingKind.choice:
        final v = await showChoiceDialog(context, l, def, store.value(def.key));
        if (v != null && context.mounted) {
          await changeSetting(context, store, def.key, v);
        }
      case SettingKind.number:
        final v = await _numberDialog(context, l);
        if (v != null && context.mounted) {
          await changeSetting(context, store, def.key, v);
        }
      case SettingKind.time:
        final cur = (store.value(def.key)! as String).split(':');
        final t = await showTimePicker(
          context: context,
          initialTime: TimeOfDay(
            hour: int.parse(cur[0]),
            minute: int.parse(cur[1]),
          ),
        );
        if (t != null && context.mounted) {
          await changeSetting(
            context,
            store,
            def.key,
            '${t.hour.toString().padLeft(2, '0')}:'
            '${t.minute.toString().padLeft(2, '0')}',
          );
        }
      case SettingKind.text:
        final v = await _textDialog(
          context,
          l,
          store.value(def.key)! as String,
        );
        if (v != null && context.mounted) {
          await changeSetting(context, store, def.key, v);
        }
      case SettingKind.folders:
      case SettingKind.toggle:
      case SettingKind.action:
      case SettingKind.screen:
        onEditor(context, def);
    }
  }

  Future<int?> _numberDialog(BuildContext context, MnemosL10n l) {
    final range = def.max! - def.min!;
    if (range <= 20) {
      return showChoiceDialog<int>(
        context,
        l,
        def,
        store.value(def.key),
        options: [for (var i = def.min!; i <= def.max!; i++) i],
      );
    }
    return _textDialog(
      context,
      l,
      '${store.value(def.key)}',
      number: true,
    ).then((s) {
      final v = int.tryParse(s ?? '');
      return v != null && def.accepts(v) ? v : null;
    });
  }

  Future<String?> _textDialog(
    BuildContext context,
    MnemosL10n l,
    String initial, {
    bool number = false,
  }) {
    final c = TextEditingController(text: initial);
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(def.title(l)),
        content: TextField(
          controller: c,
          autofocus: true,
          keyboardType: number ? TextInputType.number : TextInputType.text,
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, c.text),
            child: Text(MaterialLocalizations.of(context).okButtonLabel),
          ),
        ],
      ),
    ).whenComplete(c.dispose);
  }
}

/// A list of options with the current one marked.
Future<T?> showChoiceDialog<T extends Object>(
  BuildContext context,
  MnemosL10n l,
  SettingDef def,
  Object? current, {
  List<T>? options,
}) {
  final opts = options ?? def.options!.cast<T>();
  return showDialog<T>(
    context: context,
    builder: (context) => SimpleDialog(
      title: Text(def.title(l)),
      children: [
        for (final o in opts)
          ListTile(
            key: ValueKey('option-$o'),
            leading: Icon(
              o == current
                  ? Icons.radio_button_checked
                  : Icons.radio_button_unchecked,
            ),
            title: Text(def.labelOf(l, o)),
            selected: o == current,
            onTap: () => Navigator.pop(context, o),
          ),
      ],
    ),
  );
}

class _SoonChip extends StatelessWidget {
  const _SoonChip({required this.label});
  final String label;

  @override
  Widget build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: s.secondaryContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall
            ?.copyWith(color: s.onSecondaryContainer),
      ),
    );
  }
}

/// A read-only list of shortcuts (category 15; changing them — stage 7b).
class HotkeysScreen extends StatelessWidget {
  const HotkeysScreen({super.key, required this.rows});

  /// (action, combo label).
  final List<(String, String)> rows;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(l.hotkeysTitle)),
      body: BannerSlot(
        child: ListView(
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(l.hotkeysNote),
            ),
            for (final (name, combo) in rows)
              ListTile(
                title: Text(name),
                trailing: Text(
                  combo,
                  style: Theme.of(context).textTheme.labelLarge,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
