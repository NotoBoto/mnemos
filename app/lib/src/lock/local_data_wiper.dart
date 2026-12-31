// «Стереть локальные данные после N неверных попыток» (requirements 8.5;
// off by default). The most dangerous action of the app, so its reach is
// narrow and checked:
// - only profile folders `<app data>/profiles/<id>` with an id of the
//   app's own form (`p-` and 8 hex digits): those in `profiles.json` and
//   those found in the folder (stage 3 review, V2: an unreadable list or a
//   half-made profile must not survive); never a mask, a parent folder or a
//   link's target, never anything outside the app's data folder;
// - the app's own diagnostic log and crash marks, by name (`AppDiag.erase`);
// - the profiles' keys in the system key store: every `mnemos.*` name;
// - a logout from Telegram of every profile in between (its data in
//   Telegram stay: the user gets them back by logging in with the storage
//   password).
// Order (B1): keys but TDLib's → close → logout → TDLib keys → folders,
// the app's log → an empty list; «стёрто» only when no `mnemos.*` key is left.

import 'dart:async';
import 'dart:io';

import 'package:mnemos_core/mnemos_core.dart' show crashPoint;

import '../core/profile_keys.dart';
import '../core/profiles.dart';
import '../first_run/first_run.dart' show FirstRun;

/// The wipe did not finish: keys are left in the store or the list could
/// not be written. The caller keeps its «wiping» mark and tries again.
final class WipeIncomplete implements Exception {
  const WipeIncomplete(this.what);
  final String what;
  @override
  String toString() => 'WipeIncomplete: $what';
}

final class LocalDataWiper {
  LocalDataWiper({
    required this.supportDir,
    required this.profiles,
    required this.keys,
    required this.closeAll,
    required this.eraseDiag,
    required this.logOut,
    this.logOutTimeout = const Duration(seconds: 20),
  });

  /// The app's data folder (`getApplicationSupportDirectory`).
  final String supportDir;
  final ProfilesFile profiles;
  final ProfileKeyStore keys;

  /// Closes the open profiles (their databases and TDLib clients).
  final Future<void> Function() closeAll;

  /// Erases the app's diagnostic log and what crashes left; never throws.
  final void Function() eraseDiag;

  /// Logs profile [id] out of Telegram, its folder being [dir] (checked by
  /// [profileDir]); errors and timeouts are ignored (the local data are
  /// wiped anyway).
  final Future<void> Function(String id, String dir) logOut;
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

  /// The prefix of every profile key (`ProfileKeyStore.prefix`).
  static const _keyPrefix = 'mnemos.';

  Future<void> wipe() async {
    final ids = <String>{};
    try {
      ids.addAll((await profiles.read()).profiles.map((p) => p.id));
    } on Object {
      // Unreadable: the folders and the store still name them.
    }
    ids.addAll(_foundFolders());
    ids.addAll(await _foundInStore());
    // Only ids of the app's form: a planted one is never followed.
    ids.retainWhere(_id.hasMatch);

    // The keys first, but TDLib's: what is left cannot be read, and a
    // profile opening meanwhile fails for want of its key.
    await _deleteKeys(ids, tdlib: false);
    crashPoint('lock.wipe.keys_gone');
    try {
      await closeAll();
    } on Object {
      // Wiping anyway.
    }
    for (final id in ids) {
      final dir = profileDir(id);
      if (dir == null) continue;
      try {
        await logOut(id, dir).timeout(logOutTimeout);
      } on Object {
        // Offline or refused: the data are wiped anyway.
      }
    }
    crashPoint('lock.wipe.logged_out');
    await _deleteKeys(ids, tdlib: true);
    crashPoint('lock.wipe.tdlib_keys_gone');
    // Each profile on its own: one failure does not stop the others.
    for (final id in ids) {
      try {
        await _deleteFolder(id);
      } on Object {
        // A file still open (Windows): the folder is marked unfinished, so
        // the next first run removes it (`cleanupOrphans`).
        _markUnfinished(id);
      }
    }
    // After the profiles are closed: nothing they say is written again.
    eraseDiag();
    crashPoint('lock.wipe.folders_gone');
    try {
      await profiles.write(ProfileList.empty);
    } on Object catch (e) {
      throw WipeIncomplete('profiles.json: ${e.runtimeType}');
    }
    crashPoint('lock.wipe.list_emptied');
    // «Стёрто» only when it is so (V2).
    final List<String> left;
    try {
      left = (await keys.vault.names())
          .where((n) => n.startsWith(_keyPrefix))
          .toList();
    } on Object {
      // Not listable: each known name is read back one by one.
      var count = 0;
      for (final id in ids) {
        for (final n in await _knownNames(id)) {
          try {
            if (await keys.vault.read(n) != null) count++;
          } on Object {
            count++;
          }
        }
      }
      if (count > 0) throw WipeIncomplete('$count keys left');
      return;
    }
    if (left.isNotEmpty) throw WipeIncomplete('${left.length} keys left');
  }

