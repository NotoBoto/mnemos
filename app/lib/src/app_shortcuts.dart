// App-wide shortcuts (stage 3a: navigation and search; the full set and the
// command palette — stage 7b). Matched by physical key (INVARIANTS.md #37).

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'shell/destinations.dart';

/// Go to a section (Ctrl+1…4).
final class GoToSectionIntent extends Intent {
  const GoToSectionIntent(this.section);
  final Section section;
}

/// Open the settings (Ctrl+,).
final class OpenSettingsIntent extends Intent {
  const OpenSettingsIntent();
}

/// Focus the search of the current screen (Ctrl+F). Screens with a search
/// field handle it with their own `Actions`.
final class SearchIntent extends Intent {
  const SearchIntent();
}

/// Lock the app now (Ctrl+L; requirements 8.5).
final class LockAppIntent extends Intent {
  const LockAppIntent();
}

final Map<KeyCombo, Intent> appBindings = {
  const KeyCombo(PhysicalKeyboardKey.digit1, primary: true):
      const GoToSectionIntent(Section.photos),
  const KeyCombo(PhysicalKeyboardKey.digit2, primary: true):
      const GoToSectionIntent(Section.files),
  const KeyCombo(PhysicalKeyboardKey.digit3, primary: true):
      const GoToSectionIntent(Section.transfers),
  const KeyCombo(PhysicalKeyboardKey.digit4, primary: true):
      const GoToSectionIntent(Section.shared),
  const KeyCombo(PhysicalKeyboardKey.comma, primary: true):
      const OpenSettingsIntent(),
  const KeyCombo(PhysicalKeyboardKey.keyF, primary: true): const SearchIntent(),
  const KeyCombo(PhysicalKeyboardKey.keyL, primary: true):
      const LockAppIntent(),
};

/// Rows of «Горячие клавиши» (category 15).
List<(String, String)> hotkeyRows(MnemosL10n l, UiPlatform p) {
  String name(Intent i) => switch (i) {
    GoToSectionIntent(section: Section.photos) => l.hkGoPhotos,
    GoToSectionIntent(section: Section.files) => l.hkGoFiles,
    GoToSectionIntent(section: Section.transfers) => l.hkGoTransfers,
    GoToSectionIntent() => l.hkGoShared,
    OpenSettingsIntent() => l.hkSettings,
    SearchIntent() => l.hkSearch,
    LockAppIntent() => l.hkLock,
    CopySelectionTextIntent(collapseSelection: true) => l.hkCut,
    CopySelectionTextIntent() => l.hkCopy,
    PasteTextIntent() => l.hkPaste,
    SelectAllTextIntent() => l.hkSelectAll,
    UndoTextIntent() => l.hkUndo,
    RedoTextIntent() => l.hkRedo,
    _ => '$i',
  };
  return [
    for (final e in {...appBindings, ...textEditingBindings()}.entries)
      (name(e.value), e.key.label(p)),
  ];
}
