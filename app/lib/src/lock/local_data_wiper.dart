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
import '../first_run/first_run.dart' show FirstRun;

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

  /// Logs the profile out of Telegram, its folder being [dir] (checked by
  /// [profileDir]); errors and timeouts are ignored (the local data are
  /// wiped anyway).
  final Future<void> Function(ProfileRecord p, String dir) logOut;
  final Duration logOutTimeout;

  static final _id = RegExp(r'^p-[0-9a-f]{8}$');

  /// The folder of profile [id], or null when [id] is not of the app's form
  /// or the path would leave `<supportDir>/profiles`.
  String? profileDir(String id) {
    if (!_id.hasMatch(id)) return null;
    final sep = Platform.pathSeparator;
    final root = Directory('$supportDir${sep}profiles').absolute.path;
    // The root must be a plain folder at its own path: if it (or a folder
    // above it) is a link or a junction, nothing is deleted (review).
    if (FileSystemEntity.typeSync(root, followLinks: false) !=
        FileSystemEntityType.directory) {
      return null;
    }
    try {
      final real = Directory(root).resolveSymbolicLinksSync();
      if (_norm(real) != _norm(root)) return null;
    } on FileSystemException {
      return null;
    }
    final dir = '$root$sep$id';
    // Checked by text after normalisation: no `..`, no other root.
    final norm = Directory(dir).absolute.uri.normalizePath().toFilePath();
    final rootNorm = Directory(root).absolute.uri.normalizePath().toFilePath();
    final within = norm.startsWith(
      rootNorm.endsWith(sep) ? rootNorm : '$rootNorm$sep',
    );
    return within ? dir : null;
  }

  static String _norm(String p) {
    final n = Directory(p).absolute.uri.normalizePath().toFilePath();
    final t = n.endsWith(Platform.pathSeparator)
        ? n.substring(0, n.length - 1)
        : n;
    return Platform.isWindows ? t.toLowerCase() : t;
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
      final dir = profileDir(p.id);
      if (dir == null) continue;
      try {
        await logOut(p, dir).timeout(logOutTimeout);
      } on Object {
        // Offline or refused: the data are wiped anyway.
      }
    }
    // Each profile on its own: one failure does not stop the others. The
    // keys go first: without them, what is left cannot be read.
    for (final p in list.profiles) {
      try {
        await keys.deleteAll(p.id);
      } on Object {
        // The folder still goes.
      }
      try {
        await _deleteFolder(p.id);
      } on Object {
        // A file still open (Windows): the folder is marked unfinished, so
        // the next first run removes it (`cleanupOrphans`).
        _markUnfinished(p.id);
      }
    }
    await profiles.write(ProfileList.empty);
  }

  void _markUnfinished(String id) {
    final dir = profileDir(id);
    if (dir == null) return;
    try {
      if (FileSystemEntity.typeSync(dir, followLinks: false) ==
          FileSystemEntityType.directory) {
        File('$dir${Platform.pathSeparator}${FirstRun.unfinishedMarker}')
            .writeAsStringSync('');
      }
    } on FileSystemException {
      // Nothing more to do.
    }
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
