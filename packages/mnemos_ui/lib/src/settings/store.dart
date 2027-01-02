import 'dart:async';

import 'package:flutter/foundation.dart';

import 'model.dart';
import 'registry.dart';

/// The device settings file (JSON). The app stores it in its support folder
/// (write to a temporary file, then rename); tests keep it in memory.
abstract interface class SettingsFile {
  /// The saved map, or null when there is none yet.
  Future<Map<String, Object?>?> read();
  Future<void> write(Map<String, Object?> data);
}

final class MemorySettingsFile implements SettingsFile {
  MemorySettingsFile([this.data]);
  Map<String, Object?>? data;
  int writes = 0;

  @override
  Future<Map<String, Object?>?> read() async => data;

  @override
  Future<void> write(Map<String, Object?> d) async {
    writes++;
    data = d;
  }
}

/// Synchronised settings of one profile: `setting.set` of the core
/// (`INDEX_SYNC_SPEC.md`, section 8). Implemented by the app over
/// `Profile.setting`/`Profile.setSetting`.
abstract interface class StorageSettings {
  /// Every value of [scope] (`app` or `profile`) the storage holds.
  Map<String, Object?> all(String scope);

  /// Sends `setting.set`; null removes the setting (default again).
  Future<void> write(String scope, String key, Object? value);
}

/// Result of [SettingsStore.importJson].
final class ImportResult {
  const ImportResult(this.applied, this.skipped);
  final int applied;

  /// Keys that are unknown, not editable here or have a bad value.
  final List<String> skipped;
}

/// Current values of every setting (`ARCHITECTURE.md`, section 10).
///
/// `device` values live in the [SettingsFile]. `app` and `profile` values go
/// to the storage through [StorageSettings]; their last known values are
/// cached in the same file so that theme and language apply before the
/// profile is unlocked. Without a storage `app` values are local only and
/// `profile` settings cannot be changed.
final class SettingsStore extends ChangeNotifier implements SettingsReader {
  SettingsStore(
    this._file, {
    this.platform = UiPlatform.windows,
    this.handset = false,
    Iterable<SettingDef>? registry,
  }) : _defs = {for (final d in registry ?? settingsRegistry) d.key: d};

  static const fileFormat = 1;

  final SettingsFile _file;
  final UiPlatform platform;

  /// A phone, not a tablet: its screen's short side is under 600 dp
  /// ([PlatformMark.handset]; requirements 8.2).
  final bool handset;
  final Map<String, SettingDef> _defs;

  final Map<SettingScope, Map<String, Object?>> _values = {
    for (final s in SettingScope.values) s: <String, Object?>{},
  };

  /// Warnings ticked «Больше не спрашивать» ([stopAsking]).
  final Set<String> _dontAsk = {};
  StorageSettings? _storage;
  Future<void> _saving = Future.value();
  bool _saveFailed = false;

  /// The last write of the settings file failed (locked or read-only file).
  /// Values stay in memory and the next change tries again.
  bool get saveFailed => _saveFailed;

  Iterable<SettingDef> get definitions => _defs.values;
  SettingDef? definition(String key) => _defs[key];

  bool get hasStorage => _storage != null;

  /// Reads the device file. Missing or broken content means defaults.
  Future<void> load() async {
    Map<String, Object?>? data;
    try {
      data = await _file.read();
    } on Object {
      data = null;
    }
    for (final s in SettingScope.values) {
      _values[s]!.clear();
      final m = data?[s.name];
      if (m is Map) {
        for (final e in m.entries) {
          if (e.key is String) _values[s]![e.key as String] = e.value;
        }
      }
    }
    _dontAsk.clear();
    if (data?['dont_ask'] case final List<Object?> ids) {
      _dontAsk.addAll(ids.whereType<String>());
    }
    notifyListeners();
  }

  /// The value of [key]: the stored one if acceptable, else the default.
  @override
  Object? value(String key) {
    final d = _defs[key];
    if (d == null || !d.hasValue) return null;
    final v = _values[d.scope]![key];
    return d.accepts(v) ? v : d.defaultValue;
  }

  T valueOf<T>(String key) => value(key) as T;

  /// Whether [key] holds an acceptable non-default value.
  bool isSet(String key) {
    final d = _defs[key];
    if (d == null) return false;
    final v = _values[d.scope]![key];
    return d.accepts(v) && !_equal(v, d.defaultValue);
  }

  /// Whether the setting can be changed now (a profile setting needs a
  /// storage).
  bool canEdit(SettingDef d) =>
      d.hasValue && (d.scope != SettingScope.profile || hasStorage);

  /// Whether the setting's dependency is satisfied.
  bool isEnabled(SettingDef d) => d.enabledWhen?.call(this) ?? true;

