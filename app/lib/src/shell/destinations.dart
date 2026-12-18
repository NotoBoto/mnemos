import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

/// The five sections (requirements 8.2): branches of the shell, in order.
enum Section {
  photos('/photos', Icons.photo_library_outlined, Icons.photo_library),
  files('/files', Icons.folder_outlined, Icons.folder),
  transfers('/transfers', Icons.swap_vert, Icons.swap_vert),
  shared('/shared', Icons.people_outline, Icons.people),
  more('/more', Icons.more_horiz, Icons.more_horiz);

  const Section(this.path, this.icon, this.selectedIcon);
  final String path;
  final IconData icon;
  final IconData selectedIcon;

  String label(MnemosL10n l) => switch (this) {
    photos => l.navPhotos,
    files => l.navFiles,
    transfers => l.navTransfers,
    shared => l.navShared,
    more => l.navMore,
  };

  /// The section of the `start_section` setting.
  static Section byId(Object? id) => switch (id) {
    'files' => files,
    'transfers' => transfers,
    'shared' => shared,
    _ => photos,
  };
}

/// Screens reached from «Ещё» and the PC quick access (placeholders until
/// their stages).
enum Extra {
  favorites('favorites', Icons.star_outline),
  recent('recent', Icons.history),
  pcBackup('pc-backup', Icons.computer_outlined),
  deviceBackup('device-backup', Icons.phone_android_outlined),
  freeSpace('free-space', Icons.cleaning_services_outlined),
  hidden('hidden', Icons.visibility_off_outlined),
  trash('trash', Icons.delete_outline),
  export('export', Icons.ios_share);

  const Extra(this.id, this.icon);
  final String id;
  final IconData icon;

  String get path => '/more/$id';

  String label(MnemosL10n l) => switch (this) {
    favorites => l.navFavorites,
    recent => l.navRecent,
    pcBackup => l.navPcBackup,
    deviceBackup => l.navDeviceBackup,
    freeSpace => l.navFreeSpace,
    hidden => l.navHiddenFolder,
    trash => l.navTrash,
    export => l.navExport,
  };

  static Extra? byId(String id) {
    for (final e in values) {
      if (e.id == id) return e;
    }
    return null;
  }
}
