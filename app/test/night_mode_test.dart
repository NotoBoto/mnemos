// Decision 5 of 19.12.2026 (requirements 8.2, «Системные панели»): Android
// 13+ is told the theme mode chosen in Mnemos; sent on a change only
// (review A of PR 112, М3).

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/lock/lock_screen.dart' show windowChannel;
import 'package:mnemos/src/system_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('NightMode.sync: the mode goes to Android once per change', () async {
    final calls = <Object?>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(windowChannel, (call) async {
          if (call.method == 'setNightMode') calls.add(call.arguments);
          return null;
        });
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      NightMode.sync('dark');
      NightMode.sync('dark');
      NightMode.sync('light');
      NightMode.sync('system');
      await Future<void>.delayed(Duration.zero);
      expect(calls, ['dark', 'light', 'system']);
    } finally {
      debugDefaultTargetPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(windowChannel, null);
    }
  });

  test('NightMode.sync: nothing sent off Android', () async {
    final calls = <Object?>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(windowChannel, (call) async {
          calls.add(call.method);
          return null;
        });
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      NightMode.sync('dark');
      await Future<void>.delayed(Duration.zero);
      expect(calls, isEmpty);
    } finally {
      debugDefaultTargetPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(windowChannel, null);
    }
  });
}
