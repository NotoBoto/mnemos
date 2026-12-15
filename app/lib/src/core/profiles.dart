// The profiles of this device (requirements 3.6; plan/STAGE_03.md, 3b:
// «основа профилей»): `profiles.json` in the app support folder. Keys live
// in the system key store (profile_keys.dart), never here. The file names
// no channel title and no phone number (INVARIANTS.md #24, #25: it stays
// on the device, but it is not a place for them either).

import 'dart:convert';
import 'dart:io';

import 'package:mnemos_core/mnemos_core.dart' show hexDecode, hexOf;
import 'package:flutter/foundation.dart';

/// One profile: a Telegram account, its storage channel and this device's
/// place in it.
@immutable
final class ProfileRecord {
  const ProfileRecord({
    required this.id,
    required this.name,
    required this.chatId,
    required this.storageId,
    required this.deviceId,
    this.userId = 0,
    this.testDc = false,
    this.strict = false,
  });

  /// Local folder name (`p1`, `p2`…), never shown to Telegram.
  final String id;

  /// What the user calls it («Личное», «Работа»).
  final String name;

  /// The storage channel.
  final int chatId;
  final Uint8List storageId;
  final Uint8List deviceId;

  /// The Telegram user of the profile (0: not known yet).
  final int userId;

  /// The account lives on Telegram's test servers (development).
  final bool testDc;

  /// Strict mode: the master key is never stored on the device
  /// (CRYPTO_SPEC.md 10; requirements 8.5).
  final bool strict;

  ProfileRecord copyWith({String? name, bool? strict, Uint8List? deviceId}) =>
      ProfileRecord(
        id: id,
        name: name ?? this.name,
        chatId: chatId,
        storageId: storageId,
        deviceId: deviceId ?? this.deviceId,
        userId: userId,
        testDc: testDc,
        strict: strict ?? this.strict,
      );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'chat_id': chatId,
    'storage_id': hexOf(storageId),
    'device_id': hexOf(deviceId),
    'user_id': userId,
    'test_dc': testDc,
    'strict': strict,
  };

  static ProfileRecord? fromJson(Object? j) {
    if (j is! Map) return null;
    try {
      return ProfileRecord(
        id: j['id'] as String,
        name: j['name'] as String,
        chatId: j['chat_id'] as int,
        storageId: hexDecode(j['storage_id'] as String),
        deviceId: hexDecode(j['device_id'] as String),
        userId: (j['user_id'] as int?) ?? 0,
        testDc: j['test_dc'] == true,
        strict: j['strict'] == true,
      );
    } on Object {
      return null;
    }
  }
}

/// The list and the default profile.
@immutable
final class ProfileList {
  const ProfileList(this.profiles, {this.defaultId});
  static const empty = ProfileList([]);

  final List<ProfileRecord> profiles;

  /// The profile of «app» settings and of incoming actions.
  final String? defaultId;

  bool get isEmpty => profiles.isEmpty;

  ProfileRecord? byId(String id) {
    for (final p in profiles) {
      if (p.id == id) return p;
    }
    return null;
  }

  ProfileRecord? get defaultProfile =>
      (defaultId == null ? null : byId(defaultId!)) ?? profiles.firstOrNull;

  /// A new local id: `p1`, `p2`… never reused while the list holds it.
  String nextId() {
    var n = 1;
    while (byId('p$n') != null) {
      n++;
    }
    return 'p$n';
  }

  ProfileList put(ProfileRecord p) => ProfileList(
    [
      for (final q in profiles)
        if (q.id != p.id) q,
      p,
    ]..sort((a, b) => _order(a.id).compareTo(_order(b.id))),
    defaultId: defaultId ?? p.id,
  );

  ProfileList remove(String id) {
    final rest = [
      for (final q in profiles)
        if (q.id != id) q,
    ];
    return ProfileList(
      rest,
      defaultId: defaultId == id ? rest.firstOrNull?.id : defaultId,
    );
  }

  ProfileList withDefault(String id) =>
      byId(id) == null ? this : ProfileList(profiles, defaultId: id);

  static int _order(String id) => int.tryParse(id.substring(1)) ?? 1 << 30;

  Map<String, Object?> toJson() => {
    'mnemos_profiles': 1,
    'default': defaultId,
    'profiles': [for (final p in profiles) p.toJson()],
  };

  static ProfileList fromJson(Object? j) {
    if (j is! Map || j['mnemos_profiles'] != 1) return empty;
    final list = <ProfileRecord>[];
    final raw = j['profiles'];
    if (raw is List) {
      for (final e in raw) {
        final p = ProfileRecord.fromJson(e);
        if (p != null && list.every((q) => q.id != p.id)) list.add(p);
      }
    }
    final d = j['default'];
    return ProfileList(list, defaultId: d is String ? d : null);
  }
}

/// Where the list is kept.
abstract interface class ProfilesFile {
  Future<ProfileList> read();
  Future<void> write(ProfileList list);
}

final class MemoryProfilesFile implements ProfilesFile {
  MemoryProfilesFile([this.list = ProfileList.empty]);
  ProfileList list;

  @override
  Future<ProfileList> read() async => list;

  @override
  Future<void> write(ProfileList l) async => list = l;
}

/// `profiles.json`, written to a temporary file and renamed: a crash never
/// leaves half a list (a lost list would hide a whole storage).
final class JsonProfilesFile implements ProfilesFile {
  JsonProfilesFile(this.path);
  final String path;

  @override
  Future<ProfileList> read() async {
    final f = File(path);
    if (!f.existsSync()) return ProfileList.empty;
    try {
      return ProfileList.fromJson(jsonDecode(await f.readAsString()));
    } on FormatException {
      return ProfileList.empty;
    }
  }

  @override
  Future<void> write(ProfileList list) async {
    final f = File(path);
    await f.parent.create(recursive: true);
    final tmp = File('$path.tmp');
    await tmp.writeAsString(
      const JsonEncoder.withIndent('  ').convert(list.toJson()),
      flush: true,
    );
    await tmp.rename(path);
  }
}
