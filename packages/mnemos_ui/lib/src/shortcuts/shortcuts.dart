// Keyboard shortcuts by physical key (INVARIANTS.md rule 37; requirements
// 8.3): they work with any layout, Cyrillic included. Letters are never
// matched by `LogicalKeyboardKey` or by the typed character.

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../settings/model.dart';

/// A shortcut: modifiers plus a physical key. [primary] is Ctrl, or Cmd on
/// macOS.
@immutable
final class KeyCombo {
  const KeyCombo(
    this.key, {
    this.primary = false,
    this.shift = false,
    this.alt = false,
  });

  final PhysicalKeyboardKey key;
  final bool primary;
  final bool shift;
  final bool alt;

  /// Whether [event] with the modifiers now held is this combo. Only
  /// `event.physicalKey` is compared — never `logicalKey` or `character`.
  bool matches(KeyEvent event, HardwareKeyboard keyboard, UiPlatform p) {
    if (event is KeyUpEvent) return false;
    if (event.physicalKey != key) return false;
    final mac = p == UiPlatform.macos || p == UiPlatform.ios;
    final primaryHeld = mac
        ? keyboard.isMetaPressed
        : keyboard.isControlPressed;
    final otherHeld = mac ? keyboard.isControlPressed : keyboard.isMetaPressed;
    return primaryHeld == primary &&
        !otherHeld &&
        keyboard.isShiftPressed == shift &&
        keyboard.isAltPressed == alt;
  }

  /// Name for display, by the Latin layout («Ctrl+F», not «Ctrl+А»).
  String label(UiPlatform p) {
    final mac = p == UiPlatform.macos || p == UiPlatform.ios;
    return [
      if (primary) mac ? '⌘' : 'Ctrl',
      if (alt) mac ? '⌥' : 'Alt',
      if (shift) mac ? '⇧' : 'Shift',
      physicalKeyName(key),
    ].join(mac ? '' : '+');
  }

  @override
  bool operator ==(Object other) =>
      other is KeyCombo &&
      other.key == key &&
      other.primary == primary &&
      other.shift == shift &&
      other.alt == alt;

  @override
  int get hashCode => Object.hash(key, primary, shift, alt);
}

final Map<PhysicalKeyboardKey, String> _names = {
  for (final (k, n) in [
    (PhysicalKeyboardKey.keyA, 'A'),
    (PhysicalKeyboardKey.keyB, 'B'),
    (PhysicalKeyboardKey.keyC, 'C'),
    (PhysicalKeyboardKey.keyD, 'D'),
    (PhysicalKeyboardKey.keyE, 'E'),
    (PhysicalKeyboardKey.keyF, 'F'),
    (PhysicalKeyboardKey.keyG, 'G'),
    (PhysicalKeyboardKey.keyH, 'H'),
    (PhysicalKeyboardKey.keyI, 'I'),
    (PhysicalKeyboardKey.keyJ, 'J'),
    (PhysicalKeyboardKey.keyK, 'K'),
    (PhysicalKeyboardKey.keyL, 'L'),
    (PhysicalKeyboardKey.keyM, 'M'),
    (PhysicalKeyboardKey.keyN, 'N'),
    (PhysicalKeyboardKey.keyO, 'O'),
    (PhysicalKeyboardKey.keyP, 'P'),
    (PhysicalKeyboardKey.keyQ, 'Q'),
    (PhysicalKeyboardKey.keyR, 'R'),
    (PhysicalKeyboardKey.keyS, 'S'),
    (PhysicalKeyboardKey.keyT, 'T'),
    (PhysicalKeyboardKey.keyU, 'U'),
    (PhysicalKeyboardKey.keyV, 'V'),
    (PhysicalKeyboardKey.keyW, 'W'),
    (PhysicalKeyboardKey.keyX, 'X'),
    (PhysicalKeyboardKey.keyY, 'Y'),
    (PhysicalKeyboardKey.keyZ, 'Z'),
    (PhysicalKeyboardKey.digit0, '0'),
    (PhysicalKeyboardKey.digit1, '1'),
    (PhysicalKeyboardKey.digit2, '2'),
    (PhysicalKeyboardKey.digit3, '3'),
    (PhysicalKeyboardKey.digit4, '4'),
    (PhysicalKeyboardKey.digit5, '5'),
    (PhysicalKeyboardKey.digit6, '6'),
    (PhysicalKeyboardKey.digit7, '7'),
    (PhysicalKeyboardKey.digit8, '8'),
    (PhysicalKeyboardKey.digit9, '9'),
    (PhysicalKeyboardKey.comma, ','),
    (PhysicalKeyboardKey.period, '.'),
    (PhysicalKeyboardKey.slash, '/'),
    (PhysicalKeyboardKey.space, 'Space'),
    (PhysicalKeyboardKey.enter, 'Enter'),
    (PhysicalKeyboardKey.escape, 'Esc'),
    (PhysicalKeyboardKey.delete, 'Del'),
    (PhysicalKeyboardKey.backspace, 'Backspace'),
    (PhysicalKeyboardKey.tab, 'Tab'),
    (PhysicalKeyboardKey.f1, 'F1'),
    (PhysicalKeyboardKey.f2, 'F2'),
    (PhysicalKeyboardKey.f3, 'F3'),
    (PhysicalKeyboardKey.f4, 'F4'),
    (PhysicalKeyboardKey.f5, 'F5'),
    (PhysicalKeyboardKey.f6, 'F6'),
    (PhysicalKeyboardKey.f7, 'F7'),
    (PhysicalKeyboardKey.f8, 'F8'),
    (PhysicalKeyboardKey.f9, 'F9'),
    (PhysicalKeyboardKey.f10, 'F10'),
    (PhysicalKeyboardKey.f11, 'F11'),
    (PhysicalKeyboardKey.f12, 'F12'),
    (PhysicalKeyboardKey.arrowLeft, '←'),
    (PhysicalKeyboardKey.arrowRight, '→'),
    (PhysicalKeyboardKey.arrowUp, '↑'),
    (PhysicalKeyboardKey.arrowDown, '↓'),
  ])
    k: n,
};

