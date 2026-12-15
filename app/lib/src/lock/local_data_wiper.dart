// «Стереть локальные данные после N неверных попыток» (requirements 8.5;
// off by default). The most dangerous action of the app, so its reach is
// narrow and checked:
// - only the folders of the profiles in `profiles.json`, each by its exact
//   path `<app data>/profiles/<id>` with an id of the app's own form
//   (`p-` and 8 hex digits); never a mask, a parent folder or a link's
//   target, never anything outside the app's data folder;
// - the profiles' keys in the system key store;
// - first, a logout from Telegram of every profile (its data in Telegram
//   stay: the user gets them back by logging in with the storage
//   password).

import 'dart:async';
import 'dart:io';

import '../core/profile_keys.dart';
import '../core/profiles.dart';

final class LocalDataWiper {
  LocalDataWiper({
    required this.supportDir,
    required this.profiles,
    required this.keys,
    required this.closeAll,
    required this.logOut,
    this.logOutTimeout = const Duration(seconds: 20),
  });

  /// The app's data folder (`getApplicationSupportDirectory`).
  final String supportDir;
  final ProfilesFile profiles;
  final ProfileKeyStore keys;

  /// Closes the open profiles (their databases and TDLib clients).
  final Future<void> Function() closeAll;

  /// Logs the profile out of Telegram; errors and timeouts are ignored
  /// (the local data are wiped anyway).
  final Future<void> Function(ProfileRecord) logOut;
  final Duration logOutTimeout;

  static final _id = RegExp(r'^p-[0-9a-f]{8}$');

  /// The folder of profile [id], or null when [id] is not of the app's form
  /// or the path would leave `<supportDir>/profiles`.
  String? profileDir(String id) {
    if (!_id.hasMatch(id)) return null;
    final sep = Platform.pathSeparator;
    final root = Directory('$supportDir${sep}profiles').absolute.path;
    final dir = '$root$sep$id';
    // Checked by text after normalisation: no `..`, no other root.
    final norm = Directory(dir).absolute.uri.normalizePath().toFilePath();
    final rootNorm = Directory(root).absolute.uri.normalizePath().toFilePath();
    final within = norm.startsWith(
      rootNorm.endsWith(sep) ? rootNorm : '$rootNorm$sep',
    );
    return within ? dir : null;
  }

  Future<void> wipe() async {
    ProfileList list;
    try {
      list = await profiles.read();
    } on Object {
      list = ProfileList.empty;
    }
    try {
      await closeAll();
    } on Object {
      // Wiping anyway.
    }
    for (final p in list.profiles) {
      try {
        await logOut(p).timeout(logOutTimeout);
      } on Object {
        // Offline or refused: the data are wiped anyway.
      }
    }
    for (final p in list.profiles) {
      await _deleteFolder(p.id);
      await keys.deleteAll(p.id);
    }
    await profiles.write(ProfileList.empty);
  }

  Future<void> _deleteFolder(String id) async {
    final dir = profileDir(id);
    if (dir == null) return;
    final type = FileSystemEntity.typeSync(dir, followLinks: false);
    switch (type) {
      case FileSystemEntityType.link:
        // A link is removed itself; what it points to is never touched.
        await Link(dir).delete();
      case FileSystemEntityType.directory:
        await _deleteTree(Directory(dir));
      case FileSystemEntityType.file:
        await File(dir).delete();
      default:
        return;
    }
  }

  /// Deletes [d] without following links inside it.
  static Future<void> _deleteTree(Directory d) async {
    await for (final e in d.list(followLinks: false)) {
      final t = FileSystemEntity.typeSync(e.path, followLinks: false);
      if (t == FileSystemEntityType.directory) {
        await _deleteTree(Directory(e.path));
      } else if (t == FileSystemEntityType.link) {
        await Link(e.path).delete();
      } else {
        await File(e.path).delete();
      }
    }
    await d.delete();
  }
}
