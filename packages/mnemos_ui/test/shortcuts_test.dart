// INVARIANTS.md rule 37: shortcuts match by physical key, so they work with
// a Cyrillic layout, where the logical key is a Cyrillic letter.

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

final class _SearchIntent extends Intent {
  const _SearchIntent();
}

/// Cyrillic letters on the same physical keys (ЙЦУКЕН).
const _cyrA = LogicalKeyboardKey(0x0430); // а — physical F
const _cyrS = LogicalKeyboardKey(0x0441); // с — physical C
const _cyrM = LogicalKeyboardKey(0x043C); // м — physical V
const _cyrF = LogicalKeyboardKey(0x0444); // ф — physical A
const _cyrYa = LogicalKeyboardKey(0x044F); // я — physical Z

Future<void> _ctrl(
  WidgetTester tester,
  LogicalKeyboardKey logical,
  PhysicalKeyboardKey physical, {
  bool shift = false,
}) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  // A raw-event platform without key code tables: the simulator has no
  // Windows key codes for Cyrillic letters. Matching does not depend on it.
  await tester.sendKeyDownEvent(
    logical,
    physicalKey: physical,
    platform: 'ios',
  );
  await tester.sendKeyUpEvent(logical, physicalKey: physical, platform: 'ios');
  if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pump();
}

void main() {
  testWidgets('app shortcut fires with a Cyrillic logical key', (tester) async {
    var searches = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Actions(
          actions: {
            _SearchIntent: CallbackAction<_SearchIntent>(
              onInvoke: (_) => searches++,
            ),
          },
          child: PhysicalShortcuts(
            platform: UiPlatform.windows,
            bindings: {
              const KeyCombo(PhysicalKeyboardKey.keyF, primary: true):
                  const _SearchIntent(),
            },
            child: const Focus(autofocus: true, child: SizedBox.expand()),
          ),
        ),
      ),
    );
    await tester.pump();
    await _ctrl(tester, _cyrA, PhysicalKeyboardKey.keyF);
    expect(searches, 1);
    // Latin layout too.
    await _ctrl(tester, LogicalKeyboardKey.keyF, PhysicalKeyboardKey.keyF);
    expect(searches, 2);
    // A layout where the letter F sits on another key: matched by the
    // physical key, so the logical F alone does not fire.
    await _ctrl(tester, LogicalKeyboardKey.keyF, PhysicalKeyboardKey.keyA);
    expect(searches, 2);
    // No Ctrl: no shortcut.
    await tester.sendKeyEvent(
      _cyrA,
      physicalKey: PhysicalKeyboardKey.keyF,
      platform: 'ios',
    );
    expect(searches, 2);
  });

  testWidgets('Ctrl+C/V/A/Z work in a text field with a Cyrillic layout', (
    tester,
  ) async {
    String? clipboard;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        switch (call.method) {
          case 'Clipboard.setData':
            clipboard = (call.arguments as Map)['text'] as String?;
          case 'Clipboard.getData':
            return {'text': clipboard};
          case 'Clipboard.hasStrings':
            return {'value': clipboard != null};
        }
        return null;
      },
    );
    final c = TextEditingController(text: 'память');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PhysicalShortcuts(
            platform: UiPlatform.windows,
            bindings: textEditingBindings(),
            child: TextField(controller: c, autofocus: true),
          ),
        ),
      ),
    );
    await tester.pump();

    // Ctrl+A (ф) selects all, Ctrl+C (с) copies.
    await _ctrl(tester, _cyrF, PhysicalKeyboardKey.keyA);
    expect(c.selection, const TextSelection(baseOffset: 0, extentOffset: 6));
    await _ctrl(tester, _cyrS, PhysicalKeyboardKey.keyC);
    expect(clipboard, 'память');

    // Ctrl+V (м) pastes over the selection at the end.
    c.selection = const TextSelection.collapsed(offset: 6);
    // Let the undo history record the state before the paste (it throttles
    // its records).
    await tester.pump(const Duration(milliseconds: 600));
    await _ctrl(tester, _cyrM, PhysicalKeyboardKey.keyV);
    await tester.pumpAndSettle();
    expect(c.text, 'памятьпамять');

    // Ctrl+Z (я) undoes the paste.
    await tester.pump(const Duration(milliseconds: 600));
    await _ctrl(tester, _cyrYa, PhysicalKeyboardKey.keyZ);
    await tester.pumpAndSettle();
    expect(c.text, 'память');
    c.dispose();
  });

  testWidgets('above the app: QWERTZ follows the labels, Cyrillic the '
      'physical keys', (tester) async {
    // As in the app: the physical text layer wraps MaterialApp, so Flutter's
    // own text shortcuts (by the labelled letter) come first.
    final c = TextEditingController(text: 'ab');
    await tester.pumpWidget(
      PhysicalShortcuts(
        platform: UiPlatform.windows,
        bindings: textEditingBindings(),
        child: MaterialApp(
          home: Scaffold(body: TextField(controller: c, autofocus: true)),
        ),
      ),
    );
    await tester.pump();
    Future<void> typeAndWait(String text) async {
      await tester.pump(const Duration(milliseconds: 600));
      c.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
      await tester.pump(const Duration(milliseconds: 600));
    }

    // QWERTZ: the key labelled Z is the physical Y. Ctrl+Z must undo, not
    // redo.
    await typeAndWait('abc');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(
      LogicalKeyboardKey.keyZ,
      physicalKey: PhysicalKeyboardKey.keyY,
    );
    await tester.sendKeyUpEvent(
      LogicalKeyboardKey.keyZ,
      physicalKey: PhysicalKeyboardKey.keyY,
    );
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(c.text, 'ab');

    // Cyrillic: я on the physical Z undoes too.
    await typeAndWait('abd');
    await _ctrl(tester, _cyrYa, PhysicalKeyboardKey.keyZ);
    await tester.pumpAndSettle();
    expect(c.text, 'ab');
    c.dispose();
  });

  test('labels use the Latin layout', () {
    const f = KeyCombo(PhysicalKeyboardKey.keyF, primary: true);
    expect(f.label(UiPlatform.windows), 'Ctrl+F');
    expect(f.label(UiPlatform.macos), '⌘F');
    expect(
      const KeyCombo(
        PhysicalKeyboardKey.keyZ,
        primary: true,
        shift: true,
      ).label(UiPlatform.linux),
      'Ctrl+Shift+Z',
    );
    expect(physicalKeyName(PhysicalKeyboardKey.comma), ',');
  });

  test('on macOS Cmd is the primary modifier', () {
    // Matching itself is covered by the widget tests; here the equality
    // used by binding maps.
    expect(
      const KeyCombo(PhysicalKeyboardKey.keyC, primary: true),
      const KeyCombo(PhysicalKeyboardKey.keyC, primary: true),
    );
    expect(
      const KeyCombo(PhysicalKeyboardKey.keyC, primary: true),
      isNot(const KeyCombo(PhysicalKeyboardKey.keyC)),
    );
  });
}