/// Latin-layout name of a physical key.
String physicalKeyName(PhysicalKeyboardKey k) =>
    _names[k] ?? k.debugName ?? '0x${k.usbHidUsage.toRadixString(16)}';

/// Standard editing shortcuts for text fields and selectable text, by
/// physical key. Put their [PhysicalShortcuts] above `MaterialApp`: then
/// Flutter's own text shortcuts (inside `WidgetsApp`) come first and, with a
/// Latin layout (QWERTY, QWERTZ, AZERTY…), act on the labelled letter; with
/// any other layout, Cyrillic included, events fall through to this layer.
Map<KeyCombo, Intent> textEditingBindings() => {
  const KeyCombo(PhysicalKeyboardKey.keyC, primary: true):
      CopySelectionTextIntent.copy,
  const KeyCombo(PhysicalKeyboardKey.keyX, primary: true):
      const CopySelectionTextIntent.cut(SelectionChangedCause.keyboard),
  const KeyCombo(PhysicalKeyboardKey.keyV, primary: true):
      const PasteTextIntent(SelectionChangedCause.keyboard),
  const KeyCombo(PhysicalKeyboardKey.keyA, primary: true):
      const SelectAllTextIntent(SelectionChangedCause.keyboard),
  const KeyCombo(PhysicalKeyboardKey.keyZ, primary: true): const UndoTextIntent(
    SelectionChangedCause.keyboard,
  ),
  const KeyCombo(PhysicalKeyboardKey.keyZ, primary: true, shift: true):
      const RedoTextIntent(SelectionChangedCause.keyboard),
  const KeyCombo(PhysicalKeyboardKey.keyY, primary: true): const RedoTextIntent(
    SelectionChangedCause.keyboard,
  ),
};

/// Matches key events against [bindings] by physical key and invokes the
/// intent at the focused widget (or at this widget when nothing has focus).
///
/// Place it near the root, below the `Actions` of app-wide intents. Events
/// reach it only when the focused widgets did not handle them.
class PhysicalShortcuts extends StatelessWidget {
  const PhysicalShortcuts({
    super.key,
    required this.bindings,
    required this.platform,
    required this.child,
  });

  final Map<KeyCombo, Intent> bindings;
  final UiPlatform platform;
  final Widget child;

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onKeyEvent: (node, event) => handle(context, event),
    child: child,
  );

  KeyEventResult handle(BuildContext own, KeyEvent event) {
    for (final e in bindings.entries) {
      if (!e.key.matches(event, HardwareKeyboard.instance, platform)) {
        continue;
      }
      final focused = primaryFocus?.context;
      for (final ctx in [?focused, own]) {
        if (!ctx.mounted) continue;
        final action = Actions.maybeFind<Intent>(ctx, intent: e.value);
        if (action != null && action.isEnabled(e.value)) {
          Actions.invoke(ctx, e.value);
          return KeyEventResult.handled;
        }
      }
      return KeyEventResult.ignored;
    }
    return KeyEventResult.ignored;
  }
}
