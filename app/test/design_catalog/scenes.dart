// Scenes of the design catalog: where to go and what to open, on top of
// the whole app with a memory settings file and no native code.

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/account/account_state.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/diag/diag_providers.dart';
import 'package:mnemos/src/providers.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'catalog.dart';

/// What a scene needs before the app starts.
final class Prep {
  Prep({
    this.settings = const {},
    this.twoProfiles = false,
    this.longProfileName = false,
    this.storage = false,
    this.failingFile = false,
    this.diagnostics = DiagState.ok,
  });

  final Map<String, Object?> settings;
  final bool twoProfiles;
  final bool longProfileName;
  final bool storage;
  final bool failingFile;
  final DiagState diagnostics;
}

enum DiagState { ok, loading, error }

typedef SceneRun = Future<void> Function(WidgetTester t, SceneCtx c);

final class SceneCtx {
  SceneCtx(this.tester, this.lang);
  final WidgetTester tester;
  final String lang;

  bool get en => lang == 'en';

  ProviderContainer get container =>
      ProviderScope.containerOf(tester.element(find.byType(MnemosApp)));

  Future<void> go(String path) async {
    container.read(routerProvider).go(path);
    await tester.pumpAndSettle();
  }

  Future<void> tapKey(String key) async {
    final f = find.byKey(ValueKey(key));
    await _reveal(f);
    await tester.tap(f.first);
    await tester.pumpAndSettle();
  }

  Future<void> tapText(String text) async {
    await tester.tap(find.text(text).last);
    await tester.pumpAndSettle();
  }

  /// Scrolls the page's list until [f] is built and on screen.
  Future<void> _reveal(Finder f) async {
    if (f.evaluate().isEmpty) {
      // The page's list: the last one, after the PC side panel.
      final list = find
          .byWidgetPredicate(
            (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
          )
          .hitTestable();
      await tester.scrollUntilVisible(
        f,
        300,
        scrollable: list.last,
        maxScrolls: 200,
      );
    }
    await tester.ensureVisible(f.first);
    await tester.pumpAndSettle();
  }

  Future<void> account(AccountStatus s, {String? appeal}) async {
    container
        .read(accountNoticesProvider.notifier)
        .onEvent(AccountStateChanged('p-0a0b0c0d', s, appealLink: appeal));
    await tester.pumpAndSettle();
  }

  Future<void> tabs(int index) async {
    final tabs = find.byType(Tab);
    await tester.tap(tabs.at(index));
    await tester.pumpAndSettle();
  }
}

/// One screen or state of the app.
final class Scene {
  const Scene(
    this.id,
    this.group,
    this.title,
    this.run, {
    this.prep,
    this.on,
    this.parts = true,
  });

  final String id;

  /// Gallery section.
  final String group;
  final String title;
  final SceneRun run;
  final Prep Function()? prep;

  /// Devices it exists on (null: all).
  final bool Function(Device d)? on;