  Future<void> set(String key, Object? value) async {
    final d = _defs[key];
    if (d == null) throw ArgumentError.value(key, 'key', 'unknown setting');
    if (!canEdit(d)) throw StateError('setting $key cannot be changed now');
    if (value != null && !d.accepts(value)) {
      throw ArgumentError.value(value, key, 'not acceptable');
    }
    // The default is stored as «not set»: export stays small and a later
    // change of the default applies.
    final stored = value == null || _equal(value, d.defaultValue)
        ? null
        : value;
    // The storage first: if it refuses (read-only profile), nothing changes
    // here either and the error goes to the caller.
    if (d.synced) await _storage?.write(d.scope.name, key, stored);
    _put(d.scope, key, stored);
    notifyListeners();
    await _persist();
  }

  Future<void> reset(String key) => set(key, null);

  /// Every editable setting back to its default (synced ones too).
  Future<void> resetAll() async {
    for (final d in _defs.values) {
      if (canEdit(d) && _values[d.scope]!.containsKey(d.key)) {
        await set(d.key, null);
      }
    }
    await askAgain();
  }

  // ---------------------------------------------- «больше не спрашивать»

  /// Whether the warning [id] is still shown. Of this device only: neither
  /// synchronised nor exported.
  bool asks(String id) => !_dontAsk.contains(id);

  Future<void> stopAsking(String id) async {
    if (_dontAsk.add(id)) await _persist();
  }

  /// Every warning is shown again.
  Future<void> askAgain() async {
    if (_dontAsk.isEmpty) return;
    _dontAsk.clear();
    await _persist();
  }

  // ------------------------------------------------------------ storage

  /// Connects the storage of the default profile. A [newStorage] receives
  /// the local `app` values; an existing one replaces them
  /// (`INDEX_SYNC_SPEC.md`, section 8).
  Future<void> attachStorage(
    StorageSettings storage, {
    required bool newStorage,
  }) async {
    _storage = storage;
    if (newStorage) {
      for (final e in _values[SettingScope.app]!.entries.toList()) {
        final d = _defs[e.key];
        if (d != null && d.accepts(e.value)) {
          await storage.write('app', e.key, e.value);
        }
      }
    }
    await refreshFromStorage();
  }

  void detachStorage() {
    _storage = null;
    _values[SettingScope.profile]!.clear();
    notifyListeners();
    unawaited(_persist());
  }

  /// Re-reads synced values (after the profile synced).
  Future<void> refreshFromStorage() async {
    final s = _storage;
    if (s == null) return;
    for (final scope in [SettingScope.app, SettingScope.profile]) {
      _values[scope]!
        ..clear()
        ..addAll(s.all(scope.name));
    }
    notifyListeners();
    await _persist();
  }

  // ------------------------------------------------------ export, import

  /// `{"mnemos_settings": 1, "device": {...}, "app": {...},
  /// "profile": {...}}` with non-default values only.
  Map<String, Object?> exportJson() => {
    'mnemos_settings': 1,
    for (final s in SettingScope.values)
      s.name: {
        for (final d in _defs.values)
          if (d.scope == s && isSet(d.key)) d.key: value(d.key),
      },
  };

  /// Applies an exported map; unknown keys, settings that cannot be changed
  /// now and bad values are skipped and listed.
  Future<ImportResult> importJson(Map<String, Object?> json) async {
    if (json['mnemos_settings'] != 1) {
      throw const FormatException('not a Mnemos settings file');
    }
    // Every section is checked before anything is applied.
    final sections = <SettingScope, Map<Object?, Object?>>{};
    for (final s in SettingScope.values) {
      final m = json[s.name];
      if (m == null) continue;
      if (m is! Map) throw const FormatException('bad section');
      sections[s] = m;
    }
    var applied = 0;
    final skipped = <String>[];
    for (final MapEntry(key: s, value: m) in sections.entries) {
      for (final e in m.entries) {
        final key = e.key;
        final d = key is String ? _defs[key] : null;
        final v = e.value;
        if (d == null || d.scope != s || !canEdit(d) || !d.accepts(v)) {
          skipped.add('$key');
          continue;
        }
        try {
          await set(d.key, v is List ? List<String>.from(v) : v);
          applied++;
        } on StateError {
          skipped.add('$key');
        }
      }
    }
    return ImportResult(applied, skipped);
  }

  // ---------------------------------------------------------- internals

  void _put(SettingScope s, String key, Object? v) {
    if (v == null) {
      _values[s]!.remove(key);
    } else {
      _values[s]![key] = v;
    }
  }

  Future<void> _persist() {
    final snapshot = <String, Object?>{
      'mnemos_device_settings': fileFormat,
      for (final s in SettingScope.values)
        s.name: Map<String, Object?>.of(_values[s]!),
      if (_dontAsk.isNotEmpty) 'dont_ask': _dontAsk.toList(),
    };
    // Writes run one after another; a failed write does not block the next
    // ones and is not thrown into widget callbacks.
    return _saving = _saving
        .then((_) => _file.write(snapshot))
        .then(
          (_) => _setSaveFailed(false),
          onError: (Object _) => _setSaveFailed(true),
        );
  }

  void _setSaveFailed(bool failed) {
    if (_saveFailed == failed) return;
    _saveFailed = failed;
    notifyListeners();
  }

  static bool _equal(Object? a, Object? b) =>
      a is List && b is List ? listEquals(a, b) : a == b;
}
