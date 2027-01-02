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
      other: '$count дней',
      few: '$count дня',
      one: '$count день',
    );
    return '$_temp0';
  }

  @override
  String nHours(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count часов',
      few: '$count часа',
      one: '$count час',
    );
    return '$_temp0';
  }

  @override
  String nMinutes(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count минут',
      few: '$count минуты',
      one: '$count минута',
    );
    return '$_temp0';
  }

  @override
  String nMonths(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count месяцев',
      few: '$count месяца',
      one: '$count месяц',
    );
    return '$_temp0';
  }

  @override
  String nSeconds(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count секунд',
      few: '$count секунды',
      one: '$count секунда',
    );
    return '$_temp0';
  }

  @override
  String nFiles(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count файлов',
      few: '$count файла',
      one: '$count файл',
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
  String get navAbout => 'О программе';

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
  String get emptyPhotos => 'Здесь появятся ваши фото и видео';

  @override
  String get emptyFiles => 'Здесь появятся ваши файлы и папки';

  @override
  String get emptyTransfers => 'Загрузок и скачиваний пока нет';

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
  String get catInterface => 'Интерфейс и навигация';

  @override
  String get catPhotos => 'Фото';

  @override
  String get catPhotoBackup => 'Бэкап фото и видео';

  @override
  String get catDeviceBackup => 'Бэкап устройства';

  @override
  String get catPcBackup => 'Бэкап ПК';

  @override
  String get catTransfer => 'Передача и сеть';

  @override
  String get catStorage => 'Хранилище и кэш';

  @override
  String get catSharing => 'Общий доступ';

  @override
  String get catTrash => 'Корзина';

  @override
  String get catSecurity => 'Безопасность';

  @override
  String get catProfiles => 'Профили и Telegram';

  @override
  String get catDevices => 'Синхронизация устройств';

  @override
  String get catNotifications => 'Уведомления';

  @override
  String get catWindow => 'Окно и система';

  @override
  String get catData => 'Данные и обслуживание';

  @override
  String get catEnergy => 'Энергия и трафик';

  @override
  String get catDiagnostics => 'Диагностика и обновления';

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
  String get museAttrMelpomene => 'трагедия, кровь и вино';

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
  String get oSystem => 'Как в системе';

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
  String get oDecimal => 'КБ = 1000 байт';

  @override
  String get oBinary => 'КБ = 1024 байта';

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
  String get oWifiAndMobile => 'Wi-Fi и мобильная сеть';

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
  String get oWeekly => 'Раз в неделю';

  @override
  String get oMonthly => 'Раз в месяц';

  @override
  String get oManual => 'Вручную';

  @override
  String get sThemeMode => 'Режим';

  @override
  String get sTheme => 'Цветовая тема';

  @override
  String get dTheme => 'Мнемосина и девять муз';

  @override
  String get sDynamicColor => 'Цвета из обоев';

  @override
  String get dDynamicColor => 'Material You, Android 12 и новее';

  @override
  String get sAmoled => 'Чёрный фон';

  @override
  String get dAmoled => 'Для экранов AMOLED в тёмном режиме';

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
      'Выключаются и системной настройкой «уменьшить движение»';

  @override
  String get sStartSection => 'Стартовый раздел';

  @override
  String get sTabsLayout => 'Порядок и видимость вкладок';

  @override
  String get sFilesView => 'Вид файлов по умолчанию';

  @override
  String get sViewPerFolder => 'Запоминать вид для каждой папки';

  @override
  String get sSort => 'Сортировка';

  @override
  String get sFoldersFirst => 'Папки сверху';

  @override
  String get sPhotoColumns => 'Колонки в сетке фото';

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
  String get sBackupEnabled => 'Бэкап фото и видео';

  @override
  String get sBackupFolders => 'Папки';

  @override
  String get sBackupNetwork => 'Сеть';

  @override
  String get sBackupMobileLimit => 'Лимит мобильного трафика в месяц';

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
  String get dSyncNow => 'В обход ограничений сети и зарядки';

  @override
  String get sOfferTile => 'Добавить плитку в шторку';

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
  String get sSendToMenu => 'Пункт «Отправить в Mnemos»';

  @override
  String get sParallelTransfers => 'Одновременных загрузок';

  @override
  String get dParallelTransfers =>
      'Больше — быстрее, но выше риск ограничений Telegram';

  @override
  String get sUploadSpeedLimit => 'Лимит скорости отправки';

  @override
  String get sDownloadSpeedLimit => 'Лимит скорости скачивания';

  @override
  String get sProxy => 'Прокси';

  @override
  String get sCautionMode => 'Режим осторожности';

  @override
  String get dCautionMode => 'Щадящий — одна передача и паузы между запросами';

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
      'Предупреждать при добавлении в общую папку';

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
      'Полученные ссылки: исключать из папок с непрочитанными';

  @override
  String get sLeaveAfterDownload => 'Выходить из канала после скачивания';

  @override
  String get sAskBeforeJoin => 'Спрашивать перед вступлением';

  @override
  String get sTrashDays => 'Срок хранения в корзине';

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
  String get dProfileLock => 'В том числе строгий режим по паролю хранилища';

  @override
  String get sAutoLock => 'Автоблокировка';

  @override
  String get sLockOnScreenOff => 'Блокировать при блокировке экрана';

  @override
  String get sWipeAfterFailures =>
      'Стирать локальные данные после неверных попыток';

  @override
  String get dWipeAfterFailures =>
      'На ПК не защищает от того, кто заранее скопировал папку приложения. Данные в Telegram не затрагиваются. Изменения, которые ещё не отправлены в Telegram, пропадут.';

  @override
  String get sWipeAttempts => 'Число попыток';

  @override
  String get sHideNamesWhenLocked =>
      'Скрывать имена файлов в уведомлениях, пока заблокировано';

  @override
  String get sSecureScreen => 'Запретить снимки экрана везде';

  @override
  String get dSecureScreen =>
      'Экраны ключа восстановления и замка закрыты всегда. Эта настройка закрывает все экраны';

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
      'С полной перешифровкой; завершается не раньше чем через ~30 дней';

  @override
  String get sEndOtherSessions => 'Завершить сеансы на других устройствах';

  @override
  String get sProfilesList => 'Профили';

  @override
  String get sDefaultProfile => 'Профиль по умолчанию';

  @override
  String get sBackupProfilePriority => 'Приоритет профилей для бэкапа';

  @override
  String get sAccountAndChannel => 'Аккаунт и канал';

  @override
  String get sCustomApiId => 'Свой api_id';

  @override
  String get sAccountTtl => 'Срок самоуничтожения аккаунта';

  @override
  String get dAccountTtl =>
      'Telegram удаляет аккаунт, если в него долго не входить';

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
      'Тема, язык и настройки профиля на всех устройствах';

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
  String get sCloseToTray => 'Закрывать в трей';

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
      'Выборочная, в окне обслуживания (зарядка и Wi-Fi)';

  @override
  String get sIntegritySample => 'Объём проверки';

  @override
  String get sRecoveryKeyReminder => 'Напоминание о ключе восстановления';

  @override
  String get sRebuildIndex => 'Восстановить индекс';

  @override
  String get sCompactYearly => 'Сжимать историю раз в год';

  @override
  String get dCompactYearly => 'Автоматически, когда все устройства дочитали';

  @override
  String get sCompactNow => 'Сжать историю сейчас';

  @override
  String get sDiskMirror => 'Зеркало на диске или NAS';

  @override
  String get dDiskMirror => 'Зашифрованная копия хранилища в папке';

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
  String get sRoamingPause => 'Пауза в роуминге';

  @override
  String get sHeavyOnChargerWifi =>
      'Тяжёлое обслуживание только на зарядке и по Wi-Fi';

  @override
  String get dHeavyOnChargerWifi => 'Выключать не рекомендуется';

  @override
  String get sCostWarnings => 'Предупреждать о расходе батареи и трафика';

  @override
  String get sResetDontAsk => 'Сбросить «больше не спрашивать»';

  @override
  String get askAgainDone => 'Mnemos снова будет предупреждать';

  @override
  String get cwDontAsk => 'Больше не спрашивать';

  @override
  String get cwAlwaysTitle => 'Включить «Всегда на связи»?';

  @override
  String get cwAlwaysBody =>
      'Изменения с других устройств будут приходить сразу, даже когда Mnemos свёрнут.';

  @override
  String get cwAlwaysBattery => 'Расходует батарею';

  @override
  String get cwAlwaysTraffic => 'Расходует трафик, в том числе мобильный';

  @override
  String get cwAlwaysNotification =>
      'Постоянное уведомление в шторке. Смахнёте Mnemos из недавних — связь прервётся';

  @override
  String get cwTurnOn => 'Включить';

  @override
  String get alwaysOnlineNotification => 'Изменения приходят сразу';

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
  String get reportNote =>
      'Mnemos ничего не отправляет сам. Сохраните отчёт или скопируйте его и приложите к сообщению об ошибке на GitHub.';

  @override
  String get reportOpenIssues => 'Открыть страницу ошибок на GitHub';

  @override
  String get reportIssuesFailed =>
      'Не удалось открыть страницу — ссылка скопирована';

  @override
  String get reportSteps => 'Что вы делали перед ошибкой';

  @override
  String get reportStepsHelp => 'Этот текст попадёт в отчёт как есть';

  @override
  String get reportContent => 'Содержимое отчёта';

  @override
  String get reportContentNote => 'Ниже — всё, что попадёт в файл.';

  @override
  String get reportSave => 'Сохранить файл';

  @override
  String get reportCopy => 'Скопировать текст';

  @override
  String get reportSaved => 'Отчёт сохранён';

  @override
  String get reportNotSaved => 'Не удалось сохранить отчёт';

  @override
  String get reportCopied => 'Отчёт скопирован';

  @override
  String get bannersNext => 'Следующее сообщение';

  @override
  String get crashOfferText =>
      'В прошлый раз в Mnemos произошла ошибка. Посмотреть отчёт?';

  @override
  String get crashOfferView => 'Посмотреть отчёт';

  @override
  String get crashOfferLater => 'Не сейчас';

  @override
  String get sCheckUpdates => 'Проверять обновления';

  @override
  String get dCheckUpdates => 'Запрос к GitHub раскрывает ваш IP-адрес GitHub';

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
      'Настройки этого устройства вернутся к значениям по умолчанию. Синхронизируемые настройки изменятся и на других устройствах.';

  @override
  String get settingsResetDone => 'Настройки сброшены';

  @override
  String get settingsReset => 'Сбросить';

  @override
  String get cancel => 'Отмена';

  @override
  String get close => 'Закрыть';

  @override
  String get soonMessage => 'Появится в следующих версиях';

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
      'Сочетания работают при любой раскладке клавиатуры. Изменить их можно будет в следующих версиях.';

  @override
  String get hkGoPhotos => 'Перейти в «Фото»';

  @override
  String get hkGoFiles => 'Перейти в «Файлы»';

  @override
  String get hkGoTransfers => 'Перейти в «Загрузки»';

  @override
  String get hkGoShared => 'Перейти в «Общие»';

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
      'Зашифрованные файлы и фото в вашем канале Telegram';

  @override
  String get aboutTelegramApi => 'Mnemos использует Telegram API';

  @override
  String get aboutNotOfficial =>
      'Неофициальное приложение, не связанное с Telegram';

  @override
  String get aboutComponents => 'Компоненты';

  @override
  String get aboutLicenses => 'Лицензии';

  @override
  String get aboutLicense => 'Лицензия Mnemos: GPL-3.0';

  @override
  String get licensesMnemos =>
      'Свободная программа: её можно запускать, изучать, менять и распространять на условиях GNU GPL версии 3';

  @override
  String get licensesNative => 'Встроенные библиотеки';

  @override
  String get licensesData => 'Данные и шрифты';

  @override
  String get licensesPackages => 'Пакеты Dart и Flutter';

  @override
  String licensesCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count текстов лицензии',
      few: '$count текста лицензии',
      one: '$count текст лицензии',
    );
    return '$_temp0';
  }

  @override
  String get licensesLoading => 'Загрузка лицензий…';

  @override
  String get licensesError => 'Не удалось прочитать лицензии';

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
      'Если Telegram ограничил аккаунт, Mnemos проверяет, снято ли ограничение, не чаще этого и только когда и так на связи';

  @override
  String get accSpamTitle => 'Telegram ограничил аккаунт';

  @override
  String get accSpamWhat =>
      'Telegram посчитал аккаунт подозрительным и запретил ему публиковать. Новые файлы и изменения ждут на этом устройстве и не потеряются.';

  @override
  String get accFrozenTitle => 'Telegram заморозил аккаунт';

  @override
  String get accFrozenWhat =>
      'В замороженном аккаунте можно только смотреть. Новые файлы и изменения ждут на этом устройстве и не потеряются.';

  @override
  String get accGoneTitle => 'Аккаунт Telegram недоступен';

  @override
  String get accGoneWhat =>
      'Telegram заблокировал или удалил аккаунт. Хранилище в нём больше не открыть.';

  @override
  String get accSessionTitle => 'Сеанс Telegram завершён';

  @override
  String get accSessionWhat =>
      'Сеанс Mnemos в Telegram закрыт — например, его завершили на другом устройстве.';

  @override
  String get accWorksLabel => 'Что работает';

  @override
  String accSpamWorks(String hours) {
    return 'Просмотр и скачивание. Раз в $hours Mnemos осторожно проверяет, снято ли ограничение, и сам отправит всё, что ждёт.';
  }

  @override
  String get accFrozenWorks =>
      'Просмотр и скачивание, пока Telegram их разрешает. Когда заморозку снимут, Mnemos сам отправит всё, что ждёт.';

  @override
  String get accGoneWorks =>
      'Файлы, уже сохранённые на устройстве, остаются на месте.';

  @override
  String get accSessionWorks =>
      'Данные на устройстве и в канале не пострадали.';

  @override
  String get accTodoLabel => 'Что делать';

  @override
  String get accSpamTodo =>
      'Узнайте статус у официального бота @SpamBot в Telegram. Если ограничение ошибочное, подайте там апелляцию. Часто оно снимается само через несколько дней. Не создавайте новые аккаунты и не повторяйте действия — это продлевает ограничение.';

  @override
  String get accFrozenTodo =>
      'Подайте апелляцию в Telegram — по ссылке ниже или через бота @SpamBot. Без апелляции Telegram может удалить аккаунт: сохраните важное на диск (экспорт или зеркало на диске).';

  @override
  String get accGoneTodo =>
      'Восстановите хранилище из зеркала, если оно настроено. Причину можно узнать в поддержке Telegram.';

  @override
  String get accSessionTodo =>
      'Войдите в Telegram заново. Хранилище откроется с того же места.';

  @override
  String get accCopyAppeal => 'Скопировать ссылку на апелляцию';

  @override
  String get accCopySpamBot => 'Скопировать ссылку на @SpamBot';

  @override
  String get accCopied => 'Ссылка скопирована';

  @override
  String get accDetails => 'Подробнее';

  @override
  String get accLoginAgain => 'Войти снова';

  @override
  String get accOtherAccount => 'Это другой аккаунт Telegram.';

  @override
  String get sMouseBackForward => 'Боковые кнопки мыши «назад» и «вперёд»';

  @override
  String get dMouseBackForward =>
      'Переходят назад и вперёд по истории, как в браузере';

  @override
  String get sRotateScreen => 'Поворот экрана';

  @override
  String get dRotateScreen => 'Поворачивать интерфейс вместе с телефоном';

  @override
  String get accOpenSpamBot => 'Открыть @SpamBot';

  @override
  String get accOpenAppeal => 'Подать апелляцию';

  @override
  String get accOpenFailed => 'Не удалось открыть ссылку — она скопирована';

  @override
  String accBannerOfProfile(String profile, String title) {
    return '$profile: $title';
  }

  @override
  String get frNoTelegram =>
      'В этой сборке нет ключей Telegram, вход невозможен.';

  @override
  String get frWelcomeTitle => 'Добро пожаловать в Mnemos';

  @override
  String get frWelcomeText =>
      'Mnemos хранит ваши файлы и фото в приватном канале вашего аккаунта Telegram, зашифрованными. Ключ есть только у вас.';

  @override
  String get frStart => 'Начать';

  @override
  String get frNext => 'Далее';

  @override
  String get frBack => 'Назад';

  @override
  String get frCancel => 'Прервать';

  @override
  String get frCancelTitle => 'Прервать настройку?';

  @override
  String get frCancelText =>
      'Mnemos выйдет из аккаунта на этом устройстве, всё начатое будет удалено.';

  @override
  String get frStay => 'Остаться';

  @override
  String get frPhoneTitle => 'Вход в Telegram';

  @override
  String get frPhoneText =>
      'Введите номер телефона аккаунта Telegram в международном формате. Код придёт в Telegram или по SMS.';

  @override
  String get frPhone => 'Номер телефона';

  @override
  String get frCodeTitle => 'Код подтверждения';

  @override
  String get frCodeInTelegram =>
      'Код отправлен в Telegram на другом вашем устройстве.';

  @override
  String get frCodeBySms => 'Код отправлен по SMS.';

  @override
  String get frCodeByCall => 'Код продиктуют в звонке.';

  @override
  String get frCodeOther => 'Код отправлен.';

  @override
  String get frCode => 'Код';

  @override
  String get frResend => 'Отправить код другим способом';

  @override
  String get frTwoFaTitle => 'Облачный пароль';

  @override
  String get frTwoFaText =>
      'У аккаунта включена двухэтапная проверка. Введите облачный пароль Telegram (это не пароль Mnemos).';

  @override
  String get frTwoFa => 'Облачный пароль';

  @override
  String frHint(String hint) {
    return 'Подсказка: $hint';
  }

  @override
  String get frQrTitle => 'Вход по QR-коду';

  @override
  String get frQrLabel => 'QR-код для входа в Telegram';

  @override
  String get frNoAccountTitle => 'Аккаунта нет';

  @override
  String get frNoAccountText =>
      'С этим номером нет аккаунта Telegram. Зарегистрируйтесь в официальном приложении Telegram и вернитесь.';

  @override
  String get frOfficialTitle => 'Нужно официальное приложение';

  @override
  String get frOfficialText =>
      'Telegram просит подтвердить почту. Сделайте это в официальном приложении Telegram и начните вход снова.';

  @override
  String get frCheckFailedTitle => 'Нет связи с Telegram';

  @override
  String get frRetry => 'Повторить';

  @override
  String get frRefusedTitle => 'Этот аккаунт нельзя использовать';

  @override
  String get frRefusedText =>
      'Эта сборка не работает с этим аккаунтом. Сеанс на устройстве удалён.';

  @override
  String get frBadPhone => 'Неверный номер.';

  @override
  String get frBadCode => 'Неверный код.';

  @override
  String get frCodeExpired => 'Код устарел, запросите новый.';

  @override
  String get frPhoneBanned => 'Этот номер заблокирован в Telegram.';

  @override
  String get frNetwork => 'Нет связи с Telegram. Проверьте сеть и повторите.';

  @override
  String get frOther => 'Что-то пошло не так. Повторите позже.';

  @override
  String get frSecurityTitle => 'Безопасность аккаунта';

  @override
  String frTtlText(int days) {
    return 'Telegram удалит аккаунт, если в него не заходить $days дн. Вместе с аккаунтом исчезнет и хранилище.';
  }

  @override
  String get frTtlLengthen => 'Увеличить срок до максимума';

  @override
  String get frTwoFaOn =>
      'Облачный пароль включён: аккаунт защищён от входа по одному коду.';

  @override
  String get frTwoFaOff =>
      'Облачный пароль не включён. Советуем включить его в Telegram: Настройки → Конфиденциальность → Облачный пароль.';

  @override
  String get frStoragesTitle => 'Хранилище';

  @override
  String get frStoragesNone =>
      'В аккаунте нет хранилищ Mnemos. Создадим новое.';

  @override
  String get frStorageFound => 'Хранилище Mnemos';

  @override
  String get frStorageUnfinished =>
      'Недостроенное хранилище: создание прервалось';

  @override
  String get frConnect => 'Подключить';

  @override
  String get frFinish => 'Достроить';

  @override
  String get frDelete => 'Удалить';

  @override
  String get frDeleteTitle => 'Удалить канал?';

  @override
  String frDeleteText(String title) {
    return 'Канал «$title» будет удалён из Telegram. В нём нет файлов, только пояснение Mnemos.';
  }

  @override
  String get frCreateNew => 'Создать новое хранилище';

  @override
  String get frCannotCreate =>
      'Telegram не даёт этому аккаунту создать канал. Создайте пустой приватный канал в официальном приложении Telegram и выберите его ниже.';

  @override
  String get frRestrictedText =>
      'Пустые каналы, где вы владелец или администратор:';

  @override
  String get frChannelUnfit =>
      'Канал не подходит: выключите автоудаление и запрет пересылки, дайте право публиковать, редактировать и удалять.';

  @override
  String get frChannelNotEmpty =>
      'В канале уже есть сообщения. Нужен пустой канал.';

  @override
  String get frChannelEmpty => 'Подходит';

  @override
  String get frNotOwner =>
      'Подходит, но владелец — другой аккаунт: он сможет удалить канал.';

  @override
  String get frUse => 'Выбрать';

  @override
  String get frRefresh => 'Обновить список';

  @override
  String get frPasswordTitle => 'Пароль хранилища';

  @override
  String frPasswordText(int min) {
    return 'Пароль шифрует ключи хранилища. Он нужен на каждом новом устройстве. Не короче $min символов; длинная фраза из слов надёжнее сложного короткого пароля.';
  }

  @override
  String get frPassword => 'Пароль';

  @override
  String get frPasswordAgain => 'Пароль ещё раз';

  @override
  String get frPasswordsDiffer => 'Пароли не совпадают.';

  @override
  String get frShow => 'Показать';

  @override
  String get frHide => 'Скрыть';

  @override
  String get frSuggest => 'Предложить фразу';

  @override
  String frStrength(String level) {
    return 'Надёжность: $level';
  }

  @override
  String get frStrength0 => 'очень низкая';

  @override
  String get frStrength1 => 'низкая';

  @override
  String get frStrength2 => 'средняя';

  @override
  String get frStrength3 => 'хорошая';

  @override
  String get frStrength4 => 'отличная';

  @override
  String get frKeyTitle => 'Ключ восстановления';

  @override
  String get frKeyText =>
      'Если забудете пароль, открыть хранилище можно только этими 24 словами. Запишите их на бумаге или сохраните в надёжном месте. После создания хранилища ключ больше не покажется.';

  @override
  String get frKeyQrLabel => 'QR-код ключа восстановления';

  @override
  String get frKeySave => 'Сохранить в файл';

  @override
  String get frKeyCopy => 'Скопировать';

  @override
  String get frKeyWritten => 'Ключ записан';

  @override
  String get frKeyFileHeader => 'Ключ восстановления Mnemos. Храните в тайне.';

  @override
  String get frVerifyTitle => 'Проверка ключа';

  @override
  String get frVerifyText => 'Введите два слова из записанного ключа.';

  @override
  String frWordNo(int n) {
    return 'Слово № $n';
  }

  @override
  String get frWrongWords => 'Слова не совпадают. Проверьте запись ключа.';

  @override
  String get frCreate => 'Создать хранилище';

  @override
  String get frUnlockTitle => 'Подключение к хранилищу';

  @override
  String get frKeyWords => 'Ключ восстановления';

  @override
  String get frKeyWordsHint => '24 слова через пробел';

  @override
  String get frWrongPassword => 'Неверный пароль.';

  @override
  String get frWrongRecoveryKey =>
      'Слова ключа верные, но это ключ другого хранилища.';

  @override
  String get frWorking => 'Готовим хранилище…';

  @override
  String get frBackupTitle => 'Бэкап фото';

  @override
  String get frBackupText =>
      'Сохранять фото и видео с этого устройства в хранилище? Настроить папки и сеть можно будет в настройках.';

  @override
  String get frMirrorTitle => 'Зеркало';

  @override
  String get frMirrorText =>
      'Зеркало — вторая копия хранилища на диске или во втором аккаунте Telegram, на случай если аккаунт пропадёт. Настроить зеркало?';

  @override
  String get frYes => 'Да';

  @override
  String get frLater => 'Позже';

  @override
  String get sFirstRunBackup => 'Ответ мастера: бэкап фото';

  @override
  String get sFirstRunMirror => 'Ответ мастера: зеркало';

  @override
  String get oFirstRunAsk => 'не спрашивали';

  @override
  String get oFirstRunYes => 'да';

  @override
  String get oFirstRunLater => 'позже';

  @override
  String get frOpenFailed => 'Не удалось открыть хранилище на этом устройстве.';

  @override
  String get frSessionLost =>
      'Сеанс Telegram на этом устройстве завершён. Нужно войти снова.';

  @override
  String get frWelcomeRisks =>
      'Mnemos использует Telegram API и входит в ваш аккаунт как ещё одно устройство. Telegram может ограничить или удалить аккаунт, поэтому:\n• лучше завести для Mnemos отдельный аккаунт;\n• Mnemos не должен быть единственной копией важных данных.';

  @override
  String get frKeyFileWarning =>
      'Если сохраните ключ в файл, перенесите его на флешку или в другое надёжное место и удалите с этого устройства.';

  @override
  String get frKeySaveFailed => 'Не удалось сохранить файл.';

  @override
  String get frKeyPrint => 'Печать или PDF';

  @override
  String get frKeyPrintFailed => 'Не удалось открыть печать.';

  @override
  String get frKeyPrintWarning =>
      'Если сохраните ключ в PDF, перенесите файл на флешку или в другое надёжное место и удалите с телефона.';

  @override
  String get lkTitle => 'Mnemos заблокирован';

  @override
  String get lkPin => 'PIN-код';

  @override
  String get lkPassword => 'Пароль приложения';

  @override
  String get lkUnlock => 'Открыть';

  @override
  String lkWrong(int count) {
    return 'Неверно. Ошибок подряд: $count';
  }

  @override
  String lkWait(String time) {
    return 'Слишком много ошибок. Следующая попытка через $time';
  }

  @override
  String lkWipeWarning(int count) {
    return 'Ещё неверных попыток до стирания данных на этом устройстве: $count';
  }

  @override
  String get lkWiped =>
      'После неверных попыток данные на этом устройстве стёрты. Данные в Telegram целы: войдите заново с паролем хранилища.';

  @override
  String get lkForgot => 'Забыли PIN или пароль?';

  @override
  String get lkForgotTitle => 'Сброс по паролю хранилища';

  @override
  String lkForgotText(String name) {
    return 'Введите пароль хранилища профиля «$name». Забытый PIN или пароль будет удалён, и вы сразу сможете задать новый.';
  }

  @override
  String get lkStoragePassword => 'Пароль хранилища';

  @override
  String get lkForgotWrong => 'Пароль хранилища не подошёл.';

  @override
  String get lkForgotUnavailable =>
      'Профиль ещё не открыт: нужна связь с Telegram. Попробуйте чуть позже.';

  @override
  String get lkChecking => 'Проверяю…';

  @override
  String get lkReset => 'Сбросить';

  @override
  String get hkLock => 'Заблокировать';

  @override
  String get alOff => 'Замок выключен. Mnemos открывается без PIN-кода.';

  @override
  String get alOnPin => 'Включён: PIN-код';

  @override
  String get alOnPassword => 'Включён: пароль приложения';

  @override
  String get alSetPin => 'Задать PIN-код';

  @override
  String get alSetPassword => 'Задать пароль приложения';

  @override
  String get alChange => 'Сменить';

  @override
  String get alRemove => 'Выключить замок';

  @override
  String get alLockNow => 'Заблокировать сейчас';

  @override
  String get alPinRule => '6–12 цифр';

  @override
  String get alPasswordRule => 'Не короче 8 символов';

  @override
  String get alRepeat => 'Ещё раз';

  @override
  String get alMismatch => 'Не совпадает';

  @override
  String get alBackgroundNote =>
      'Замок закрывает интерфейс. Ключи остаются в системном хранилище, поэтому фоновый бэкап работает и при заблокированном приложении.';

  @override
  String get alSaving => 'Сохраняю…';

  @override
  String get wpTitle => 'Стирать данные после неверных попыток?';

  @override
  String wpBody(int count) {
    return 'После $count неверных попыток подряд Mnemos выйдет из Telegram и сотрёт на этом устройстве базы, кэш, ключи и сеансы всех профилей.\n\nНа ПК это не защищает от того, кто заранее скопировал папку приложения.';
  }

  @override
  String get wpConfirm =>
      'Чтобы включить, введите PIN-код или пароль приложения';

  @override
  String get wpTurnOn => 'Включить стирание';

  @override
  String get wpWrong => 'Неверно.';

  @override
  String get wpNeedsLock =>
      'Сначала включите замок приложения: стирание срабатывает только на неверный PIN-код или пароль.';

  @override
  String get frProtectTitle => 'Защитите приложение';

  @override
  String get frProtectText =>
      'PIN-код или пароль приложения закрывает Mnemos от того, кто возьмёт ваш разблокированный телефон или ПК. Фоновый бэкап при этом работает. Это можно сделать и позже в настройках.';

  @override
  String get frProtectSkip => 'Пропустить';

  @override
  String lkSeconds(int count) {
    return '$count с';
  }

  @override
  String get lkResetDone =>
      'Замок снят: забытый PIN или пароль удалён. Задайте новый, чтобы Mnemos снова был закрыт.';

  @override
  String get lkResetLater => 'Позже, в настройках';

  @override
  String get alBio => 'Отпечаток или лицо';

  @override
  String get alBioText =>
      'Быстрый способ открыть Mnemos. PIN или пароль остаются запасным способом.';

  @override
  String get alBioNeedsLock => 'Сначала задайте PIN-код или пароль приложения.';

  @override
  String get alBioNone => 'Добавьте отпечаток или лицо в настройках Android.';

  @override
  String get alBioUnsupported =>
      'На этом устройстве нет надёжной биометрии (класс 3): с более простой Mnemos ключ не защитит, поэтому её не использует.';

  @override
  String get alBioConfirm =>
      'Введите PIN или пароль, затем приложите палец или посмотрите в камеру.';

  @override
  String get alBioPrompt => 'Включить вход по биометрии';

  @override
  String get lkBio => 'Отпечаток или лицо';

  @override
  String get lkBioPrompt => 'Открыть Mnemos';

  @override
  String get lkBioUsePin => 'Ввести PIN';

  @override
  String get lkBioLockout =>
      'Слишком много попыток: система временно отключила датчик. Введите PIN или пароль.';

  @override
  String get lkBioInvalidated =>
      'Биометрия выключена: в системе изменились отпечатки или лица. Введите PIN или пароль и включите её снова в настройках.';

  @override
  String get lkBioFailed =>
      'Биометрия сейчас не сработала. Введите PIN или пароль.';

  @override
  String get sIdleLock => 'Блокировать при бездействии';

  @override
  String get dIdleLock => 'Без мыши и клавиатуры столько минут';

  @override
  String get oDontLock => 'Не блокировать';

  @override
  String lkRetryLeft(int count, String time) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'осталось $count попыток',
      few: 'осталось $count попытки',
      one: 'осталась $count попытка',
    );
    return 'Повторите через $time · $_temp0 до стирания';
  }

  @override
  String lkRetryLast(String time) {
    return 'Повторите через $time · это последняя попытка до стирания. Ещё одна ошибка — и Mnemos выйдет из Telegram и сотрёт данные на этом устройстве. Файлы в Telegram останутся.';
  }

  @override
  String get wpRisk =>
      'Файлы в Telegram не пострадают: их можно вернуть, войдя заново с паролем хранилища. Без пароля хранилища или ключа восстановления их не вернуть никак.';

  @override
  String get frPhaseIntro => 'Знакомство';

  @override
  String get frPhaseLogin => 'Вход в Telegram';

  @override
  String frPhaseStorage(int step, int count) {
    return 'Хранилище · $step из $count';
  }

  @override
  String get frPhaseSetup => 'Настройка · можно пропустить';

  @override
  String get frFinishLater => 'Закончить позже';

  @override
  String get frLaterTitle => 'Закончить позже?';

  @override
  String get frLaterText =>
      'Хранилище уже создано и работает. Пропущенное — замок, бэкап, зеркало — можно настроить в настройках; о зеркале Mnemos напомнит.';

  @override
  String get frLaterContinue => 'Продолжить настройку';

  @override
  String get frLaterFinish => 'Закончить';

  @override
  String get frSignedIn => 'Вход выполнен';

  @override
  String get frHowItWorks => 'Как это устроено и чем рискую';

  @override
  String get frHowItWorksTitle => 'Как это устроено';

  @override
  String get frUsesApi => 'Mnemos использует Telegram API.';

  @override
  String get frTrustCode =>
      'Код Mnemos открыт — его можно проверить: github.com/NotoBoto/mnemos.';

  @override
  String get frTrustSession =>
      'Сеанс хранится только на этом устройстве. Своих серверов у Mnemos нет.';

  @override
  String get frTrustDevices =>
      'Сеанс виден в Telegram: «Настройки → Устройства». Там же он завершается.';

  @override
  String get frTrustChannel =>
      'Mnemos создаёт один канал и пишет только в него.';

  @override
  String get frReadyTitle => 'Хранилище готово';

  @override
  String get frConnectedTitle => 'Хранилище подключено';

  @override
  String get frReadyBackup =>
      'Фото с камеры начнут сохраняться по Wi-Fi и на зарядке.';

  @override
  String get frConnectedText =>
      'Файлы уже можно открывать; список догружается в фоне.';

  @override
  String get frDoneKeys => 'Пароль и ключ восстановления';

  @override
  String get frDoneLock => 'Замок приложения';

  @override
  String get frDoneBackup => 'Бэкап фото';

  @override
  String get frDoneMirror => 'Зеркало';

  @override
  String frDoneLater(String what) {
    return '$what — позже';
  }

  @override
  String get frOpenApp => 'Открыть Mnemos';

  @override
  String get frEnableBackup => 'Включить бэкап';

  @override
  String get frCoinPlaceholder => 'Mnemos';

  @override
  String get frCancelChannel =>
      'Канал, уже созданный в Telegram, останется: его можно достроить при следующем входе.';

  @override
  String get frPhaseStorageOnly => 'Хранилище';

  @override
  String get frLoginHow => 'Как войти?';

  @override
  String get frMethodPhone => 'По номеру телефона';

  @override
  String get frMethodPhoneText => 'Код придёт в Telegram или по SMS.';

  @override
  String get frMethodQr => 'QR-код с другого устройства';

  @override
  String get frMethodQrText =>
      'Telegram открыт на компьютере, планшете или втором телефоне.';

  @override
  String get frPhoneHint =>
      'Номер — с кодом страны, например +7 900 000-00-00.';

  @override
  String get frChange => 'Изменить';

  @override
  String frCodeNumber(String phone) {
    return 'Номер: $phone';
  }

  @override
  String get frCodeWarn =>
      'Telegram напишет, что код никому нельзя сообщать. Это правильно: вводите его только в приложение, которое установили сами.';

  @override
  String get frSendSms => 'Отправить по SMS';

  @override
  String get frCallMe => 'Позвонить';

  @override
  String frSendSmsIn(String time) {
    return 'Отправить по SMS можно через $time';
  }

  @override
  String frCallMeIn(String time) {
    return 'Позвонить можно через $time';
  }

  @override
  String frResendIn(String time) {
    return 'Отправить другим способом можно через $time';
  }

  @override
  String get frWaitTitle => 'Слишком много попыток.';

  @override
  String get frFloodWait => 'Telegram просит подождать. Попробуйте позже.';

  @override
  String get frWaitText =>
      'Telegram временно не принимает попытки для этого номера. Попытки до конца паузы только продлевают её, поэтому Mnemos ждёт.';

  @override
  String frWaitCodeAt(String time) {
    return 'Ввести код можно будет в $time';
  }

  @override
  String frWaitAt(String time) {
    return 'Попробовать снова можно будет в $time';
  }

  @override
  String frWaitLeft(String left) {
    return 'через $left · можно закрыть приложение и вернуться';
  }

  @override
  String get frTwoFaProtocol =>
      'Пароль проверяется по протоколу Telegram и не передаётся в открытом виде.';

  @override
  String get frTwoFaForgot => 'Забыли пароль?';

  @override
  String get frForgotTitle => 'Забыли облачный пароль?';

  @override
  String get frForgotEmail =>
      'Сбросить облачный пароль можно в официальном приложении Telegram: «Забыли пароль?» на экране облачного пароля. Код сброса придёт на почту восстановления, указанную в аккаунте.';

  @override
  String get frForgotNoEmail =>
      'Сбросить облачный пароль можно только в официальном приложении Telegram: «Забыли пароль?» на экране облачного пароля.';

  @override
  String get frForgotRisk =>
      'Если почты восстановления нет, аккаунт после сброса будет недоступен несколько дней.';

  @override
  String get frUnderstood => 'Понятно';

  @override
  String get frQrScanned =>
      'Код отсканирован, устройство подтверждено в Telegram.';

  @override
  String get frQrFrom => 'С другого устройства, где Telegram уже открыт:';

  @override
  String get frQrStep1 => 'Откройте Telegram на другом устройстве.';

  @override
  String get frQrStep2 => 'Откройте «Настройки → Устройства».';

  @override
  String get frQrStep3 =>
      'Нажмите «Подключить устройство» и наведите камеру на код.';

  @override
  String get frQrRefresh =>
      'Код обновляется примерно раз в 30 секунд. Подтверждение — в вашем Telegram.';

  @override
  String get frOfficialNote =>
      'Так бывает при первом входе с нового устройства. Почтовый код Mnemos у вас не спрашивает.';

  @override
  String get frStartOver => 'Начать заново';

  @override
  String get frOpenTelegram => 'Открыть Telegram';

  @override
  String get frBannedNote =>
      'Обжаловать блокировку можно только в Telegram. Исправьте номер, если ошиблись.';

  @override
  String get frNoAccountNote =>
      'Mnemos не создаёт аккаунты Telegram, только входит в существующие.';

  @override
  String get frOtherNumber => 'Другой номер';

  @override
  String get frEndedTitle => 'Сеанс завершён в Telegram';

  @override
  String get frEndedText =>
      'Вход этого устройства завершён в Telegram — например, в «Настройки → Устройства». Хранилище не создано; начните вход заново.';

  @override
  String get frKeyCopied => 'Ключ скопирован. Буфер очистится через 5 минут.';

  @override
  String frWordsCount(int count) {
    return 'Нужно 24 слова, а введено $count.';
  }

  @override
  String frWordUnknown(int n, String word) {
    return 'Слово № $n «$word» не из словаря ключа.';
  }

  @override
  String frWordLooksLike(String word) {
    return 'Похоже на $word';
  }

  @override
  String get frWordsChecksum =>
      'Все слова из словаря, но ключ не сходится. Проверьте порядок слов и что ни одно не пропущено и не заменено похожим.';

  @override
  String get frCountry => 'Страна';

  @override
  String get frCountryNone => 'Выберите страну';

  @override
  String get frCountrySearch => 'Название или код';

  @override
  String get frCountryEmpty => 'Ничего не найдено';

  @override
  String get secPasswordText =>
      'Пароль открывает хранилище на новых устройствах. Главный ключ при смене пароля не меняется.';

  @override
  String get secLeakNote =>
      'Если пароль мог утечь, смены пароля недостаточно: нужна смена главного ключа.';

  @override
  String get secChange => 'Сменить';

  @override
  String get secRestricted =>
      'Telegram ограничил аккаунт. Смена ключей подождёт снятия ограничения.';

  @override
  String get secOffline =>
      'Изменение уйдёт в канал при следующей синхронизации. Старые копии пока остаются.';

  @override
  String get secSuperseded =>
      'Пароль изменили на другом устройстве позже, действует тот.';

  @override
  String get secVerifyFailed =>
      'Пароль уже действует, но копию файла ключей в канале проверить не удалось. Приложение само опубликует её снова, а старые копии удалит после проверки. До этого старый пароль тоже открывает хранилище.';

  @override
  String get secVerifyFailedKey =>
      'Новый ключ уже действует, запишите его. Копию файла ключей в канале проверить не удалось: приложение само опубликует её снова, а старые копии удалит после проверки. До этого старый ключ тоже открывает хранилище.';

  @override
  String get secVerifyFailedFirst =>
      'Пароль уже действует, но копию файла ключей в канале проверить не удалось. Приложение само опубликует её снова, а старые копии удалит после проверки.';

  @override
  String get secFailed =>
      'Не получилось. Проверьте связь и попробуйте ещё раз.';

  @override
  String get secPasswordDone => 'Пароль хранилища изменён.';

  @override
  String get secNoProfile => 'Хранилище не открыто.';

  @override
  String get secNewKeyText =>
      'Новый ключ заменит старый: старый перестанет работать. Показать старый ключ нельзя — он нигде не хранится.';

  @override
  String get secNewKeyCreate => 'Создать новый ключ';

  @override
  String get secKeyTitle => 'Новый ключ восстановления';

  @override
  String get secKeyText => 'Запишите 24 слова. Ключ показывается один раз.';

  @override
  String get secRotateWhat =>
      'Создаётся новый главный ключ, и всё хранилище перешифровывается им. Это идёт часами или днями, перерывы не мешают.';

  @override
  String get secRotateOld =>
      'Старые копии в канале удаляются не раньше чем через 30 дней.';

  @override
  String get secRotateShare =>
      'Копии в канале шаринга и у получателей не меняются. Уже скачанное не защищается.';

  @override
  String get secRotatePassword => 'Пароль хранилища — прежний или новый.';

  @override
  String get secRotateStart => 'Сменить ключ';

  @override
  String get secRotateLost =>
      'Главный ключ сменили на другом устройстве раньше. Войдите с его паролем.';

  @override
  String get secRotatePending =>
      'Смена решится при следующей синхронизации. Ключ ниже действует, если она пройдёт.';

  @override
  String secProgress(int done, int total) {
    return 'Перешифровано: $done из $total';
  }

  @override
  String secOldUntil(String date) {
    return 'Старые копии удалятся не раньше $date.';
  }

  @override
  String secSkipped(int count) {
    return 'Без частей в канале: $count. С ними смена не завершится.';
  }

  @override
  String secMirrorsWait(int count) {
    return 'Ждут зеркала: $count.';
  }

  @override
  String secOldAwaiting(int count) {
    return 'Старых копий ждут удаления: $count.';
  }

  @override
  String secHeldLastCopy(int count) {
    return 'Смену ключа держат пачки файлов: $count. В них последние копии файлов, Mnemos сначала перенесёт их под новый ключ.';
  }

  @override
  String secHeldNoRow(int count) {
    return 'Смену ключа держат пачки файлов: $count. Часть файлов в них ещё не попала в список хранилища, это решит проверка целостности.';
  }

  @override
  String secHeldUnread(int count) {
    return 'Смену ключа держат пачки файлов: $count. Их содержимое не удалось прочитать, Mnemos попробует ещё раз. Если не поможет, обновите приложение.';
  }

  @override
  String get secComplete =>
      'Старых копий больше нет. Насколько известно этому устройству, старый ключ больше ничего не открывает.';

  @override
  String get secRunning => 'Перешифровка идёт, пока открыт этот экран.';

  @override
  String get secResume => 'Продолжить перешифровку';

  @override
  String get secGateText =>
      'Чтобы менять пароль и ключи, введите текущий пароль хранилища.';

  @override
  String get secGateUseKey => 'Забыли пароль? Ввести ключ восстановления';

  @override
  String get secGateUsePassword => 'Ввести пароль хранилища';

  @override
  String get secGateKey => 'Ключ восстановления, 24 слова';

  @override
  String get secGateCheck => 'Продолжить';

  @override
  String get secGateWrong =>
      'Не подходит. Ошибки считаются так же, как у PIN-кода.';

  @override
  String get secGateUnavailable =>
      'Не удалось проверить: файл ключей в канале недоступен. Проверьте связь.';

  @override
  String get secSupersededKeys =>
      'Ключи изменили на другом устройстве позже, действует то изменение.';

  @override
  String get secRotateNotVerified =>
      'Главный ключ сменён, но новый файл ключей ещё не проверен в канале. Старые копии останутся до проверки.';

  @override
  String get secRotationGoing => 'Смена главного ключа идёт.';

  @override
  String get secRotationOpen => 'Ход перешифровки';

  @override
  String get secRotationUnknown =>
      'Главный ключ меняли. Ход перешифровки это устройство не знает: смотрите на устройстве, где ключ сменили.';

  @override
  String get secNoRotation => 'Главный ключ не меняли.';

  @override
  String get secNewKeyConfirmTitle => 'Создать новый ключ?';

  @override
  String get secNewKeyConfirm =>
      'Старый ключ восстановления перестанет работать. Новый будет показан один раз.';

  @override
  String get keysBannerNeed =>
      'Главный ключ хранилища изменён на другом устройстве. Синхронизация стоит, пока не введён новый пароль хранилища.';

  @override
  String get keysBannerHeld =>
      'Ключи хранилища изменены не этим приложением. Профиль ничего не отправляет, пока не введён текущий пароль хранилища.';

  @override
  String get keysBannerAction => 'Ввести пароль';

  @override
  String get channelPublicBanner =>
      'Канал стал публичным: файл ключей виден всем. Запись остановлена. Сделайте канал частным в его настройках в Telegram — запись продолжится сама.';

  @override
  String get channelAutoDeleteBanner =>
      'В канале включено автоудаление: Telegram сотрёт файлы. Запись остановлена. Выключите автоудаление в настройках канала в Telegram — запись продолжится сама.';

  @override
  String get channelProtectedBanner =>
      'В канале включён запрет копирования: зеркала и сохранение не работают. Запись остановлена. Выключите «Запретить копирование» в настройках канала в Telegram — запись продолжится сама.';

  @override
  String get channelRightsBanner =>
      'Не хватает прав в канале: нужно публиковать, редактировать и удалять сообщения. Запись остановлена. Выдайте эти права в настройках канала в Telegram — запись продолжится сама.';

  @override
  String get channelWasPublicBanner =>
      'Канал был публичным: файл ключей мог скопировать кто угодно. Если пароль хранилища мог быть угадан, смените главный ключ: Безопасность → «Сменить главный ключ».';

  @override
  String get secBlockedPassword => 'Пароль не сменить, пока';

  @override
  String get secBlockedRecoveryKey =>
      'Новый ключ восстановления не создать, пока';

  @override
  String get secBlockedMainKey => 'Главный ключ не сменить, пока';

  @override
  String get secBlockedSetPassword => 'Пароль не задать, пока';

  @override
  String get secBlockedPublic =>
      'канал публичный: новый файл ключей увидели бы все. Сделайте канал частным в его настройках в Telegram.';

  @override
  String get secBlockedAutoDelete =>
      'в канале включено автоудаление: Telegram стёр бы новый файл ключей. Выключите автоудаление в настройках канала в Telegram.';

  @override
  String get secBlockedProtected =>
      'в канале включён запрет копирования: запись в канал остановлена. Выключите «Запретить копирование» в настройках канала в Telegram.';

  @override
  String get secBlockedRights =>
      'не хватает прав в канале: новый файл ключей не записать. Выдайте права публиковать, редактировать и удалять сообщения в настройках канала в Telegram.';

  @override
  String get keysBannerCopyStuck =>
      'Копию файла ключей в канале не удаётся проверить: скачанный файл не совпадает с отправленным. Новый пароль действует, но старые копии не удалены, и старый пароль тоже открывает хранилище. Проверьте связь; если не поможет — сообщите об ошибке.';

  @override
  String get keysBannerCopyStuckKey =>
      'Копию файла ключей в канале не удаётся проверить: скачанный файл не совпадает с отправленным. Новый ключ действует, но старые копии не удалены, и старый ключ тоже открывает хранилище. Проверьте связь; если не поможет — сообщите об ошибке.';

  @override
  String get keysBannerCopyStuckFirst =>
      'Копию файла ключей в канале не удаётся проверить: скачанный файл не совпадает с отправленным. Пароль действует, но старые копии не удалены. Проверьте связь; если не поможет — сообщите об ошибке.';

  @override
  String get keysUnlockTitle => 'Пароль хранилища';

  @override
  String get keysUnlockNeedText =>
      'Главный ключ хранилища изменён на другом устройстве. Введите пароль хранилища, заданный там, или новый ключ восстановления. Пока пароль не введён, файлы этого профиля не синхронизируются и фоновые задачи стоят.';

  @override
  String get keysUnlockHeldText =>
      'Ключи хранилища изменены не этим приложением. Если пароль меняли вы на другом устройстве, введите новый пароль. Если нет, файл ключей в канале мог подменить кто-то другой: смените пароль хранилища и главный ключ, когда профиль откроется.';

  @override
  String get keysUnlockDone => 'Пароль принят. Синхронизация продолжается.';

  @override
  String get keysUnlockNotFound =>
      'Текущий файл ключей не найден в канале. Проверьте связь и повторите.';

  @override
  String get pfTitle => 'Профили';

  @override
  String pfAvatar(String name) {
    return 'Профиль «$name». Профили';
  }

  @override
  String get pfAdd => 'Добавить профиль';

  @override
  String get pfAddHint => 'Другой аккаунт Telegram или другое хранилище';

  @override
  String get pfCurrent => 'Текущий';

  @override
  String get pfOneOpen =>
      'Пока работает только текущий профиль. Остальные ждут, параллельная работа появится позже.';

  @override
  String get pfOpening => 'Открываем профиль…';

  @override
  String get frBackToApp => 'Вернуться в приложение';

  @override
  String get frAlreadyHere =>
      'Хранилище этого аккаунта уже есть на этом устройстве. Можно создать ещё одно или вернуться в приложение.';

  @override
  String get pfBusyTitle => 'Переключить профиль?';

  @override
  String pfBusyText(String name) {
    return 'В профиле «$name» идёт работа: передачи, синхронизация или перешифровка. Она остановится и продолжится, когда вы вернётесь к этому профилю.';
  }

  @override
  String get pfSwitch => 'Переключить';

  @override
  String frConnectChosen(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Подключить $count хранилища',
      many: 'Подключить $count хранилищ',
      few: 'Подключить $count хранилища',
      one: 'Подключить $count хранилище',
    );
    return '$_temp0';
  }

  @override
  String get frChooseHint =>
      'Отмечены все найденные хранилища. Каждое станет отдельным профилем; пароль спросим для каждого по очереди.';

  @override
  String frUnlockWhich(String title, int place, int total) {
    return '«$title» — $place из $total';
  }

  @override
  String frDoneStorage(String title) {
    return '«$title»';
  }

  @override
  String frDoneFailed(String title) {
    return 'Вход для «$title» не удался — подключите позже';
  }

  @override
  String get frLaterHint =>
      'Отложенные хранилища подключаются позже: аватар профиля → «Добавить профиль».';

  @override
  String frConnectingOne(String title) {
    return 'Подключаю «$title»…';
  }

  @override
  String get frConnectLater => 'Подключить позже';

  @override
  String frExtraLoginTitle(String title) {
    return 'Вход для «$title»';
  }

  @override
  String get frExtraLoginText =>
      'У каждого хранилища свой профиль и свой сеанс Telegram. Войдите в тот же аккаунт ещё раз: в «Устройствах» Telegram появится отдельная строка Mnemos.';

  @override
  String get frOtherAccount =>
      'Это другой аккаунт Telegram. Хранилище отложено: подключите его позже, войдя в тот же аккаунт.';

  @override
  String get frConnectedManyTitle => 'Хранилища подключены';

  @override
  String pfLockedTitle(String name) {
    return 'Профиль «$name» заблокирован';
  }

  @override
  String get pfLockedText =>
      'Строгий режим: ключ профиля не хранится на устройстве. Введите пароль хранилища этого профиля.';

  @override
  String get pfUnlock => 'Открыть';

  @override
  String pfStrictSection(String name) {
    return 'Профиль «$name»';
  }

  @override
  String get pfStrict => 'Строгий режим';

  @override
  String get pfStrictText =>
      'Ключ профиля не хранится на устройстве: пароль хранилища при каждом открытии. Пока приложение заблокировано, профиль закрыт и фоновый бэкап не работает.';

  @override
  String get pfStrictOnTitle => 'Включить строгий режим?';

  @override
  String get pfStrictOnText =>
      'Ключ профиля удалится с устройства. При каждом запуске и после блокировки приложения профиль попросит пароль хранилища; без сети его не открыть. Пока профиль закрыт, фоновый бэкап и синхронизация этого профиля не работают. Без замка приложения профиль закрывается только при перезапуске или кнопкой «Заблокировать профиль».';

  @override
  String get pfStrictOffTitle => 'Выключить строгий режим?';

  @override
  String get pfStrictOffText =>
      'Ключ профиля снова будет храниться в системном хранилище ключей этого устройства.';

  @override
  String get pfStorePassword => 'Пароль хранилища';

  @override
  String get pfLockNow => 'Заблокировать профиль';

  @override
  String get pfStrictNotOpen =>
      'Откройте профиль, чтобы изменить строгий режим.';

  @override
  String get pfUnlockNetwork =>
      'Не удалось открыть: нужен доступ к Telegram. Проверьте сеть и повторите. Попытка не засчитана.';

  @override
  String get pfUnlocking => 'Открываю профиль';

  @override
  String get pfStrictRotating =>
      'Сначала дождитесь, пока решится смена главного ключа.';

  @override
  String get secRotateStrict =>
      'В строгом режиме главный ключ не сменить: новый ключ хранился бы на устройстве, пока смена не решится. Выключите строгий режим в «Замке приложения», смените ключ и включите снова.';

  @override
  String get pfLock => 'Замок профиля';

  @override
  String get pfLockOffText =>
      'Выключен. Профиль открывается вместе с приложением.';

  @override
  String get pfLockOnPin => 'Включён: PIN-код профиля';

  @override
  String get pfLockOnPassword => 'Включён: пароль профиля';

  @override
  String get pfLockStrict =>
      'В строгом режиме профиль и так открывается паролем хранилища.';

  @override
  String pfLockChoose(String name) {
    return 'Чем закрыть профиль «$name»?';
  }

  @override
  String get pfLockText =>
      'Спрашивается при переключении на профиль, при запуске и после блокировки приложения. Ключи остаются на устройстве, фоновый бэкап работает. Неверные попытки считаются вместе с замком приложения.';

  @override
  String get pfLockSetPassword => 'Задать пароль профиля';

  @override
  String get pfLockPinField => 'PIN-код профиля';

  @override
  String get pfLockPasswordField => 'Пароль профиля';

  @override
  String get pfLockScreenText =>
      'Профиль закрыт своим замком. Введите его PIN-код или пароль.';

  @override
  String get pfLockForgotText =>
      'Введите пароль хранилища этого профиля: замок профиля снимется, новый можно задать в «Замке приложения».';

  @override
  String get pfLockUseOwn => 'Ввести PIN-код или пароль профиля';

  @override
  String get pfLockOffTitle => 'Выключить замок профиля?';

  @override
  String get pfLockOff => 'Выключить';

  @override
  String get pfLockFailed =>
      'Не получилось сохранить замок профиля. Повторите.';

  @override
  String get frSuggestedHint =>
      'Мы предложили фразу. Запишите её или введите свой пароль.';

  @override
  String get frModeTitle => 'Как настроить?';

  @override
  String get frModeText =>
      'Всё, что пропустите сейчас, можно настроить потом в настройках.';

  @override
  String get frModeQuick => 'Быстрая настройка';

  @override
  String get frModeQuickText =>
      'Рекомендуется. Пароль — и хранилище готово. Ключ восстановления сохраните позже, остальное — по умолчанию.';

  @override
  String get frModeDetailed => 'Подробная';

  @override
  String get frModeDetailedText =>
      'Ключ восстановления сейчас, затем защита приложения, бэкап и зеркало.';

  @override
  String get frVerifyLater => 'Проверить позже';

  @override
  String get frSkipSetup => 'Пропустить всё, настроить потом';

  @override
  String get frDonePassword => 'Пароль хранилища';

  @override
  String get frDoneKeyUnsaved =>
      'Ключ восстановления не сохранён — сохраните его на главном экране';

  @override
  String get frDoneKeyUnverified =>
      'Ключ восстановления не проверен — проверьте в настройках';

  @override
  String get rkUnsavedBanner =>
      'Ключ восстановления не сохранён. Если забудете пароль хранилища, без ключа восстановления данные не вернуть.';

  @override
  String rkUnsavedBannerNamed(String name) {
    return '«$name»: ключ восстановления не сохранён. Если забудете пароль хранилища, без ключа восстановления данные не вернуть.';
  }

  @override
  String get rkSave => 'Сохранить ключ';

  @override
  String get rkUnverifiedBanner =>
      'Ключ восстановления не проверен. Убедитесь, что он записан без ошибок.';

  @override
  String rkUnverifiedBannerNamed(String name) {
    return '«$name»: ключ восстановления не проверен. Убедитесь, что он записан без ошибок.';
  }

  @override
  String get rkCheck => 'Проверить';

  @override
  String get secNewKeyUnsaved =>
      'Ключ восстановления ещё не сохранён. Создадим его и покажем один раз: запишите, распечатайте или скопируйте.';

  @override
  String get secNewKeyShow => 'Создать и показать ключ';

  @override
  String get sVerifyRecoveryKey => 'Проверить ключ восстановления';

  @override
  String get dVerifyRecoveryKey =>
      'Ввести 24 слова и убедиться, что ключ подходит';

  @override
  String get secVerifyText =>
      'Введите все 24 слова ключа восстановления — через пробел или вставкой. Ключ сверяется с файлом ключей хранилища и нигде не сохраняется.';

  @override
  String get secVerifyCheck => 'Проверить';

  @override
  String get secVerifyOk => 'Ключ подходит. Храните его в надёжном месте.';

  @override
  String get secVerifyWrong =>
      'Этот ключ не открывает хранилище. Проверьте слова или создайте новый ключ.';

  @override
  String get secVerifyNewKey => 'Создать новый ключ';

  @override
  String get secVerifyDone => 'Готово';

  @override
  String get frSearchFailedTitle =>
      'Не удалось проверить, есть ли у аккаунта хранилище';

  @override
  String get frSearchFailedText =>
      'Пока это не ясно, новое хранилище не создаётся: иначе у аккаунта появилось бы второе. Проверьте связь и повторите.';

  @override
  String get frCreateFailedTitle => 'Не удалось создать хранилище';

  @override
  String get frCreateFailedText =>
      'Проверьте связь и повторите: уже начатое хранилище будет достроено.';

  @override
  String get frOtherAccountLogin => 'Войти другим аккаунтом';

  @override
  String get frSecondDeviceTitle =>
      'Откройте Mnemos на первом устройстве и нажмите «Защитить»';

  @override
  String frSecondDeviceText(String title) {
    return 'У хранилища «$title» ещё нет пароля: ключ к нему есть только на устройстве, где его создали. Задайте там пароль — и здесь можно будет войти с ним.';
  }

  @override
  String get frCheckAgain => 'Проверить снова';

  @override
  String get frStillNoPassword =>
      'Пароль ещё не задан. Нажмите «Защитить» на первом устройстве и проверьте снова.';

  @override
  String get frFirstDeviceGoneLink => 'Первого устройства больше нет';

  @override
  String get frFirstDeviceGoneTitle =>
      'Без первого устройства файлы не открыть';

  @override
  String get frFirstDeviceGoneText =>
      'Ключ к этому хранилищу был только на первом устройстве. Если Mnemos там переустановили или устройство сбросили, ключ пропал вместе с ним, и файлы этого хранилища не открыть ничем. Можно начать заново: удалить старое хранилище и создать новое.';

  @override
  String frStartOverText(String title) {
    return 'Канал «$title» и все файлы в нём будут удалены. Если первое устройство на самом деле есть — например, ПК выключен, — файлы пропадут. Это нельзя отменить.';
  }

  @override
  String frStartOverTextKeep(String title) {
    return 'Сообщения Mnemos в канале «$title» будут удалены: старое хранилище и все его файлы. Ваши сообщения и сам канал останутся. Если первое устройство на самом деле есть — например, ПК выключен, — файлы пропадут. Это нельзя отменить.';
  }

  @override
  String get frStartOverWord => 'удалить';

  @override
  String frStartOverType(String word) {
    return 'Чтобы продолжить, введите слово «$word»';
  }

  @override
  String get frStartOverButton => 'Удалить и начать заново';

  @override
  String get frStartOverKeep => 'Оставить';

  @override
  String frStartOverNotOwner(String title) {
    return 'Канал «$title» нельзя удалить из Mnemos: этот аккаунт в нём не владелец. Канал останется в Telegram; удалить его может владелец (канал → ⋮ → «Удалить канал»). Новое хранилище создадим сейчас.';
  }

  @override
  String get frNoPasswordMark =>
      'Пароль не задан — открывается только на первом устройстве';

  @override
  String get frNotDeleted =>
      'Не удалось удалить канал. Ничего не изменилось — повторите.';

  @override
  String get frWriteFailed =>
      'Не удалось записать профиль на это устройство. Повторите.';

  @override
  String get pwUnsetBanner => 'Файлы можно потерять';

  @override
  String pwUnsetBannerNamed(String name) {
    return '«$name»: файлы можно потерять';
  }

  @override
  String get pwUnsetDetailsTitle => 'Почему файлы можно потерять';

  @override
  String get pwUnsetDetails =>
      'Ключ к файлам сейчас только на этом устройстве. Удаление приложения, сброс или потеря телефона, переустановка системы — и файлы не открыть ничем. Задайте пароль — и файлы не пропадут.';

  @override
  String get protectAction => 'Защитить';

  @override
  String get rkUnseenBanner => 'Сохраните ключ на случай, если забудете пароль';

  @override
  String rkUnseenBannerNamed(String name) {
    return '«$name»: сохраните ключ на случай, если забудете пароль';
  }

  @override
  String get rkSaveShort => 'Сохранить';

  @override
  String get protectTitle => 'Защитить хранилище';

  @override
  String get protectText =>
      'Ключ к файлам сейчас только на этом устройстве. Задайте пароль — и файлы не пропадут.';

  @override
  String get protectLockFirst =>
      'Сначала введите PIN-код или пароль приложения.';

  @override
  String get protectDone =>
      'Пароль задан. Теперь сохраните ключ восстановления — на случай, если забудете пароль.';

  @override
  String get protectFirstText =>
      'Сначала защитите хранилище: задайте пароль. Без него это недоступно — ключ к файлам только на этом устройстве.';

  @override
  String wpProtectFirstNamed(String name) {
    return 'Сначала защитите «$name»: пока у хранилища нет пароля, стирание после неверных попыток выключено — иначе оно уничтожило бы единственный ключ к его файлам.';
  }

  @override
  String wpResumed(int count) {
    return 'Стирание после $count ошибок снова включено';
  }

  @override
  String get wpDamagedSetup =>
      'Стирание после неверных попыток недоступно: прерванное создание хранилища оставило на устройстве повреждённую запись. Ключ к файлам этого хранилища может быть только здесь, поэтому Mnemos его не сотрёт.';

  @override
  String pwMoreChars(int count) {
    return 'Ещё $count символов';
  }

  @override
  String get pwTooSimple => 'Слишком простой — сделайте пароль длиннее';

  @override
  String get photosQuestionTitle => 'Сохранять фото с телефона?';

  @override
  String get photosQuestionText =>
      'Фото и видео с этого телефона будут сохраняться в хранилище — по Wi-Fi и на зарядке. Папки и сеть можно изменить в настройках.';

  @override
  String get photosEnable => 'Включить';

  @override
  String get sSetPassword => 'Задать пароль хранилища';

  @override
  String keyMissingNoPassword(String name) {
    return 'Ключ к хранилищу «$name» на этом устройстве не прочитать. Если у хранилища есть пароль, удалите профиль и подключите хранилище заново с паролем. Если пароля не было, файлы этого хранилища открыть нечем — можно начать заново с новым хранилищем.';
  }
}
