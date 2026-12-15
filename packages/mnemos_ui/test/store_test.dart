import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

/// A profile's synced settings in memory (`setting.set`).
final class FakeSynced implements StorageSettings {
  final Map<String, Map<String, Object?>> data = {'app': {}, 'profile': {}};
  final List<(String, String, Object?)> writes = [];

  @override
  Map<String, Object?> all(String scope) => Map.of(data[scope]!);

  @override
  Future<void> write(String scope, String key, Object? value) async {
    writes.add((scope, key, value));
    if (value == null) {
      data[scope]!.remove(key);
    } else {
      data[scope]![key] = value;
    }
  }
}

void main() {
  late MemorySettingsFile file;
  late SettingsStore store;

  setUp(() async {
    file = MemorySettingsFile();
    store = SettingsStore(file);
    await store.load();
  });

  test('defaults without a file', () {
    expect(store.value('theme_mode'), 'system');
    expect(store.value('theme'), 'mnemosyne');
    expect(store.value('text_scale'), 100);
    expect(store.value('trash_days'), 30);
    expect(store.isSet('theme_mode'), isFalse);
  });

  test('device value is saved to the file and read back', () async {
    await store.set('theme_mode', 'dark');
    expect(store.value('theme_mode'), 'dark');
    final again = SettingsStore(file);
    await again.load();
    expect(again.value('theme_mode'), 'dark');
  });

  test('the default is stored as not set', () async {
    await store.set('theme_mode', 'dark');
    await store.set('theme_mode', 'system');
    expect(store.isSet('theme_mode'), isFalse);
    expect((file.data!['device']! as Map).containsKey('theme_mode'), isFalse);
  });

  test('bad values are refused; bad stored values read as default', () async {
    expect(() => store.set('theme_mode', 'purple'), throwsArgumentError);
    expect(() => store.set('text_scale', '100'), throwsArgumentError);
    expect(() => store.set('nope', 1), throwsArgumentError);
    file.data = {
      'device': {'theme_mode': 'purple', 'text_scale': 115, 'amoled': 'yes'},
      'app': {'theme': 'zeus'},
    };
    await store.load();
    expect(store.value('theme_mode'), 'system');
    expect(store.value('text_scale'), 115);
    expect(store.value('amoled'), false);
    expect(store.value('theme'), 'mnemosyne');
  });

  test('a broken file means defaults', () async {
    final broken = SettingsStore(_ThrowingFile());
    await broken.load();
    expect(broken.value('theme_mode'), 'system');
  });

  test('profile settings need a storage', () async {
    final trash = store.definition('trash_days')!;
    expect(store.canEdit(trash), isFalse);
    expect(() => store.set('trash_days', 7), throwsStateError);
  });

  test('without a storage app values are local only', () async {
    await store.set('theme', 'urania');
    expect(store.value('theme'), 'urania');
    expect((file.data!['app']! as Map)['theme'], 'urania');
  });

  group('storage (INDEX_SYNC_SPEC.md 8)', () {
    test('a new storage receives the local app values', () async {
      await store.set('theme', 'urania');
      await store.set('theme_mode', 'dark'); // device: stays local
      final synced = FakeSynced();
      await store.attachStorage(synced, newStorage: true);
      expect(synced.writes, [('app', 'theme', 'urania')]);
      expect(store.value('theme'), 'urania');
    });

    test('an existing storage replaces the local app values', () async {
      await store.set('theme', 'urania');
      final synced = FakeSynced()
        ..data['app']!['theme'] = 'clio'
        ..data['profile']!['trash_days'] = 90;
      await store.attachStorage(synced, newStorage: false);
      expect(synced.writes, isEmpty);
      expect(store.value('theme'), 'clio');
      expect(store.value('trash_days'), 90);
    });

    test('synced changes go through setting.set and are cached', () async {
      final synced = FakeSynced();
      await store.attachStorage(synced, newStorage: false);
      await store.set('trash_days', 0);
      await store.set('theme', 'thalia');
      await store.set('theme_mode', 'light');
      expect(synced.writes, [
        ('profile', 'trash_days', 0),
        ('app', 'theme', 'thalia'),
      ]);
      // Cached for the next start before the profile is unlocked.
      final again = SettingsStore(file);
      await again.load();
      expect(again.value('theme'), 'thalia');
    });

    test('a value from another device appears after refresh', () async {
      final synced = FakeSynced();
      await store.attachStorage(synced, newStorage: false);
      synced.data['profile']!['conflicts'] = 'copy';
      synced.data['profile']!['trash_days'] = 45; // not allowed: default
      await store.refreshFromStorage();
      expect(store.value('conflicts'), 'copy');
      expect(store.value('trash_days'), 30);
    });

    test('resetting a synced setting removes it in the storage', () async {
      final synced = FakeSynced();
      await store.attachStorage(synced, newStorage: false);
      await store.set('trash_days', 7);
      await store.reset('trash_days');
      expect(synced.writes.last, ('profile', 'trash_days', null));
    });
  });

  group('export and import', () {
    test('round trip keeps only non-default values', () async {
      await store.set('theme_mode', 'dark');
      await store.set('text_scale', 130);
      await store.set('theme', 'erato');
      final json = store.exportJson();
      expect(json, {
        'mnemos_settings': 1,
        'device': {'theme_mode': 'dark', 'text_scale': 130},
        'app': {'theme': 'erato'},
        'profile': <String, Object?>{},
      });
      final other = SettingsStore(MemorySettingsFile());
      await other.load();
      final r = await other.importJson(json);
      expect(r.applied, 3);
      expect(r.skipped, isEmpty);
      expect(other.value('text_scale'), 130);
      expect(other.value('theme'), 'erato');
    });

    test('import skips unknown, bad and not editable values', () async {
      final r = await store.importJson({
        'mnemos_settings': 1,
        'device': {'theme_mode': 'dark', 'nope': 1, 'text_scale': 3},
        'app': {'theme_mode': 'light'},
        'profile': {'trash_days': 7},
      });
      expect(r.applied, 1);
      expect(r.skipped, ['nope', 'text_scale', 'theme_mode', 'trash_days']);
      expect(store.value('theme_mode'), 'dark');
    });

    test('import refuses other files', () {
      expect(() => store.importJson({'something': 1}), throwsFormatException);
    });
  });

  test('reset all', () async {
    await store.set('theme_mode', 'dark');
    await store.set('theme', 'clio');
    await store.resetAll();
    expect(store.isSet('theme_mode'), isFalse);
    expect(store.value('theme'), 'mnemosyne');
  });

  test('dependencies', () async {
    final amoled = store.definition('amoled')!;
    expect(store.isEnabled(amoled), isTrue);
    await store.set('theme_mode', 'light');
    expect(store.isEnabled(amoled), isFalse);
  });
}

final class _ThrowingFile implements SettingsFile {
  @override
  Future<Map<String, Object?>?> read() async =>
      throw const FormatException('broken');

  @override
  Future<void> write(Map<String, Object?> data) async {}
}
