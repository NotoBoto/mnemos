// The profiles of this device (requirements 3.6; plan/STAGE_03.md, 3b:
// «основа профилей»): `profiles.json` in the app support folder. Keys live
// in the system key store (profile_keys.dart), never here. No phone number
// is written here (INVARIANTS.md #24, #25). The name of a profile is shown
// in the switcher: «Mnemos» for a storage made here, the channel's title for
// one connected from the list (stage 3 review, minor of «Мастер и
// профили»); it stays on the device and never goes into logs.

import 'dart:convert';
import 'dart:io';

import 'package:mnemos_core/mnemos_core.dart'
    show AcceptedKeys, crashPoint, hexDecode, hexOf;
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
    this.loginKeys,
    this.passwordUnset,
    this.recoveryLaterAt,
    this.recoveryKeyPending = false,
    this.recoveryKeyRotation,
    this.publicSeenKeyVersion,
    this.publicLaterAt,
  });

  /// SYNC-13-e: this device saw the storage channel public while the
  /// storage's main key had this version. Null: never seen, or the main
  /// key was changed since (a newer version), so there is nothing to
  /// advise.
  final int? publicSeenKeyVersion;

  /// SYNC-13-e: when «Позже» was pressed on the advice after the channel
  /// was public (seconds since the epoch): hidden for
  /// [publicAdviceLaterDays], then back while the main key is not changed
  /// (the user's decision of 20.12.2026); a new time public shows it at
  /// once.
  final int? publicLaterAt;

  /// The storage has no password (CRYPTO-4.1-f), as last known on this
  /// device: written when the profile is made, opened, and when the flags
  /// of its accepted `keys.bin` change (CRYPTO-4.3-g). Null: not known
  /// (then [loginKeys] tells, if any). Lets the wipe after wrong tries and
  /// the banners see profiles that are not open (requirements 8.5, 4.1).
  final bool? passwordUnset;

  /// When «Позже» hid the yellow banner on this device (seconds since the
  /// epoch); it comes back after the reminder period (requirements 4.1).
  final int? recoveryLaterAt;

  /// A new recovery key was asked for on this device and «Записал» was not
  /// pressed yet (finding В4 of the PR 64 review): the key went out, but
  /// the user may never have seen its words (the app was closed or killed
  /// during the operation). The yellow banner stays and offers a new key
  /// until one is confirmed (requirements 4.1, ПР-10, ПР-14).
  final bool recoveryKeyPending;

  /// [recoveryKeyPending] was set by a master-key rotation of this device
  /// (CRYPTO-4.5-a): the key version it would make. Its key is in force
  /// only if that rotation won, so the mark counts only while it is being
  /// decided or once this device won that version — a rotation killed
  /// before `keys.rotate` went out, or lost to another rotation to the
  /// same version, leaves no key to save (review A of PR 99, minor 2).
  /// Null: the mark of «Сохранить ключ».
  final int? recoveryKeyRotation;

  /// Whether [recoveryKeyPending] is in force while a rotation of this
  /// device is [rotationPending] and [wonRotation] is the version of the
  /// last one it won.
  bool recoveryKeyPendingAt({
    required int? wonRotation,
    required bool rotationPending,
  }) {
    if (!recoveryKeyPending) return false;
    final v = recoveryKeyRotation;
    return v == null || rotationPending || wonRotation == v;
  }

  /// Whether the storage has no password: true, false, or null when not
  /// known. A strict profile always has one (requirements 8.5).
  bool? get storagePasswordUnset {
    if (strict) return false;
    return passwordUnset ?? loginKeys?.passwordUnset;
  }

  /// The `keys.bin` the wizard opened the storage with, until the profile
  /// is opened the first time (CRYPTO-4.3-f): a storage connected along
  /// with another (4d-2) may first open after a restart. Not secret: a
  /// hash and a version.
  final AcceptedKeys? loginKeys;

  /// Local folder name (`p-` and 8 random hex digits), never shown to
  /// Telegram and never reused: leftovers of a removed or lost profile
  /// (keys, folder) can never be picked up by a new one.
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

  ProfileRecord copyWith({
    String? name,
    bool? strict,
    Uint8List? deviceId,
    bool dropLoginKeys = false,
    AcceptedKeys? loginKeys,
    bool? passwordUnset,
    int? recoveryLaterAt,
    bool clearRecoveryLater = false,
    bool? recoveryKeyPending,
    int? recoveryKeyRotation,
    int? publicSeenKeyVersion,
    bool clearPublicSeen = false,
    int? publicLaterAt,
    bool clearPublicLater = false,
  }) => ProfileRecord(
    id: id,
    name: name ?? this.name,
    chatId: chatId,
    storageId: storageId,
    deviceId: deviceId ?? this.deviceId,
    userId: userId,
    testDc: testDc,
    strict: strict ?? this.strict,
    loginKeys: dropLoginKeys ? null : (loginKeys ?? this.loginKeys),
    passwordUnset: passwordUnset ?? this.passwordUnset,
    recoveryLaterAt: clearRecoveryLater
        ? null
        : (recoveryLaterAt ?? this.recoveryLaterAt),
    recoveryKeyPending: recoveryKeyPending ?? this.recoveryKeyPending,
    // A new mark is «Сохранить ключ»'s unless a rotation says otherwise.
    recoveryKeyRotation:
        recoveryKeyRotation ??
        (recoveryKeyPending != null ? null : this.recoveryKeyRotation),
    publicSeenKeyVersion: clearPublicSeen
        ? null
        : (publicSeenKeyVersion ?? this.publicSeenKeyVersion),
    publicLaterAt: clearPublicLater
        ? null
        : (publicLaterAt ?? this.publicLaterAt),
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
    if (loginKeys case final k?)
      'login_keys': {
        'hash': hexOf(k.hash),
        'version': k.keyVersion,
        if (k.flags != 0) 'flags': k.flags,
      },
    'password_unset': ?passwordUnset,
    'recovery_later_at': ?recoveryLaterAt,
    if (recoveryKeyPending) 'recovery_key_pending': true,
    'recovery_key_rotation': ?recoveryKeyRotation,
    'public_seen_key_version': ?publicSeenKeyVersion,
    'public_later_at': ?publicLaterAt,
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
        loginKeys: switch (j['login_keys']) {
          {'hash': final String h, 'version': final int v} && final k =>
            AcceptedKeys(
              hash: hexDecode(h),
              keyVersion: v,
              flags: switch (k['flags']) {
                final int f => f,
                _ => 0,
              },
            ),
          _ => null,
        },
        passwordUnset: switch (j['password_unset']) {
          final bool b => b,
          _ => null,
        },
        recoveryLaterAt: switch (j['recovery_later_at']) {
          final int t => t,
          _ => null,
        },
        recoveryKeyPending: j['recovery_key_pending'] == true,
        recoveryKeyRotation: switch (j['recovery_key_rotation']) {
          final int v => v,
          _ => null,
        },
        publicSeenKeyVersion: switch (j['public_seen_key_version']) {
          final int v => v,
          _ => null,
        },
        // The old «Закрыть» mark (`public_notice_closed`) is not read: the
        // advice comes back once, as after «Позже» long ago.
        publicLaterAt: switch (j['public_later_at']) {
          final int t => t,
          _ => null,
        },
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

  /// A new local id from 4 random bytes ([random] gives them).
  String newId(Uint8List Function(int) random) {
    while (true) {
      final id = 'p-${hexOf(random(4))}';
      if (byId(id) == null) return id;
    }
  }

  /// Adds [p] at the end, or replaces the profile with its id in place.
  ProfileList put(ProfileRecord p) {
    final i = profiles.indexWhere((q) => q.id == p.id);
    return ProfileList(
      i < 0
          ? [...profiles, p]
          : [for (final q in profiles) q.id == p.id ? p : q],
      defaultId: defaultId ?? p.id,
    );
  }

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

  Map<String, Object?> toJson() => {
    'mnemos_profiles': 1,
    'default': defaultId,
    'profiles': [for (final p in profiles) p.toJson()],
  };

  /// Throws [ProfilesDamaged] for a file of another format or version.
  static ProfileList fromJson(Object? j) {
    if (j is! Map || j['mnemos_profiles'] != 1) {
      throw const ProfilesDamaged();
    }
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

/// `profiles.json` cannot be read (damaged, or written by a newer
/// Mnemos). It is never taken for «no profiles»: that would start the first
/// run over a device that holds storages (review of 3b PR 1). The file is
/// kept for the user to restore or remove.
final class ProfilesDamaged implements Exception {
  const ProfilesDamaged();
  @override
  String toString() => 'ProfilesDamaged';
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
/// leaves half a list (a lost list would hide a whole storage). Crash
/// points `profiles.write.*`; invariant (app/test/crash_points_test.dart):
/// after a kill the file reads, as the old list or the new one.
final class JsonProfilesFile implements ProfilesFile {
  JsonProfilesFile(this.path);
  final String path;

  @override
  Future<ProfileList> read() async {
    final f = File(path);
    if (!f.existsSync()) return ProfileList.empty;
    final Object? j;
    try {
      j = jsonDecode(await f.readAsString());
    } on FormatException {
      throw const ProfilesDamaged();
    } on FileSystemException {
      throw const ProfilesDamaged(); // not UTF-8, or unreadable
    }
    return ProfileList.fromJson(j);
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
    crashPoint('profiles.write.tmp_written');
    await tmp.rename(path);
    crashPoint('profiles.write.renamed');
  }
}