  /// Long lists are shot in parts.
  final bool parts;
}

bool _desktop(Device d) => d.desktop;
bool _mobile(Device d) => !d.desktop;

const gSections = 'Разделы';
const gExtras = 'Экраны «Ещё» и быстрого доступа';
const gSettings = 'Настройки';
const gDialogs = 'Диалоги и сообщения';
const gAbout = 'О\u00a0программе';
const gAccount = 'Ограничения аккаунта Telegram';
const gStates = 'Особые состояния';

/// Settings categories shown on [d]: only those with settings there.
List<SettingCategory> categoriesOn(Device d) {
  final store = SettingsStore(MemorySettingsFile(), platform: d.platform);
  final visible = visibleSettings(store, showSoon: true).toList();
  return [
    for (final c in SettingCategory.values)
      if (visible.any((s) => s.category == c)) c,
  ];
}

const _categoryNames = {
  SettingCategory.appearance: 'Внешний вид',
  SettingCategory.interface: 'Интерфейс и\u00a0навигация',
  SettingCategory.photos: 'Фото',
  SettingCategory.photoBackup: 'Бэкап фото и\u00a0видео',
  SettingCategory.deviceBackup: 'Бэкап устройства',
  SettingCategory.pcBackup: 'Бэкап ПК',
  SettingCategory.transfer: 'Передача и\u00a0сеть',
  SettingCategory.storage: 'Хранилище и\u00a0кэш',
  SettingCategory.sharing: 'Общий доступ',
  SettingCategory.trash: 'Корзина',
  SettingCategory.security: 'Безопасность',
  SettingCategory.profiles: 'Профили и\u00a0Telegram',
  SettingCategory.devices: 'Синхронизация устройств',
  SettingCategory.notifications: 'Уведомления',
  SettingCategory.window: 'Окно и\u00a0система',
  SettingCategory.data: 'Данные и\u00a0обслуживание',
  SettingCategory.energy: 'Энергия и\u00a0трафик',
  SettingCategory.diagnostics: 'Диагностика и\u00a0обновления',
};

/// Every scene of the catalog, in gallery order.
final List<Scene> allScenes = [
  // Sections --------------------------------------------------------------
  Scene('photos-feed', gSections, 'Фото → Лента (пусто)', (t, c) async {
    await c.go('/photos');
  }),
  for (final (i, id, name) in [
    (1, 'albums', 'Альбомы'),
    (2, 'places', 'Места'),
    (3, 'memories', 'Воспоминания'),
  ])
    Scene('photos-$id', gSections, 'Фото → $name (пусто)', (t, c) async {
      await c.go('/photos');
      await c.tabs(i);
    }),
  Scene('files', gSections, 'Файлы (пусто)', (t, c) => c.go('/files')),
  Scene(
    'transfers',
    gSections,
    'Загрузки (пусто)',
    (t, c) => c.go('/transfers'),
  ),
  Scene(
    'shared-by-me',
    gSections,
    'Общие → Я поделился (пусто)',
    (t, c) => c.go('/shared'),
  ),
  Scene('shared-with-me', gSections, 'Общие → Доступные мне (пусто)', (
    t,
    c,
  ) async {
    await c.go('/shared');
    await c.tabs(1);
  }),
  Scene('more', gSections, 'Ещё', (t, c) => c.go('/more')),

  // «Ещё» and quick access (placeholders of later stages) -----------------
  for (final (id, name, on) in [
    ('favorites', 'Избранное', _desktop),
    ('recent', 'Недавние', _desktop),
    ('pc-backup', 'Бэкап ПК', _desktop),
    ('device-backup', 'Бэкап устройства', _mobile),
    ('free-space', 'Освободить место', _mobile),
    ('hidden', 'Скрытая папка', null),
    ('trash', 'Корзина', null),
    ('export', 'Экспорт', _mobile),
  ])
    Scene(
      'extra-$id',
      gExtras,
      '$name (заглушка «скоро»)',
      (t, c) => c.go('/more/$id'),
      on: on,
    ),

  // Settings --------------------------------------------------------------
  Scene('settings', gSettings, 'Настройки: категории', (t, c) async {
    await c.go('/more/settings');
  }),
  Scene('settings-search', gSettings, 'Поиск по настройкам', (t, c) async {
    await c.go('/more/settings');
    await _search(t, c.en ? 'theme' : 'тем');
  }),
  Scene('settings-search-empty', gSettings, 'Поиск: ничего не найдено', (
    t,
    c,
  ) async {
    await c.go('/more/settings');
    await _search(t, c.en ? 'qwerty' : 'йцукен');
  }),
  for (final cat in SettingCategory.values)
    Scene(
      'settings-${cat.id}',
      gSettings,
      'Настройки → ${_categoryNames[cat]}',
      (t, c) => c.go('/more/settings/${cat.id}'),
      on: (d) => categoriesOn(d).contains(cat),
    ),
  Scene(
    'settings-profiles-storage',
    gSettings,
    'Профили и Telegram, когда хранилище подключено',
    (t, c) async {
      await c.go('/more/settings/profiles');
    },
    prep: () => Prep(storage: true),
  ),
  Scene(
    'settings-trash-storage',
    gSettings,
    'Корзина, когда хранилище подключено',
    (t, c) async {
      await c.go('/more/settings/trash');
    },
    prep: () => Prep(storage: true),
  ),
  Scene('theme-picker', gSettings, 'Выбор цветовой темы', (t, c) async {
    await c.go('/more/settings/theme');
  }),
  Scene('hotkeys', gSettings, 'Горячие клавиши', (t, c) async {
    await c.go('/more/settings/hotkeys');
  }, on: _desktop),

  // Dialogs ---------------------------------------------------------------
  Scene('dialog-theme-mode', gDialogs, 'Выбор из списка: режим темы', (
    t,
    c,
  ) async {
    await c.go('/more/settings/appearance');
    await c.tapKey('setting-theme_mode');
  }, parts: false),
  Scene('dialog-language', gDialogs, 'Выбор из списка: язык', (t, c) async {
    await c.go('/more/settings/appearance');
    await c.tapKey('setting-language');
  }, parts: false),
  Scene('dialog-number', gDialogs, 'Число: одновременные передачи', (
    t,
    c,
  ) async {
    await c.go('/more/settings/transfer');
    await c.tapKey('setting-parallel_transfers');
  }, parts: false),
  Scene('dialog-cost', gDialogs, 'Предупреждение о батарее и трафике', (
    t,
    c,
  ) async {
    await c.go('/more/settings/energy');
    await c.tapKey('setting-always_online');
  }, parts: false),
  Scene('snackbar-soon', gDialogs, 'Сообщение «скоро» у неготового пункта', (
    t,
    c,
  ) async {
    await c.go('/more/settings/transfer');
    await c.tapKey('setting-proxy');
  }, parts: false),
  Scene(
    'dialog-export',
    gDialogs,
    'Экспорт настроек',
    (t, c) async {
      await c.go('/more/settings/data');
      await c.tapKey('setting-settings_export');
    },
    prep: () => Prep(
      settings: {
        'parallel_transfers': 3,
        'retries': 10,
        'caution_mode': 'gentle',
        'animations': false,
      },
    ),
    parts: false,
  ),
  Scene('dialog-import', gDialogs, 'Импорт настроек', (t, c) async {
    await c.go('/more/settings/data');
    await c.tapKey('setting-settings_import');
  }, parts: false),
  Scene('dialog-import-error', gDialogs, 'Импорт: не файл настроек', (
    t,
    c,
  ) async {
    await c.go('/more/settings/data');
    await c.tapKey('setting-settings_import');
    await t.enterText(
      find.descendant(
        of: find.byKey(const ValueKey('import-text')),
        matching: find.byType(EditableText),
      ),
      '{ это не настройки',
    );
    await t.tap(find.byKey(const ValueKey('import-apply')));
    await t.pumpAndSettle();
  }, parts: false),
  Scene('dialog-reset', gDialogs, 'Сброс настроек: подтверждение', (
    t,
    c,
  ) async {
    await c.go('/more/settings/data');
    await c.tapKey('setting-settings_reset');
  }, parts: false),
  Scene(
    'settings-save-failed',
    gStates,
    'Настройки не сохраняются (диск полон или только чтение)',
    (t, c) async {
      await c.go('/more/settings');
      final store = c.container.read(settingsStoreProvider);
      await store.set('animations', false);
      await t.pumpAndSettle();
    },
    prep: () => Prep(failingFile: true),
  ),

  // About -----------------------------------------------------------------
  Scene('about', gAbout, 'О\u00a0программе', (t, c) => c.go('/more/about')),
  // Requirements 8.6: the report (no mockup, docs/design/DEVIATIONS.md).
  Scene('report', gAbout, 'Сообщить об ошибке', (t, c) async {
    c.container.read(appDiagProvider)
      ..line('profile open refused: ChannelError 400 (CHANNEL_PRIVATE)')
      ..event(DiagLevel.error, 'dart error', {
        'type': const SafeText('StateError'),
        'error': const SafeText('Bad state: No element'),
        'stack': const SafeText(
          '#0      List.first (dart:core-patch/growable_array.dart)\n'
          '#1      main (package:mnemos/main.dart:30:3)',
        ),
      });
    await c.go('/more/report');
  }),
  Scene('report-offer', gStates, 'После сбоя: предложение отчёта', (
    t,
    c,
  ) async {
    c.container.read(crashOfferProvider.notifier).found();
    await t.pumpAndSettle();
  }),
  Scene('about-components', gAbout, 'О программе → Компоненты', (t, c) async {
    await c.go('/more/about');
    await t.tap(find.byType(ExpansionTile));
    await t.pumpAndSettle();
  }),
  Scene(
    'about-components-loading',
    gStates,
    'Компоненты: идёт проверка',
    (t, c) async {
      await c.go('/more/about');
      await t.tap(find.byType(ExpansionTile));
      await t.pump(const Duration(milliseconds: 400));
    },
    prep: () => Prep(diagnostics: DiagState.loading),
    parts: false,
  ),
  Scene(
    'about-components-error',
    gStates,
    'Компоненты: ошибка проверки',
    (t, c) async {
      await c.go('/more/about');
      await t.tap(find.byType(ExpansionTile));
      await t.pumpAndSettle();
    },
    prep: () => Prep(diagnostics: DiagState.error),
    parts: false,
  ),
  Scene('about-licenses', gAbout, 'Лицензии', (t, c) async {
    await c.go('/more/about');
    await t.tap(find.byIcon(Icons.gavel_outlined));
    await t.pumpAndSettle();
    // The list of licenses is read and parsed off the fake clock.
    for (var i = 0; i < 20; i++) {
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await t.pump(const Duration(milliseconds: 100));
    }
    await t.pumpAndSettle();
  }, parts: false),
  Scene('about-easter-hint', gAbout, 'Пасхалка: подсказка «Ещё 3…»', (
    t,
    c,
  ) async {
    await c.go('/more/about');
    for (var i = 0; i < 4; i++) {
      await t.tap(find.byKey(const ValueKey('about-version')));
      await t.pump(const Duration(milliseconds: 100));
    }
    await t.pumpAndSettle();
  }, parts: false),
  Scene('about-easter-poem', gAbout, 'Пасхалка: стих «Мнемосина»', (
    t,
    c,
  ) async {
    await c.go('/more/about');
    for (var i = 0; i < 7; i++) {
      await t.tap(find.byKey(const ValueKey('about-version')));
      await t.pump(const Duration(milliseconds: 100));
    }
    await t.pumpAndSettle();
  }, parts: false),

  // Account restrictions (3d) ---------------------------------------------
  for (final (id, s, name) in [
    ('spam', AccountStatus.spam, 'спам-ограничение'),
    ('frozen', AccountStatus.frozen, 'заморозка'),
    ('gone', AccountStatus.gone, 'аккаунт удалён'),
    ('session', AccountStatus.sessionEnded, 'сеанс завершён'),
  ]) ...[
    Scene('banner-$id', gAccount, 'Баннер: $name', (t, c) async {
      await c.go('/photos');
      await c.account(s);
    }, parts: false),
    Scene('notice-$id', gAccount, 'Окно «Подробнее»: $name', (t, c) async {
      await c.go('/photos');
      await c.account(s);
      await c.tapKey('account-details');
    }, parts: false),
  ],
  Scene(
    'notice-frozen-appeal',
    gAccount,
    'Окно «Подробнее»: заморозка со ссылкой апелляции',
    (t, c) async {
      await c.go('/photos');
      await c.account(
        AccountStatus.frozen,
        appeal: 'https://t.me/example_appeal_link',
      );
      await c.tapKey('account-details');
    },
    parts: false,
  ),
  Scene(
    'banner-profile',
    gAccount,
    'Баннер с именем профиля (профилей больше одного)',
    (t, c) async {
      await c.go('/files');
      await c.account(AccountStatus.spam);
    },
    prep: () => Prep(twoProfiles: true),
    parts: false,
  ),
  Scene(
    'banner-profile-long',
    gAccount,
    'Баннер: очень длинное имя профиля',
    (t, c) async {
      await c.go('/more/settings');
      await c.account(AccountStatus.frozen);
    },
    prep: () => Prep(twoProfiles: true, longProfileName: true),
    parts: false,
  ),
];

Future<void> _search(WidgetTester t, String q) async {
  await t.enterText(
    find.descendant(
      of: find.byKey(const ValueKey('settings-search')),
      matching: find.byType(EditableText),
    ),
    q,
  );
  await t.pumpAndSettle();
  // The caret blinks: hide it from the picture.
  FocusManager.instance.primaryFocus?.unfocus();
  await t.pumpAndSettle();
}

/// Never completes: the «checking…» state of «Компоненты».
Future<T> pending<T>() => Completer<T>().future;
