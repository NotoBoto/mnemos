import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

Map<String, Object?> _arb(String lang) =>
    jsonDecode(File('lib/l10n/app_$lang.arb').readAsStringSync())
        as Map<String, Object?>;

void main() {
  final ru = lookupMnemosL10n(const Locale('ru'));
  final en = lookupMnemosL10n(const Locale('en'));

  test('both ARB files have the same messages, none empty', () {
    final r = _arb('ru');
    final e = _arb('en');
    Set<String> keys(Map<String, Object?> m) =>
        m.keys.where((k) => !k.startsWith('@')).toSet();
    expect(keys(e), keys(r));
    for (final m in [r, e]) {
      for (final k in keys(m)) {
        expect((m[k]! as String).trim(), isNotEmpty, reason: k);
      }
    }
  });

  test('keys are unique and snake_case', () {
    final keys = settingsRegistry.map((d) => d.key).toList();
    expect(keys.toSet(), hasLength(keys.length));
    for (final k in keys) {
      expect(RegExp(r'^[a-z][a-z0-9_]*$').hasMatch(k), isTrue, reason: k);
    }
  });

  test('every category of section 9 has settings', () {
    expect(SettingCategory.values, hasLength(18));
    for (final c in SettingCategory.values) {
      expect(settingsOf(c), isNotEmpty, reason: c.id);
    }
  });

  test('every setting has a translation in both languages and a valid '
      'default', () {
    for (final d in settingsRegistry) {
      for (final l in [ru, en]) {
        expect(d.title(l).trim(), isNotEmpty, reason: d.key);
        if (d.description != null) {
          expect(d.description!(l).trim(), isNotEmpty, reason: d.key);
        }
        for (final o in d.options ?? const <Object>[]) {
          expect(d.labelOf(l, o).trim(), isNotEmpty, reason: '${d.key}=$o');
        }
      }
      if (d.hasValue) {
        expect(
          d.accepts(d.defaultValue),
          isTrue,
          reason: '${d.key}: default ${d.defaultValue}',
        );
      } else {
        expect(d.defaultValue, isNull, reason: d.key);
        expect(d.scope, SettingScope.device, reason: d.key);
      }
      if (d.dependsOn != null) {
        expect(settingByKey(d.dependsOn!), isNotNull, reason: d.key);
        expect(d.enabledWhen, isNotNull, reason: d.key);
      }
    }
  });

  test('Russian and English titles differ where words are translated', () {
    // Guards against copying one language into the other by mistake.
    final same = [
      for (final d in settingsRegistry)
        if (d.title(ru) == d.title(en)) d.key,
    ];
    expect(same, ['device_backup_sms']);
  });

  test('SYNC-8-b: trash term offers exactly the allowed values', () {
    final d = settingByKey('trash_days')!;
    expect(d.scope, SettingScope.profile);
    expect(d.defaultValue, 30);
    expect(d.options!.toSet(), {7, 30, 60, 90, 0});
    expect(d.labelOf(ru, 0), 'Не очищать');
    expect(d.labelOf(ru, 30), '30\u00a0дней');
    expect(d.labelOf(en, 7), '7\u00a0days');
  });

  test('conflict setting matches what the core reads (5.4)', () {
    final d = settingByKey('conflicts')!;
    expect(d.scope, SettingScope.profile);
    expect(d.options, ['ask', 'copy', 'last']);
    expect(d.defaultValue, 'ask');
  });

  test('maintenance schedule: 0 means only by hand', () {
    final d = settingByKey('integrity_every_days')!;
    expect(d.defaultValue, 7);
    expect(d.labelOf(ru, 0), 'Только вручную');
    expect(settingByKey('compact_yearly')!.defaultValue, true);
  });

  test('synced settings are the ones of INDEX_SYNC_SPEC.md section 8', () {
    final app = [
      for (final d in settingsRegistry)
        if (d.scope == SettingScope.app) d.key,
    ];
    expect(app, ['theme', 'language']);
  });

  test('platform marks', () {
    final amoled = settingByKey('amoled')!;
    final dynamic = settingByKey('dynamic_color')!;
    final tray = settingByKey('close_to_tray')!;
    final backup = settingByKey('backup_enabled')!;
    expect(amoled.availableOn(UiPlatform.windows), isTrue);
    expect(dynamic.availableOn(UiPlatform.android), isTrue);
    expect(dynamic.availableOn(UiPlatform.ios), isFalse);
    expect(tray.availableOn(UiPlatform.linux), isTrue);
    expect(tray.availableOn(UiPlatform.android), isFalse);
    expect(backup.availableOn(UiPlatform.ios), isTrue);
    expect(backup.availableOn(UiPlatform.windows), isFalse);
  });

  test('Lost and found and conflict copy are localized', () {
    expect(ru.lostFolderName, 'Потерянные');
    expect(en.lostFolderName, 'Lost and found');
    expect(en.conflictCopyOf('a.txt'), contains('a.txt'));
  });

  test('lock defaults from the designer review (requirements 8.5)', () {
    SettingDef def(String k) => settingsRegistry.firstWhere((d) => d.key == k);
    expect(def('auto_lock_minutes').defaultValue, 1);
    final idle = def('idle_lock_minutes');
    expect(idle.defaultValue, 5);
    expect(idle.options, [1, 5, 10, 15, 30, 0]);
    expect(idle.platforms, {PlatformMark.desktop});
    expect(def('secure_screen').defaultValue, false);
  });
}
