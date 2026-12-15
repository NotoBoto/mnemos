// The design catalog: devices, variants and scenes of the app, rendered to
// PNG with real fonts (tools/design_catalog/README.md). Only data here;
// rendering is in design_catalog_test.dart, the gallery in gallery.dart.
// Every name, size and account below is a made-up placeholder: the
// repository is public (INVARIANTS.md #24).

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

/// A screen size the app runs at.
enum Device {
  phone('phone', 'Телефон, портрет', Size(412, 915), 2, false),
  phoneLand('phone-land', 'Телефон, альбом', Size(915, 412), 2, false),
  tablet('tablet', 'Планшет, портрет', Size(800, 1280), 1.5, false),
  tabletLand('tablet-land', 'Планшет, альбом', Size(1280, 800), 1.5, false),
  pcNarrow('pc-narrow', 'ПК, узкое окно', Size(520, 760), 1, true),
  pc('pc', 'ПК, среднее окно', Size(1280, 800), 1, true),
  pcWide('pc-wide', 'ПК, широкое окно', Size(1920, 1080), 1, true);

  const Device(this.id, this.label, this.size, this.dpr, this.desktop);
  final String id;
  final String label;

  /// Logical pixels (dp).
  final Size size;
  final double dpr;
  final bool desktop;

  UiPlatform get platform => desktop ? UiPlatform.windows : UiPlatform.android;
  TargetPlatform get target =>
      desktop ? TargetPlatform.windows : TargetPlatform.android;
}

/// Which part of the catalog a shot belongs to (a gallery filter).
enum Matrix {
  base('Основное'),
  font('Размер шрифта'),
  language('Язык'),
  themes('Темы'),
  amoled('Чёрный фон'),
  materialYou('Material You'),
  sizes('Размеры окна');

  const Matrix(this.label);
  final String label;
}

/// One look of the app: device, mode, theme, font size, language.
@immutable
final class Variant {
  const Variant(
    this.matrix,
    this.device,
    this.mode, {
    this.muse = MuseTheme.mnemosyne,
    this.amoled = false,
    this.dynamicColor = false,
    this.wallpaper,
    this.font = 100,
    this.lang = 'ru',
    this.parts = true,
  });

  final Matrix matrix;
  final Device device;

  /// `light` or `dark`.
  final String mode;
  final MuseTheme muse;
  final bool amoled;

  /// «Цвета из обоев» on; [wallpaper] null: the system gave no colors.
  final bool dynamicColor;
  final Wallpaper? wallpaper;

  /// System text scale, percent.
  final int font;
  final String lang;

  /// Long lists are shot in several parts (scrolled); off for matrices
  /// that only show the look.
  final bool parts;

  String get themeId {
    if (dynamicColor) return 'you-${wallpaper?.id ?? 'none'}';
    return amoled ? '${muse.id}-amoled' : muse.id;
  }

  String get themeLabel {
    if (dynamicColor) {
      return wallpaper == null
          ? 'Material You, обои без цветов'
          : 'Material You, обои «${wallpaper!.label}»';
    }
    final name = _museNames[muse]!;
    return amoled ? '$name, чёрный фон' : name;
  }

  /// `phone-dark-photos-feed-200pct.png`; the theme is named when it is
  /// not the default one, the language when it is not Russian.
  String fileName(String scene, int? part) {
    final b = StringBuffer('${device.id}-$mode');
    if (themeId != MuseTheme.mnemosyne.id) b.write('-$themeId');
    b.write('-$scene');
    if (part != null) b.write('-p$part');
    b.write('-${font}pct');
    if (lang != 'ru') b.write('-$lang');
    return '$b.png';
  }
}

/// Sample wallpaper accents for Material You.
enum Wallpaper {
  sea('sea', 'море', Color(0xFF3F6FD8)),
  forest('forest', 'лес', Color(0xFF4E8A3E)),
  flowers('flowers', 'цветы', Color(0xFFC04B7A));

  const Wallpaper(this.id, this.label, this.color);
  final String id;
  final String label;
  final Color color;
}

const _museNames = {
  MuseTheme.mnemosyne: 'Мнемосина',
  MuseTheme.calliope: 'Каллиопа',
  MuseTheme.clio: 'Клио',
  MuseTheme.erato: 'Эрато',
  MuseTheme.euterpe: 'Евтерпа',
  MuseTheme.melpomene: 'Мельпомена',
  MuseTheme.polyhymnia: 'Полигимния',
  MuseTheme.terpsichore: 'Терпсихора',
  MuseTheme.thalia: 'Талия',
  MuseTheme.urania: 'Урания',
};

/// Made-up profiles for the scenes with two profiles.
ProfileList fakeProfiles({bool longName = false}) {
  ProfileRecord p(String id, String name, int n) => ProfileRecord(
    id: id,
    name: name,
    chatId: -1000000000000 - n,
    storageId: Uint8List.fromList(List.filled(16, n)),
    deviceId: Uint8List.fromList(List.filled(16, n + 1)),
  );
  return ProfileList([
    p(
      'p-0a0b0c0d',
      longName ? 'Семейный архив фотографий и документов 2019–2026' : 'Личное',
      1,
    ),
    p('p-1a1b1c1d', 'Работа', 2),
  ], defaultId: 'p-0a0b0c0d');
}

/// A storage that keeps synchronised settings in memory: the settings
/// of a profile look as they will once the first run (3b) connects one.
final class FakeStorageSettings implements StorageSettings {
  final Map<String, Map<String, Object?>> _v = {'app': {}, 'profile': {}};

  @override
  Map<String, Object?> all(String scope) => {...?_v[scope]};

  @override
  Future<void> write(String scope, String key, Object? value) async {
    if (value == null) {
      _v[scope]?.remove(key);
    } else {
      (_v[scope] ??= {})[key] = value;
    }
  }
}

/// A settings file that cannot be written (full disk, read-only folder).
final class FailingSettingsFile implements SettingsFile {
  @override
  Future<Map<String, Object?>?> read() async => null;

  @override
  Future<void> write(Map<String, Object?> d) async =>
      throw const FileSystemLikeError();
}

final class FileSystemLikeError implements Exception {
  const FileSystemLikeError();
}

/// Screens of later stages: listed in the gallery as «ещё не готово».
const notReadyYet = [
  (
    'Мастер первого запуска',
    'этап 3b: вход в Telegram, создание или '
        'подключение хранилища, ключ восстановления',
  ),
  ('Экран блокировки (PIN, пароль, биометрия)', 'этап 3b'),
  ('Лента фото, альбомы, места, воспоминания с настоящими фото', 'этап 5'),
  ('Проводник файлов, панель «Сведения», drag & drop', 'этап 4a'),
  ('Очередь загрузок с прогрессом', 'этап 4a'),
  ('Общий доступ: ссылки, каналы шаринга', 'этап 6'),
  (
    'Бэкап устройства и ПК, «Освободить место», корзина, скрытая папка',
    'этапы 5–8',
  ),
  ('Командная палитра (Ctrl+K), свой заголовок окна, трей', 'этап 7b'),
  (
    'Диалоги ввода текста, числа и времени в настройках',
    'появятся вместе '
        'с настройками, которые их используют (сейчас такие пункты «скоро»)',
  ),
  ('Иконка приложения «кносская монета»', 'финальный вектор ещё не готов'),
];