  /// Ids of the app's form among the folders in `<data>/profiles`.
  Iterable<String> _foundFolders() {
    final root = Directory('$supportDir${Platform.pathSeparator}profiles')
        .absolute
        .path;
    if (FileSystemEntity.typeSync(root, followLinks: false) !=
        FileSystemEntityType.directory) {
      return const [];
    }
    try {
      return [
        for (final e in Directory(root).listSync(followLinks: false))
          if (_id.hasMatch(e.uri.pathSegments.lastWhere((x) => x.isNotEmpty)))
            e.uri.pathSegments.lastWhere((x) => x.isNotEmpty),
      ];
    } on FileSystemException {
      return const [];
    }
  }

  /// Ids named by `mnemos.<id>.*` keys in the store.
  Future<Iterable<String>> _foundInStore() async {
    try {
      final found = <String>{};
      for (final n in await keys.vault.names()) {
        if (!n.startsWith(_keyPrefix)) continue;
        final rest = n.substring(_keyPrefix.length);
        final dot = rest.indexOf('.');
        if (dot > 0) found.add(rest.substring(0, dot));
      }
      return found;
    } on Object {
      return const [];
    }
  }

  /// Deletes the keys of [ids] and any other `mnemos.*` key: TDLib's only
  /// when [tdlib], all others only when not. Errors are left for the final
  /// check, which tells whether anything stayed.
  Future<void> _deleteKeys(Set<String> ids, {required bool tdlib}) async {
    bool isTdlib(String n) => n.endsWith('.tdlib');
    List<String>? all;
    try {
      all = await keys.vault.names();
    } on Object {
      all = null;
    }
    final names = all == null
        ? [for (final id in ids) ...await _knownNames(id)]
        : all.where((n) => n.startsWith(_keyPrefix)).toList();
    for (final n in names) {
      if (isTdlib(n) != tdlib) continue;
      try {
        await keys.vault.delete(n);
      } on Object {
        // Left for the final check.
      }
    }
  }

  /// The names a profile may hold (CRYPTO-10-a; profile_keys.dart,
  /// profile_lock.dart), for a store that cannot be listed.
  Future<List<String>> _knownNames(String id) async {
    final p = ProfileKeyStore.prefix(id);
    var current = 0;
    try {
      final cur = await keys.vault.read('${p}mk.current');
      if (cur != null) current = int.tryParse(String.fromCharCodes(cur)) ?? 0;
    } on Object {
      // Guessed generously below.
    }
    return [
      for (var v = 1; v <= current + 16; v++) '${p}mk.$v',
      '${p}mk.current',
      '${p}db',
      '${p}cache',
      '${p}tdlib',
      '${p}lock.kind',
      '${p}lock.salt',
      '${p}lock.hash',
    ];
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
