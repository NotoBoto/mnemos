// ignore: unused_import
import 'package:intl/intl.dart' as intl;

import 'mnemos_localizations.dart';

// ignore_for_file: type=lint

/// The translations for Russian (`ru`).
class MnemosL10nRu extends MnemosL10n {
  MnemosL10nRu([String locale = 'ru']) : super(locale);

  @override
  String nDays(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count дней',
      few: '$count дня',
      one: '$count день',
    );
    return '$_temp0';
  }

  @override
  String nHours(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count часов',
      few: '$count часа',
      one: '$count час',
    );
    return '$_temp0';
  }

  @override
  String nMinutes(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count минут',
      few: '$count минуты',
      one: '$count минута',
    );
    return '$_temp0';
  }

  @override
  String nMonths(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count месяцев',
      few: '$count месяца',
      one: '$count месяц',
    );
    return '$_temp0';
  }

  @override
  String nSeconds(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count секунд',
      few: '$count секунды',
      one: '$count секунда',
    );
    return '$_temp0';
  }

  @override
  String nFiles(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count файлов',
      few: '$count файла',
      one: '$count файл',
    );
    return '$_temp0';
  }

  @override
  String nKb(int count) {
    return '$count КБ';
  }

  @override
  String nMb(int count) {
    return '$count МБ';
  }

  @override
  String nGb(int count) {
    return '$count ГБ';
  }

  @override
  String nMbit(int count) {
    return '$count Мбит/с';
  }

  @override
  String nPercent(int count) {
    return '$count%';
  }

  @override
  String get navPhotos => 'Фото';

  @override
  String get navFiles => 'Файлы';

  @override
  String get navTransfers => 'Загрузки';

  @override
  String get navShared => 'Общие';

  @override
  String get navMore => 'Ещё';

  @override
  String get navSettings => 'Настройки';

  @override
  String get navFavorites => 'Избранное';

  @override
  String get navRecent => 'Недавние';

  @override
  String get navPcBackup => 'Бэкап ПК';

  @override
  String get navHiddenFolder => 'Скрытая папка';

  @override
  String get navTrash => 'Корзина';

  @override
  String get navDeviceBackup => 'Бэкап устройства';

  @override
  String get navFreeSpace => 'Освободить место';

  @override
  String get navExport => 'Экспорт';

  @override
  String get navAbout => 'О программе';

  @override
  String get photosFeed => 'Лента';

  @override
  String get photosAlbums => 'Альбомы';

  @override
  String get photosPlaces => 'Места';

  @override
  String get photosMemories => 'Воспоминания';

  @override
  String get sharedByMe => 'Я поделился';

  @override
  String get sharedWithMe => 'Доступные мне';

  @override
  String get emptyPhotos => 'Здесь появятся ваши фото и видео';

  @override
  String get emptyFiles => 'Здесь появятся ваши файлы и папки';

  @override
  String get emptyTransfers => 'Загрузок и скачиваний пока нет';

  @override
  String get emptyShared => 'Пока ничего не открыто для других';

  @override
  String get emptyScreen => 'Этот раздел появится позже';

  @override
  String get dropHint => 'Отпустите, чтобы загрузить сюда';

  @override
  String get lostFolderName => 'Потерянные';

  @override
  String get conflictCopyLabel => 'Копия конфликта';

  @override
  String conflictCopyOf(String name) {
    return 'Копия конфликта файла «$name»';
  }

  @override
  String get catAppearance => 'Внешний вид';

  @override
  String get catInterface => 'Интерфейс и навигация';

  @override
  String get catPhotos => 'Фото';

  @override
  String get catPhotoBackup => 'Бэкап фото и видео';

  @override
  String get catDeviceBackup => 'Бэкап устройства';

  @override
  String get catPcBackup => 'Бэкап ПК';

  @override
  String get catTransfer => 'Передача и сеть';

  @override
  String get catStorage => 'Хранилище и кэш';

  @override
  String get catSharing => 'Общий доступ';

  @override
  String get catTrash => 'Корзина';

  @override
  String get catSecurity => 'Безопасность';

  @override
  String get catProfiles => 'Профили и Telegram';

  @override
  String get catDevices => 'Синхронизация устройств';

  @override
  String get catNotifications => 'Уведомления';

  @override
  String get catWindow => 'Окно и система';

  @override
  String get catData => 'Данные и обслуживание';

  @override
  String get catEnergy => 'Энергия и трафик';

  @override
  String get catDiagnostics => 'Диагностика и обновления';

  @override
  String get museMnemosyne => 'Мнемосина';

  @override
  String get museAttrMnemosyne => 'память, золото';

  @override
  String get museCalliope => 'Каллиопа';

  @override
  String get museAttrCalliope => 'эпос, царский пурпур';

  @override
  String get museClio => 'Клио';

  @override
  String get museAttrClio => 'история, сепия свитка';

  @override
  String get museErato => 'Эрато';

  @override
  String get museAttrErato => 'любовная лирика, роза';

  @override
  String get museEuterpe => 'Евтерпа';

  @override
  String get museAttrEuterpe => 'музыка, небесная флейта';

  @override
  String get museMelpomene => 'Мельпомена';

  @override
  String get museAttrMelpomene => 'трагедия, кровь и вино';

  @override
  String get musePolyhymnia => 'Полигимния';

  @override
  String get museAttrPolyhymnia => 'гимны, туманное покрывало';

  @override
  String get museTerpsichore => 'Терпсихора';

  @override
  String get museAttrTerpsichore => 'танец, закат';

  @override
  String get museThalia => 'Талия';

  @override
  String get museAttrThalia => 'комедия, венок плюща';

  @override
  String get museUrania => 'Урания';

  @override
  String get museAttrUrania => 'астрономия, звёздная бирюза';

  @override
  String get oSystem => 'Как в системе';

  @override
  String get oLight => 'Светлая';

  @override
  String get oDark => 'Тёмная';

  @override
  String get oCompact => 'Компактная';

  @override
  String get oStandard => 'Обычная';

  @override
  String get oComfortable => 'Просторная';

  @override
  String get oDmy => 'ДД.ММ.ГГГГ';

  @override
  String get oYmd => 'ГГГГ-ММ-ДД';

  @override
  String get oDecimal => 'КБ = 1000 байт';

  @override
  String get oBinary => 'КБ = 1024 байта';

  @override
  String get oList => 'Список';

  @override
  String get oGrid => 'Сетка';

  @override
  String get oByName => 'По имени';

  @override
  String get oByDate => 'По дате';

  @override
  String get oBySize => 'По размеру';

  @override
  String get oByType => 'По типу';

  @override
  String get oAlways => 'Всегда';

  @override
  String get oOnButton => 'По кнопке';

  @override
  String get oHidden => 'Скрыта';

  @override
  String get oDestructiveOnly => 'Только для удаления';

  @override
  String get oNever => 'Никогда';

  @override
  String get oByDay => 'По дням';

  @override
  String get oByMonth => 'По месяцам';

  @override
  String get oByYear => 'По годам';

  @override
  String get oInOrder => 'По порядку';

  @override
  String get oRandom => 'Случайно';

  @override
  String get oFade => 'Растворение';

  @override
  String get oSlide => 'Сдвиг';

  @override
  String get oNoTransition => 'Без перехода';

  @override
  String get oBlur => 'Размывать';

  @override
  String get oHide => 'Скрывать';

  @override
  String get oShowAlways => 'Показывать всегда';

  @override
  String get oWifiOnly => 'Только Wi-Fi';

  @override
  String get oWifiAndMobile => 'Wi-Fi и мобильная сеть';

  @override
  String get oGentle => 'Щадящий';

  @override
  String get oNormal => 'Обычный';

  @override
  String get oAsk => 'Спрашивать';

  @override
  String get oConflictCopy => 'Сохранять копию конфликта';

  @override
  String get oLastWins => 'Последняя правка побеждает';

  @override
  String get oStable => 'Стабильные';

  @override
  String get oBeta => 'Бета';

  @override
  String get oNoLimit => 'Без ограничения';

  @override
  String get oAnyCharge => 'Любой';

  @override
  String get oManualOnly => 'Только вручную';

  @override
  String get oOff => 'Выключено';

  @override
  String get oNeverPurge => 'Не очищать';

  @override
  String get oNoExpiry => 'Бессрочно';

  @override
  String get oImmediately => 'Сразу';

  @override
  String get oHourly => 'Каждый час';

  @override
  String get oDaily => 'Каждый день';

  @override
  String get oWeekly => 'Раз в неделю';

  @override
  String get oMonthly => 'Раз в месяц';

  @override
  String get oManual => 'Вручную';

  @override
  String get sThemeMode => 'Режим';

  @override
  String get sTheme => 'Цветовая тема';

  @override
  String get dTheme => 'Мнемосина и девять муз';

  @override
  String get sDynamicColor => 'Цвета из обоев';

  @override
  String get dDynamicColor => 'Material You, Android 12 и новее';

  @override
  String get sAmoled => 'Чёрный фон';

  @override
  String get dAmoled => 'Для экранов AMOLED в тёмном режиме';

  @override
  String get sTextScale => 'Размер текста';

  @override
  String get dTextScale => 'Поверх системного размера шрифта';

  @override
  String get sDensity => 'Плотность интерфейса';

  @override
  String get sLanguage => 'Язык';

  @override
  String get sDateFormat => 'Формат даты';

  @override
  String get sSizeUnits => 'Единицы размера';

  @override
  String get sShowExtensions => 'Показывать расширения файлов';

  @override
  String get sAnimations => 'Анимации';

  @override
  String get dAnimations =>
      'Выключаются и системной настройкой «уменьшить движение»';

  @override
  String get sStartSection => 'Стартовый раздел';

  @override
  String get sTabsLayout => 'Порядок и видимость вкладок';

  @override
  String get sFilesView => 'Вид файлов по умолчанию';

  @override
  String get sViewPerFolder => 'Запоминать вид для каждой папки';

  @override
  String get sSort => 'Сортировка';

  @override
  String get sFoldersFirst => 'Папки сверху';

  @override
  String get sPhotoColumns => 'Колонки в сетке фото';

  @override
  String get sDetailsPanel => 'Панель «Сведения»';

  @override
  String get sConfirmActions => 'Подтверждения действий';

  @override
  String get sFeedGrouping => 'Группировка ленты';

  @override
  String get sShowNotUploaded => 'Показывать незагруженные фото';

  @override
  String get sMemories => 'Воспоминания';

  @override
  String get sPlacesMap => 'Карта мест';

  @override
  String get sAutoplayVideo => 'Автовоспроизведение видео';

  @override
  String get sLivePhotos => 'Живые фото';

  @override
  String get sSlideshowInterval => 'Интервал слайд-шоу';

  @override
  String get sSlideshowOrder => 'Порядок слайд-шоу';

  @override
  String get sSlideshowTransition => 'Переходы слайд-шоу';

  @override
  String get sPhotoFrame => 'Режим фоторамки';

  @override
  String get sMemoryWidgetLocked => 'Виджет «Воспоминание дня» при блокировке';

  @override
  String get dMemoryWidgetLocked => 'Что показывать, пока Mnemos заблокирован';

  @override
  String get sBackupEnabled => 'Бэкап фото и видео';

  @override
  String get sBackupFolders => 'Папки';

  @override
  String get sBackupNetwork => 'Сеть';

  @override
  String get sBackupMobileLimit => 'Лимит мобильного трафика в месяц';

  @override
  String get sBackupChargingOnly => 'Только при зарядке';

  @override
  String get sBackupMinBattery => 'Минимальный заряд';

  @override
  String get sBackupVideoWifiOnly => 'Видео только по Wi-Fi';

  @override
  String get sBackupMaxFile => 'Лимит размера файла';

  @override
  String get sSyncNow => 'Синхронизировать сейчас';

  @override
  String get dSyncNow => 'В обход ограничений сети и зарядки';

  @override
  String get sOfferTile => 'Добавить плитку в шторку';

  @override
  String get sDeviceBackupContacts => 'Контакты';

  @override
  String get sDeviceBackupSms => 'SMS';

  @override
  String get sDeviceBackupCalls => 'Журнал звонков';

  @override
  String get sDeviceBackupCalendar => 'Календарь';

  @override
  String get sDeviceBackupDocuments => 'Документы';

  @override
  String get sSchedule => 'Расписание';

  @override
  String get sDeviceBackupVersions => 'Сколько версий хранить';

  @override
  String get sPcBackupFolders => 'Папки';

  @override
  String get sPcBackupExcludes => 'Исключения';

  @override
  String get dPcBackupExcludes => 'Маски, например *.tmp';

  @override
  String get sSendToMenu => 'Пункт «Отправить в Mnemos»';

  @override
  String get sParallelTransfers => 'Одновременных загрузок';

  @override
  String get dParallelTransfers =>
      'Больше — быстрее, но выше риск ограничений Telegram';

  @override
  String get sUploadSpeedLimit => 'Лимит скорости отправки';

  @override
  String get sDownloadSpeedLimit => 'Лимит скорости скачивания';

  @override
  String get sProxy => 'Прокси';

  @override
  String get sCautionMode => 'Режим осторожности';

  @override
  String get dCautionMode => 'Щадящий — одна передача и паузы между запросами';

  @override
  String get sRetries => 'Повторы при ошибке';

  @override
  String get sDownloadFolder => 'Папка для скачивания';

  @override
  String get sAskSaveLocation => 'Спрашивать, куда сохранить';

  @override
  String get sThumbCache => 'Лимит кэша превью';

  @override
  String get sFileCache => 'Лимит кэша файлов';

  @override
  String get sCacheLocation => 'Расположение кэша';

  @override
  String get sOfflineFiles => 'Офлайн-файлы';

  @override
  String get sClearCache => 'Очистить кэш';

  @override
  String get sFreeSpaceRules => 'Правила «Освободить место»';

  @override
  String get sAutoCleanupRules => 'Правила автоочистки';

  @override
  String get dAutoCleanupRules => 'По умолчанию правил нет';

  @override
  String get sLinkExpiry => 'Срок ссылки по умолчанию';

  @override
  String get sOfferLinkPassword => 'Предлагать пароль для ссылки';

  @override
  String get sLiveFoldersDefault => 'Живые папки по умолчанию';

  @override
  String get sWarnSharedFolderAdd =>
      'Предупреждать при добавлении в общую папку';

  @override
  String get sShowSenderName => 'Показывать отправителя по имени';

  @override
  String get sStripGeo => 'Удалять геоданные';

  @override
  String get sRecreateShareChannel => 'Пересоздать канал шаринга';

  @override
  String get sReceivedMute => 'Полученные ссылки: выключать уведомления';

  @override
  String get sReceivedArchive => 'Полученные ссылки: архивировать чат';

  @override
  String get sReceivedMarkRead => 'Полученные ссылки: отмечать прочитанным';

  @override
  String get sReceivedExcludeFolders =>
      'Полученные ссылки: исключать из папок с непрочитанными';

  @override
  String get sLeaveAfterDownload => 'Выходить из канала после скачивания';

  @override
  String get sAskBeforeJoin => 'Спрашивать перед вступлением';

  @override
  String get sTrashDays => 'Срок хранения в корзине';

  @override
  String get dTrashDays => 'Общий для всех устройств хранилища';

  @override
  String get sLetheCaption => 'Подпись «Лета»';

  @override
  String get sEmptyTrash => 'Очистить корзину';

  @override
  String get sAppLock => 'Замок приложения';

  @override
  String get dAppLock => 'PIN, пароль приложения, биометрия';

  @override
  String get sProfileLock => 'Замок профиля';

  @override
  String get dProfileLock => 'В том числе строгий режим по паролю хранилища';

  @override
  String get sAutoLock => 'Автоблокировка';

  @override
  String get sLockOnScreenOff => 'Блокировать при блокировке экрана';

  @override
  String get sWipeAfterFailures =>
      'Стирать локальные данные после неверных попыток';

  @override
  String get dWipeAfterFailures =>
      'На ПК не защищает от того, кто заранее скопировал папку приложения. Данные в Telegram не затрагиваются';

  @override
  String get sWipeAttempts => 'Число попыток';

  @override
  String get sHideNamesWhenLocked =>
      'Скрывать имена файлов в уведомлениях, пока заблокировано';

  @override
  String get sSecureScreen => 'Запрет скриншотов';

  @override
  String get dSecureScreen => 'И скрытие содержимого в «Недавних»';

  @override
  String get sHiddenFolder => 'Скрытая папка';

  @override
  String get sPadSizes => 'Выравнивание размеров файлов';

  @override
  String get dPadSizes =>
      'Скрывает точный размер файлов от Telegram ценой лишнего трафика';

  @override
  String get sChangePassword => 'Сменить пароль хранилища';

  @override
  String get sNewRecoveryKey => 'Создать новый ключ восстановления';

  @override
  String get dNewRecoveryKey => 'Показать старый нельзя: он нигде не хранится';

  @override
  String get sRotateMainKey => 'Сменить главный ключ';

  @override
  String get dRotateMainKey =>
      'С полной перешифровкой; завершается не раньше чем через ~30 дней';

  @override
  String get sEndOtherSessions => 'Завершить сеансы на других устройствах';

  @override
  String get sProfilesList => 'Профили';

  @override
  String get sDefaultProfile => 'Профиль по умолчанию';

  @override
  String get sBackupProfilePriority => 'Приоритет профилей для бэкапа';

  @override
  String get sAccountAndChannel => 'Аккаунт и канал';

  @override
  String get sCustomApiId => 'Свой api_id';

  @override
  String get sAccountTtl => 'Срок самоуничтожения аккаунта';

  @override
  String get dAccountTtl =>
      'Telegram удаляет аккаунт, если в него долго не входить';

  @override
  String get sMirrorAccount => 'Зеркало во втором аккаунте';

  @override
  String get dMirrorAccount => 'Копия хранилища на случай блокировки аккаунта';

  @override
  String get sSaveFromTelegram => 'Сохранить из Telegram';

  @override
  String get sLogOut => 'Выйти';

  @override
  String get sDevicesList => 'Устройства';

  @override
  String get dDevicesList => 'Когда каждое выходило на связь';

  @override
  String get sLostDevice => 'Потеряно или украдено';

  @override
  String get dLostDevice => 'Отключить устройство от хранилища';

  @override
  String get sSendToDevices => '«Отправить на телефон / ПК»';

  @override
  String get sConflicts => 'Конфликты правок';

  @override
  String get dConflicts => 'Когда один файл изменён на двух устройствах';

  @override
  String get sSyncSettings => 'Синхронизировать настройки';

  @override
  String get dSyncSettings =>
      'Тема, язык и настройки профиля на всех устройствах';

  @override
  String get sNotifyBackupProgress => 'Ход бэкапа';

  @override
  String get sNotifyDone => 'Завершение';

  @override
  String get sNotifyErrors => 'Ошибки';

  @override
  String get sNotifyShared => 'Новые общие файлы';

  @override
  String get sQuietHours => 'Тихие часы';

  @override
  String get sQuietFrom => 'Начало';

  @override
  String get sQuietTo => 'Конец';

  @override
  String get sCloseToTray => 'Закрывать в трей';

  @override
  String get sAutostart => 'Автозапуск';

  @override
  String get sStartMinimized => 'Запускать свёрнутым';

  @override
  String get sHotkeys => 'Горячие клавиши';

  @override
  String get dHotkeys => 'Работают при любой раскладке';

  @override
  String get sCommandPalette => 'Командная палитра (Ctrl+K)';

  @override
  String get sWebdav => 'Локальный WebDAV';

  @override
  String get dWebdav => 'Только для этого компьютера (127.0.0.1)';

  @override
  String get sWebdavPort => 'Порт WebDAV';

  @override
  String get sWebdavPassword => 'Пароль WebDAV';

  @override
  String get sExportAll => 'Экспорт всего';

  @override
  String get sExportReminder => 'Напоминание об экспорте';

  @override
  String get sIntegrityEvery => 'Проверка целостности';

  @override
  String get dIntegrityEvery =>
      'Выборочная, в окне обслуживания (зарядка и Wi-Fi)';

  @override
  String get sIntegritySample => 'Объём проверки';

  @override
  String get sRecoveryKeyReminder => 'Напоминание о ключе восстановления';

  @override
  String get sRebuildIndex => 'Восстановить индекс';

  @override
  String get sCompactYearly => 'Сжимать историю раз в год';

  @override
  String get dCompactYearly => 'Автоматически, когда все устройства дочитали';

  @override
  String get sCompactNow => 'Сжать историю сейчас';

  @override
  String get sDiskMirror => 'Зеркало на диске или NAS';

  @override
  String get dDiskMirror => 'Зашифрованная копия хранилища в папке';

  @override
  String get sImportTakeout => 'Импорт из Google Takeout';

  @override
  String get sImportFolder => 'Импорт папки';

  @override
  String get sActionLog => 'Журнал действий';

  @override
  String get sStatistics => 'Статистика';

  @override
  String get sSettingsExport => 'Экспорт настроек';

  @override
  String get sSettingsImport => 'Импорт настроек';

  @override
  String get sSettingsReset => 'Сбросить настройки';

  @override
  String get dSettingsReset => 'Вернуть значения по умолчанию';

  @override
  String get sAlwaysOnline => 'Всегда на связи';

  @override
  String get dAlwaysOnline => 'Мгновенная синхронизация ценой батареи';

  @override
  String get sBgSyncInterval => 'Интервал фоновой синхронизации';

  @override
  String get dBgSyncInterval =>
      'Без «Всегда на связи» Mnemos просыпается только так';

  @override
  String get sRoamingPause => 'Пауза в роуминге';

  @override
  String get sHeavyOnChargerWifi =>
      'Тяжёлое обслуживание только на зарядке и по Wi-Fi';

  @override
  String get dHeavyOnChargerWifi => 'Выключать не рекомендуется';

  @override
  String get sCostWarnings => 'Предупреждать о расходе батареи и трафика';

  @override
  String get sResetDontAsk => 'Сбросить «больше не спрашивать»';

  @override
  String get sDiagLogSize => 'Размер журнала ошибок';

  @override
  String get sReportBug => 'Сообщить об ошибке';

  @override
  String get dReportBug =>
      'Вы увидите всё содержимое отчёта; Mnemos ничего не отправляет сам';

  @override
  String get sOfferReportAfterCrash => 'Предлагать отчёт после сбоя';

  @override
  String get sCheckUpdates => 'Проверять обновления';

  @override
  String get dCheckUpdates => 'Запрос к GitHub раскрывает ваш IP-адрес GitHub';

  @override
  String get sUpdateChannel => 'Канал обновлений';

  @override
  String get sCheckUpdatesNow => 'Проверить сейчас';

  @override
  String get settingsSearch => 'Поиск по настройкам';

  @override
  String get settingsNothingFound => 'Ничего не найдено';

  @override
  String get settingsSoon => 'скоро';

  @override
  String get settingsChangeFailed => 'Не удалось изменить настройку';

  @override
  String get settingsSaveFailed =>
      'Не удалось сохранить настройки на устройстве. Изменения действуют до перезапуска, следующее изменение попробует сохранить их снова.';

  @override
  String get settingsNeedsStorage =>
      'Станет доступно после подключения хранилища';

  @override
  String get settingsSynced => 'Синхронизируется';

  @override
  String settingsDependsOn(String name) {
    return 'Зависит от «$name»';
  }

  @override
  String get settingsFoldersNone => 'Не выбрано';

  @override
  String settingsFoldersCount(int count) {
    return 'Выбрано: $count';
  }

  @override
  String get settingsExportTitle => 'Экспорт настроек';

  @override
  String get settingsExportCopy => 'Скопировать';

  @override
  String get settingsExportSave => 'Сохранить файл';

  @override
  String get settingsExportCopied => 'Скопировано';

  @override
  String get settingsExportSaved => 'Файл сохранён';

  @override
  String get settingsExportNotSaved =>
      'Не удалось сохранить файл. Выберите другое место или скопируйте текст';

  @override
  String get settingsImportTitle => 'Импорт настроек';

  @override
  String get settingsImportPaste => 'Вставьте JSON или откройте файл';

  @override
  String get settingsImportOpen => 'Открыть файл';

  @override
  String get settingsImportApply => 'Импортировать';

  @override
  String settingsImportDone(int applied, int skipped) {
    return 'Применено: $applied. Пропущено: $skipped';
  }

  @override
  String get settingsImportBad => 'Это не файл настроек Mnemos';

  @override
  String get settingsResetTitle => 'Сбросить все настройки?';

  @override
  String get settingsResetBody =>
      'Настройки этого устройства вернутся к значениям по умолчанию. Синхронизируемые настройки изменятся и на других устройствах.';

  @override
  String get settingsResetDone => 'Настройки сброшены';

  @override
  String get settingsReset => 'Сбросить';

  @override
  String get cancel => 'Отмена';

  @override
  String get close => 'Закрыть';

  @override
  String get soonMessage => 'Появится в следующих версиях';

  @override
  String get themePickerTitle => 'Цветовая тема';

  @override
  String get themeSelected => 'Выбрана';

  @override
  String get previewFolder => 'Папка';

  @override
  String get previewFile => 'Документ.pdf';

  @override
  String get hotkeysTitle => 'Горячие клавиши';

  @override
  String get hotkeysNote =>
      'Сочетания работают при любой раскладке клавиатуры. Изменить их можно будет в следующих версиях.';

  @override
  String get hkGoPhotos => 'Перейти в «Фото»';

  @override
  String get hkGoFiles => 'Перейти в «Файлы»';

  @override
  String get hkGoTransfers => 'Перейти в «Загрузки»';

  @override
  String get hkGoShared => 'Перейти в «Общие»';

  @override
  String get hkSettings => 'Открыть настройки';

  @override
  String get hkSearch => 'Поиск';

  @override
  String get hkCopy => 'Копировать';

  @override
  String get hkCut => 'Вырезать';

  @override
  String get hkPaste => 'Вставить';

  @override
  String get hkSelectAll => 'Выделить всё';

  @override
  String get hkUndo => 'Отменить';

  @override
  String get hkRedo => 'Повторить';

  @override
  String get aboutVersion => 'Версия';

  @override
  String get aboutTagline =>
      'Зашифрованные файлы и фото в вашем канале Telegram';

  @override
  String get aboutTelegramApi => 'Mnemos использует Telegram API';

  @override
  String get aboutNotOfficial =>
      'Неофициальное приложение, не связанное с Telegram';

  @override
  String get aboutComponents => 'Компоненты';

  @override
  String get aboutLicenses => 'Лицензии';

  @override
  String get aboutLicense => 'Лицензия Mnemos: GPL-3.0';

  @override
  String aboutTapsLeft(int count) {
    return 'Ещё $count…';
  }

  @override
  String get componentsChecking => 'Проверка…';

  @override
  String get componentsNotFound => 'не найден';

  @override
  String get componentsOk => 'ок';

  @override
  String get componentsError => 'ошибка';

  @override
  String get componentsCrypto => 'Шифрование';

  @override
  String get componentsTdlibClient => 'Клиент TDLib';

  @override
  String get sRestrictionRecheck => 'Перепроверка ограничений аккаунта';

  @override
  String get dRestrictionRecheck =>
      'Если Telegram ограничил аккаунт, Mnemos проверяет, снято ли ограничение, не чаще этого и только когда и так на связи';

  @override
  String get accSpamTitle => 'Telegram ограничил аккаунт';

  @override
  String get accSpamWhat =>
      'Telegram посчитал аккаунт подозрительным и запретил ему публиковать. Новые файлы и изменения ждут на этом устройстве и не потеряются.';

  @override
  String get accFrozenTitle => 'Telegram заморозил аккаунт';

  @override
  String get accFrozenWhat =>
      'В замороженном аккаунте можно только смотреть. Новые файлы и изменения ждут на этом устройстве и не потеряются.';

  @override
  String get accGoneTitle => 'Аккаунт Telegram недоступен';

  @override
  String get accGoneWhat =>
      'Telegram заблокировал или удалил аккаунт. Хранилище в нём больше не открыть.';

  @override
  String get accSessionTitle => 'Сеанс Telegram завершён';

  @override
  String get accSessionWhat =>
      'Сеанс Mnemos в Telegram закрыт — например, его завершили на другом устройстве.';

  @override
  String get accWorksLabel => 'Что работает';

  @override
  String accSpamWorks(String hours) {
    return 'Просмотр и скачивание. Раз в $hours Mnemos осторожно проверяет, снято ли ограничение, и сам отправит всё, что ждёт.';
  }

  @override
  String get accFrozenWorks =>
      'Просмотр и скачивание, пока Telegram их разрешает. Когда заморозку снимут, Mnemos сам отправит всё, что ждёт.';

  @override
  String get accGoneWorks =>
      'Файлы, уже сохранённые на устройстве, остаются на месте.';

  @override
  String get accSessionWorks =>
      'Данные на устройстве и в канале не пострадали.';

  @override
  String get accTodoLabel => 'Что делать';

  @override
  String get accSpamTodo =>
      'Узнайте статус у официального бота @SpamBot в Telegram. Если ограничение ошибочное, подайте там апелляцию. Часто оно снимается само через несколько дней. Не создавайте новые аккаунты и не повторяйте действия — это продлевает ограничение.';

  @override
  String get accFrozenTodo =>
      'Подайте апелляцию в Telegram — по ссылке ниже или через бота @SpamBot. Без апелляции Telegram может удалить аккаунт: сохраните важное на диск (экспорт или зеркало на диске).';

  @override
  String get accGoneTodo =>
      'Восстановите хранилище из зеркала, если оно настроено. Причину можно узнать в поддержке Telegram.';

  @override
  String get accSessionTodo =>
      'Войдите в Telegram заново. Хранилище откроется с того же места.';

  @override
  String get accCopyAppeal => 'Скопировать ссылку на апелляцию';

  @override
  String get accCopySpamBot => 'Скопировать ссылку на @SpamBot';

  @override
  String get accCopied => 'Ссылка скопирована';

  @override
  String get accDetails => 'Подробнее';

  @override
  String get sMouseBackForward => 'Боковые кнопки мыши «назад» и «вперёд»';

  @override
  String get dMouseBackForward =>
      'Переходят назад и вперёд по истории, как в браузере';

  @override
  String get accOpenSpamBot => 'Открыть @SpamBot';

  @override
  String get accOpenAppeal => 'Подать апелляцию';

  @override
  String get accOpenFailed => 'Не удалось открыть ссылку — она скопирована';

  @override
  String accBannerOfProfile(String profile, String title) {
    return '$profile: $title';
  }
}
