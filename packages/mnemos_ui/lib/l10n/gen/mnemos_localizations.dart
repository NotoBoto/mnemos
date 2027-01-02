import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show GlobalMaterialLocalizations;
import 'package:intl/intl.dart' as intl;

import 'mnemos_localizations_en.dart';
import 'mnemos_localizations_ru.dart';

// ignore_for_file: type=lint

/// Callers can lookup localized strings with an instance of MnemosL10n
/// returned by `MnemosL10n.of(context)`.
///
/// Applications need to include `MnemosL10n.delegate()` in their app's
/// `localizationDelegates` list, and the locales they support in the app's
/// `supportedLocales` list. For example:
///
/// ```dart
/// import 'gen/mnemos_localizations.dart';
///
/// return MaterialApp(
///   localizationsDelegates: MnemosL10n.localizationsDelegates,
///   supportedLocales: MnemosL10n.supportedLocales,
///   home: MyApplicationHome(),
/// );
/// ```
///
/// ## Update pubspec.yaml
///
/// Please make sure to update your pubspec.yaml to include the following
/// packages:
///
/// ```yaml
/// dependencies:
///   # Internationalization support.
///   flutter_localizations:
///     sdk: flutter
///   intl: any # Use the pinned version from flutter_localizations
///
///   # Rest of dependencies
/// ```
///
/// ## iOS Applications
///
/// iOS applications define key application metadata, including supported
/// locales, in an Info.plist file that is built into the application bundle.
/// To configure the locales supported by your app, you’ll need to edit this
/// file.
///
/// First, open your project’s ios/Runner.xcworkspace Xcode workspace file.
/// Then, in the Project Navigator, open the Info.plist file under the Runner
/// project’s Runner folder.
///
/// Next, select the Information Property List item, select Add Item from the
/// Editor menu, then select Localizations from the pop-up menu.
///
/// Select and expand the newly-created Localizations item then, for each
/// locale your application supports, add a new item and select the locale
/// you wish to add from the pop-up menu in the Value field. This list should
/// be consistent with the languages listed in the MnemosL10n.supportedLocales
/// property.
abstract class MnemosL10n {
  MnemosL10n(String locale)
    : localeName = intl.Intl.canonicalizedLocale(locale.toString());

  final String localeName;

  static MnemosL10n of(BuildContext context) {
    return Localizations.of<MnemosL10n>(context, MnemosL10n)!;
  }

  static const LocalizationsDelegate<MnemosL10n> delegate =
      _MnemosL10nDelegate();

  /// A list of this localizations delegate along with the default localizations
  /// delegates.
  ///
  /// Returns a list of localizations delegates containing this delegate along with
  /// GlobalMaterialLocalizations.delegates.
  ///
  /// Additional delegates can be added by appending to this list in
  /// MaterialApp. This list does not have to be used at all if a custom list
  /// of delegates is preferred or required.
  static const List<LocalizationsDelegate<dynamic>> localizationsDelegates =
      <LocalizationsDelegate<dynamic>>[
        delegate,
        ...GlobalMaterialLocalizations.delegates,
      ];

  /// A list of this localizations delegate's supported locales.
  static const List<Locale> supportedLocales = <Locale>[
    Locale('en'),
    Locale('ru'),
  ];

  /// No description provided for @nDays.
  ///
  /// In ru, this message translates to:
  /// **'{count, plural, one{{count} день} few{{count} дня} other{{count} дней}}'**
  String nDays(int count);

  /// No description provided for @nHours.
  ///
  /// In ru, this message translates to:
  /// **'{count, plural, one{{count} час} few{{count} часа} other{{count} часов}}'**
  String nHours(int count);

  /// No description provided for @nMinutes.
  ///
  /// In ru, this message translates to:
  /// **'{count, plural, one{{count} минута} few{{count} минуты} other{{count} минут}}'**
  String nMinutes(int count);

  /// No description provided for @nMonths.
  ///
  /// In ru, this message translates to:
  /// **'{count, plural, one{{count} месяц} few{{count} месяца} other{{count} месяцев}}'**
  String nMonths(int count);

  /// No description provided for @nSeconds.
  ///
  /// In ru, this message translates to:
  /// **'{count, plural, one{{count} секунда} few{{count} секунды} other{{count} секунд}}'**
  String nSeconds(int count);

  /// No description provided for @nFiles.
  ///
  /// In ru, this message translates to:
  /// **'{count, plural, one{{count} файл} few{{count} файла} other{{count} файлов}}'**
  String nFiles(int count);

  /// No description provided for @nKb.
  ///
  /// In ru, this message translates to:
  /// **'{count} КБ'**
  String nKb(int count);

  /// No description provided for @nMb.
  ///
  /// In ru, this message translates to:
  /// **'{count} МБ'**
  String nMb(int count);

  /// No description provided for @nGb.
  ///
  /// In ru, this message translates to:
  /// **'{count} ГБ'**
  String nGb(int count);

  /// No description provided for @nMbit.
  ///
  /// In ru, this message translates to:
  /// **'{count} Мбит/с'**
  String nMbit(int count);

  /// No description provided for @nPercent.
  ///
  /// In ru, this message translates to:
  /// **'{count}%'**
  String nPercent(int count);

  /// No description provided for @navPhotos.
  ///
  /// In ru, this message translates to:
  /// **'Фото'**
  String get navPhotos;

  /// No description provided for @navFiles.
  ///
  /// In ru, this message translates to:
  /// **'Файлы'**
  String get navFiles;

  /// No description provided for @navTransfers.
  ///
  /// In ru, this message translates to:
  /// **'Загрузки'**
  String get navTransfers;

  /// No description provided for @navShared.
  ///
  /// In ru, this message translates to:
  /// **'Общие'**
  String get navShared;

  /// No description provided for @navMore.
  ///
  /// In ru, this message translates to:
  /// **'Ещё'**
  String get navMore;

  /// No description provided for @navSettings.
  ///
  /// In ru, this message translates to:
  /// **'Настройки'**
  String get navSettings;

  /// No description provided for @navFavorites.
  ///
  /// In ru, this message translates to:
  /// **'Избранное'**
  String get navFavorites;

  /// No description provided for @navRecent.
  ///
  /// In ru, this message translates to:
  /// **'Недавние'**
  String get navRecent;

  /// No description provided for @navPcBackup.
  ///
  /// In ru, this message translates to:
  /// **'Бэкап ПК'**
  String get navPcBackup;

  /// No description provided for @navHiddenFolder.
  ///
  /// In ru, this message translates to:
  /// **'Скрытая папка'**
  String get navHiddenFolder;

  /// No description provided for @navTrash.
  ///
  /// In ru, this message translates to:
  /// **'Корзина'**
  String get navTrash;

  /// No description provided for @navDeviceBackup.
  ///
  /// In ru, this message translates to:
  /// **'Бэкап устройства'**
  String get navDeviceBackup;

  /// No description provided for @navFreeSpace.
  ///
  /// In ru, this message translates to:
  /// **'Освободить место'**
  String get navFreeSpace;

  /// No description provided for @navExport.
  ///
  /// In ru, this message translates to:
  /// **'Экспорт'**
  String get navExport;

  /// No description provided for @navAbout.
  ///
  /// In ru, this message translates to:
  /// **'О программе'**
  String get navAbout;

  /// No description provided for @photosFeed.
  ///
  /// In ru, this message translates to:
  /// **'Лента'**
  String get photosFeed;

  /// No description provided for @photosAlbums.
  ///
  /// In ru, this message translates to:
  /// **'Альбомы'**
  String get photosAlbums;

  /// No description provided for @photosPlaces.
  ///
  /// In ru, this message translates to:
  /// **'Места'**
  String get photosPlaces;

  /// No description provided for @photosMemories.
  ///
  /// In ru, this message translates to:
  /// **'Воспоминания'**
  String get photosMemories;

  /// No description provided for @sharedByMe.
  ///
  /// In ru, this message translates to:
  /// **'Я поделился'**
  String get sharedByMe;

  /// No description provided for @sharedWithMe.
  ///
  /// In ru, this message translates to:
  /// **'Доступные мне'**
  String get sharedWithMe;

  /// No description provided for @emptyPhotos.
  ///
  /// In ru, this message translates to:
  /// **'Здесь появятся ваши фото и видео'**
  String get emptyPhotos;

  /// No description provided for @emptyFiles.
  ///
  /// In ru, this message translates to:
  /// **'Здесь появятся ваши файлы и папки'**
  String get emptyFiles;

  /// No description provided for @emptyTransfers.
  ///
  /// In ru, this message translates to:
  /// **'Загрузок и скачиваний пока нет'**
  String get emptyTransfers;

  /// No description provided for @emptyShared.
  ///
  /// In ru, this message translates to:
  /// **'Пока ничего не открыто для других'**
  String get emptyShared;

  /// No description provided for @emptyScreen.
  ///
  /// In ru, this message translates to:
  /// **'Этот раздел появится позже'**
  String get emptyScreen;

  /// No description provided for @dropHint.
  ///
  /// In ru, this message translates to:
  /// **'Отпустите, чтобы загрузить сюда'**
  String get dropHint;

  /// No description provided for @lostFolderName.
  ///
  /// In ru, this message translates to:
  /// **'Потерянные'**
  String get lostFolderName;

  /// No description provided for @conflictCopyLabel.
  ///
  /// In ru, this message translates to:
  /// **'Копия конфликта'**
  String get conflictCopyLabel;

  /// No description provided for @conflictCopyOf.
  ///
  /// In ru, this message translates to:
  /// **'Копия конфликта файла «{name}»'**
  String conflictCopyOf(String name);

  /// No description provided for @catAppearance.
  ///
  /// In ru, this message translates to:
  /// **'Внешний вид'**
  String get catAppearance;

  /// No description provided for @catInterface.
  ///
  /// In ru, this message translates to:
  /// **'Интерфейс и навигация'**
  String get catInterface;

  /// No description provided for @catPhotos.
  ///
  /// In ru, this message translates to:
  /// **'Фото'**
  String get catPhotos;

  /// No description provided for @catPhotoBackup.
  ///
  /// In ru, this message translates to:
  /// **'Бэкап фото и видео'**
  String get catPhotoBackup;

  /// No description provided for @catDeviceBackup.
  ///
  /// In ru, this message translates to:
  /// **'Бэкап устройства'**
  String get catDeviceBackup;

  /// No description provided for @catPcBackup.
  ///
  /// In ru, this message translates to:
  /// **'Бэкап ПК'**
  String get catPcBackup;

  /// No description provided for @catTransfer.
  ///
  /// In ru, this message translates to:
  /// **'Передача и сеть'**
  String get catTransfer;

  /// No description provided for @catStorage.
  ///
  /// In ru, this message translates to:
  /// **'Хранилище и кэш'**
  String get catStorage;

  /// No description provided for @catSharing.
  ///
  /// In ru, this message translates to:
  /// **'Общий доступ'**
  String get catSharing;

  /// No description provided for @catTrash.
  ///
  /// In ru, this message translates to:
  /// **'Корзина'**
  String get catTrash;

  /// No description provided for @catSecurity.
  ///
  /// In ru, this message translates to:
  /// **'Безопасность'**
  String get catSecurity;

  /// No description provided for @catProfiles.
  ///
  /// In ru, this message translates to:
  /// **'Профили и Telegram'**
  String get catProfiles;

  /// No description provided for @catDevices.
  ///
  /// In ru, this message translates to:
  /// **'Синхронизация устройств'**
  String get catDevices;

  /// No description provided for @catNotifications.
  ///
  /// In ru, this message translates to:
  /// **'Уведомления'**
  String get catNotifications;

  /// No description provided for @catWindow.
  ///
  /// In ru, this message translates to:
  /// **'Окно и система'**
  String get catWindow;

  /// No description provided for @catData.
  ///
  /// In ru, this message translates to:
  /// **'Данные и обслуживание'**
  String get catData;

  /// No description provided for @catEnergy.
  ///
  /// In ru, this message translates to:
  /// **'Энергия и трафик'**
  String get catEnergy;

  /// No description provided for @catDiagnostics.
  ///
  /// In ru, this message translates to:
  /// **'Диагностика и обновления'**
  String get catDiagnostics;

  /// No description provided for @museMnemosyne.
  ///
  /// In ru, this message translates to:
  /// **'Мнемосина'**
  String get museMnemosyne;

  /// No description provided for @museAttrMnemosyne.
  ///
  /// In ru, this message translates to:
  /// **'память, золото'**
  String get museAttrMnemosyne;

  /// No description provided for @museCalliope.
  ///
  /// In ru, this message translates to:
  /// **'Каллиопа'**
  String get museCalliope;

  /// No description provided for @museAttrCalliope.
  ///
  /// In ru, this message translates to:
  /// **'эпос, царский пурпур'**
  String get museAttrCalliope;

  /// No description provided for @museClio.
  ///
  /// In ru, this message translates to:
  /// **'Клио'**
  String get museClio;

  /// No description provided for @museAttrClio.
  ///
  /// In ru, this message translates to:
  /// **'история, сепия свитка'**
  String get museAttrClio;

  /// No description provided for @museErato.
  ///
  /// In ru, this message translates to:
  /// **'Эрато'**
  String get museErato;

  /// No description provided for @museAttrErato.
  ///
  /// In ru, this message translates to:
  /// **'любовная лирика, роза'**
  String get museAttrErato;

  /// No description provided for @museEuterpe.
  ///
  /// In ru, this message translates to:
  /// **'Евтерпа'**
  String get museEuterpe;

  /// No description provided for @museAttrEuterpe.
  ///
  /// In ru, this message translates to:
  /// **'музыка, небесная флейта'**
  String get museAttrEuterpe;

  /// No description provided for @museMelpomene.
  ///
  /// In ru, this message translates to:
  /// **'Мельпомена'**
  String get museMelpomene;

  /// No description provided for @museAttrMelpomene.
  ///
  /// In ru, this message translates to:
  /// **'трагедия, кровь и вино'**
  String get museAttrMelpomene;

  /// No description provided for @musePolyhymnia.
  ///
  /// In ru, this message translates to:
  /// **'Полигимния'**
  String get musePolyhymnia;

  /// No description provided for @museAttrPolyhymnia.
  ///
  /// In ru, this message translates to:
  /// **'гимны, туманное покрывало'**
  String get museAttrPolyhymnia;

  /// No description provided for @museTerpsichore.
  ///
  /// In ru, this message translates to:
  /// **'Терпсихора'**
  String get museTerpsichore;

  /// No description provided for @museAttrTerpsichore.
  ///
  /// In ru, this message translates to:
  /// **'танец, закат'**
  String get museAttrTerpsichore;

  /// No description provided for @museThalia.
  ///
  /// In ru, this message translates to:
  /// **'Талия'**
  String get museThalia;

  /// No description provided for @museAttrThalia.
  ///
  /// In ru, this message translates to:
  /// **'комедия, венок плюща'**
  String get museAttrThalia;

  /// No description provided for @museUrania.
  ///
  /// In ru, this message translates to:
  /// **'Урания'**
  String get museUrania;

  /// No description provided for @museAttrUrania.
  ///
  /// In ru, this message translates to:
  /// **'астрономия, звёздная бирюза'**
  String get museAttrUrania;

  /// No description provided for @oSystem.
  ///
  /// In ru, this message translates to:
  /// **'Как в системе'**
  String get oSystem;

  /// No description provided for @oLight.
  ///
  /// In ru, this message translates to:
  /// **'Светлая'**
  String get oLight;

  /// No description provided for @oDark.
  ///
  /// In ru, this message translates to:
  /// **'Тёмная'**
  String get oDark;

  /// No description provided for @oCompact.
  ///
  /// In ru, this message translates to:
  /// **'Компактная'**
  String get oCompact;

  /// No description provided for @oStandard.
  ///
  /// In ru, this message translates to:
  /// **'Обычная'**
  String get oStandard;

  /// No description provided for @oComfortable.
  ///
  /// In ru, this message translates to:
  /// **'Просторная'**
  String get oComfortable;

  /// No description provided for @oDmy.
  ///
  /// In ru, this message translates to:
  /// **'ДД.ММ.ГГГГ'**
  String get oDmy;

  /// No description provided for @oYmd.
  ///
  /// In ru, this message translates to:
  /// **'ГГГГ-ММ-ДД'**
  String get oYmd;

  /// No description provided for @oDecimal.
  ///
  /// In ru, this message translates to:
  /// **'КБ = 1000 байт'**
  String get oDecimal;

  /// No description provided for @oBinary.
  ///
  /// In ru, this message translates to:
  /// **'КБ = 1024 байта'**
  String get oBinary;

  /// No description provided for @oList.
  ///
  /// In ru, this message translates to:
  /// **'Список'**
  String get oList;

  /// No description provided for @oGrid.
  ///
  /// In ru, this message translates to:
  /// **'Сетка'**
  String get oGrid;

  /// No description provided for @oByName.
  ///
  /// In ru, this message translates to:
  /// **'По имени'**
  String get oByName;

  /// No description provided for @oByDate.
  ///
  /// In ru, this message translates to:
  /// **'По дате'**
  String get oByDate;

  /// No description provided for @oBySize.
  ///
  /// In ru, this message translates to:
  /// **'По размеру'**
  String get oBySize;

  /// No description provided for @oByType.
  ///
  /// In ru, this message translates to:
  /// **'По типу'**
  String get oByType;

  /// No description provided for @oAlways.
  ///
  /// In ru, this message translates to:
  /// **'Всегда'**
  String get oAlways;

  /// No description provided for @oOnButton.
  ///
  /// In ru, this message translates to:
  /// **'По кнопке'**
  String get oOnButton;

  /// No description provided for @oHidden.
  ///
  /// In ru, this message translates to:
  /// **'Скрыта'**
  String get oHidden;

  /// No description provided for @oDestructiveOnly.
  ///
  /// In ru, this message translates to:
  /// **'Только для удаления'**
  String get oDestructiveOnly;

  /// No description provided for @oNever.
  ///
  /// In ru, this message translates to:
  /// **'Никогда'**
  String get oNever;

  /// No description provided for @oByDay.
  ///
  /// In ru, this message translates to:
  /// **'По дням'**
  String get oByDay;

  /// No description provided for @oByMonth.
  ///
  /// In ru, this message translates to:
  /// **'По месяцам'**
  String get oByMonth;

  /// No description provided for @oByYear.
  ///
  /// In ru, this message translates to:
  /// **'По годам'**
  String get oByYear;

  /// No description provided for @oInOrder.
  ///
  /// In ru, this message translates to:
  /// **'По порядку'**
  String get oInOrder;

  /// No description provided for @oRandom.
  ///
  /// In ru, this message translates to:
  /// **'Случайно'**
  String get oRandom;

  /// No description provided for @oFade.
  ///
  /// In ru, this message translates to:
  /// **'Растворение'**
  String get oFade;

  /// No description provided for @oSlide.
  ///
  /// In ru, this message translates to:
  /// **'Сдвиг'**
  String get oSlide;

  /// No description provided for @oNoTransition.
  ///
  /// In ru, this message translates to:
  /// **'Без перехода'**
  String get oNoTransition;

  /// No description provided for @oBlur.
  ///
  /// In ru, this message translates to:
  /// **'Размывать'**
  String get oBlur;

  /// No description provided for @oHide.
  ///
  /// In ru, this message translates to:
  /// **'Скрывать'**
  String get oHide;

  /// No description provided for @oShowAlways.
  ///
  /// In ru, this message translates to:
  /// **'Показывать всегда'**
  String get oShowAlways;

  /// No description provided for @oWifiOnly.
  ///
  /// In ru, this message translates to:
  /// **'Только Wi-Fi'**
  String get oWifiOnly;

  /// No description provided for @oWifiAndMobile.
  ///
  /// In ru, this message translates to:
  /// **'Wi-Fi и мобильная сеть'**
  String get oWifiAndMobile;

  /// No description provided for @oGentle.
  ///
  /// In ru, this message translates to:
  /// **'Щадящий'**
  String get oGentle;

  /// No description provided for @oNormal.
  ///
  /// In ru, this message translates to:
  /// **'Обычный'**
  String get oNormal;

  /// No description provided for @oAsk.
  ///
  /// In ru, this message translates to:
  /// **'Спрашивать'**
  String get oAsk;

  /// No description provided for @oConflictCopy.
  ///
  /// In ru, this message translates to:
  /// **'Сохранять копию конфликта'**
  String get oConflictCopy;

  /// No description provided for @oLastWins.
  ///
  /// In ru, this message translates to:
  /// **'Последняя правка побеждает'**
  String get oLastWins;

  /// No description provided for @oStable.
  ///
  /// In ru, this message translates to:
  /// **'Стабильные'**
  String get oStable;

  /// No description provided for @oBeta.
  ///
  /// In ru, this message translates to:
  /// **'Бета'**
  String get oBeta;

  /// No description provided for @oNoLimit.
  ///
  /// In ru, this message translates to:
  /// **'Без ограничения'**
  String get oNoLimit;

  /// No description provided for @oAnyCharge.
  ///
  /// In ru, this message translates to:
  /// **'Любой'**
  String get oAnyCharge;

  /// No description provided for @oManualOnly.
  ///
  /// In ru, this message translates to:
  /// **'Только вручную'**
  String get oManualOnly;

  /// No description provided for @oOff.
  ///
  /// In ru, this message translates to:
  /// **'Выключено'**
  String get oOff;

  /// No description provided for @oNeverPurge.
  ///
  /// In ru, this message translates to:
  /// **'Не очищать'**
  String get oNeverPurge;

  /// No description provided for @oNoExpiry.
  ///
  /// In ru, this message translates to:
  /// **'Бессрочно'**
  String get oNoExpiry;

  /// No description provided for @oImmediately.
  ///
  /// In ru, this message translates to:
  /// **'Сразу'**
  String get oImmediately;

  /// No description provided for @oHourly.
  ///
  /// In ru, this message translates to:
  /// **'Каждый час'**
  String get oHourly;

  /// No description provided for @oDaily.
  ///
  /// In ru, this message translates to:
  /// **'Каждый день'**
  String get oDaily;

  /// No description provided for @oWeekly.
  ///
  /// In ru, this message translates to:
  /// **'Раз в неделю'**
  String get oWeekly;

  /// No description provided for @oMonthly.
  ///
  /// In ru, this message translates to:
  /// **'Раз в месяц'**
  String get oMonthly;

  /// No description provided for @oManual.
  ///
  /// In ru, this message translates to:
  /// **'Вручную'**
  String get oManual;

  /// No description provided for @sThemeMode.
  ///
  /// In ru, this message translates to:
  /// **'Режим'**
  String get sThemeMode;

  /// No description provided for @sTheme.
  ///
  /// In ru, this message translates to:
  /// **'Цветовая тема'**
  String get sTheme;

  /// No description provided for @dTheme.
  ///
  /// In ru, this message translates to:
  /// **'Мнемосина и девять муз'**
  String get dTheme;

  /// No description provided for @sDynamicColor.
  ///
  /// In ru, this message translates to:
  /// **'Цвета из обоев'**
  String get sDynamicColor;

  /// No description provided for @dDynamicColor.
  ///
  /// In ru, this message translates to:
  /// **'Material You, Android 12 и новее'**
  String get dDynamicColor;

  /// No description provided for @sAmoled.
  ///
  /// In ru, this message translates to:
  /// **'Чёрный фон'**
  String get sAmoled;

  /// No description provided for @dAmoled.
  ///
  /// In ru, this message translates to:
  /// **'Для экранов AMOLED в тёмном режиме'**
  String get dAmoled;

  /// No description provided for @sTextScale.
  ///
  /// In ru, this message translates to:
  /// **'Размер текста'**
  String get sTextScale;

  /// No description provided for @dTextScale.
  ///
  /// In ru, this message translates to:
  /// **'Поверх системного размера шрифта'**
  String get dTextScale;

  /// No description provided for @sDensity.
  ///
  /// In ru, this message translates to:
  /// **'Плотность интерфейса'**
  String get sDensity;

  /// No description provided for @sLanguage.
  ///
  /// In ru, this message translates to:
  /// **'Язык'**
  String get sLanguage;

  /// No description provided for @sDateFormat.
  ///
  /// In ru, this message translates to:
  /// **'Формат даты'**
  String get sDateFormat;

  /// No description provided for @sSizeUnits.
  ///
  /// In ru, this message translates to:
  /// **'Единицы размера'**
  String get sSizeUnits;

  /// No description provided for @sShowExtensions.
  ///
  /// In ru, this message translates to:
  /// **'Показывать расширения файлов'**
  String get sShowExtensions;

  /// No description provided for @sAnimations.
  ///
  /// In ru, this message translates to:
  /// **'Анимации'**
  String get sAnimations;

  /// No description provided for @dAnimations.
  ///
  /// In ru, this message translates to:
  /// **'Выключаются и системной настройкой «уменьшить движение»'**
  String get dAnimations;

  /// No description provided for @sStartSection.
  ///
  /// In ru, this message translates to:
  /// **'Стартовый раздел'**
  String get sStartSection;

  /// No description provided for @sTabsLayout.
  ///
  /// In ru, this message translates to:
  /// **'Порядок и видимость вкладок'**
  String get sTabsLayout;

  /// No description provided for @sFilesView.
  ///
  /// In ru, this message translates to:
  /// **'Вид файлов по умолчанию'**
  String get sFilesView;

  /// No description provided for @sViewPerFolder.
  ///
  /// In ru, this message translates to:
  /// **'Запоминать вид для каждой папки'**
  String get sViewPerFolder;

  /// No description provided for @sSort.
  ///
  /// In ru, this message translates to:
  /// **'Сортировка'**
  String get sSort;

  /// No description provided for @sFoldersFirst.
  ///
  /// In ru, this message translates to:
  /// **'Папки сверху'**
  String get sFoldersFirst;

  /// No description provided for @sPhotoColumns.
  ///
  /// In ru, this message translates to:
  /// **'Колонки в сетке фото'**
  String get sPhotoColumns;

  /// No description provided for @sDetailsPanel.
  ///
  /// In ru, this message translates to:
  /// **'Панель «Сведения»'**
  String get sDetailsPanel;

  /// No description provided for @sConfirmActions.
  ///
  /// In ru, this message translates to:
  /// **'Подтверждения действий'**
  String get sConfirmActions;

  /// No description provided for @sFeedGrouping.
  ///
  /// In ru, this message translates to:
  /// **'Группировка ленты'**
  String get sFeedGrouping;

  /// No description provided for @sShowNotUploaded.
  ///
  /// In ru, this message translates to:
  /// **'Показывать незагруженные фото'**
  String get sShowNotUploaded;

  /// No description provided for @sMemories.
  ///
  /// In ru, this message translates to:
  /// **'Воспоминания'**
  String get sMemories;

  /// No description provided for @sPlacesMap.
  ///
  /// In ru, this message translates to:
  /// **'Карта мест'**
  String get sPlacesMap;

  /// No description provided for @sAutoplayVideo.
  ///
  /// In ru, this message translates to:
  /// **'Автовоспроизведение видео'**
  String get sAutoplayVideo;

  /// No description provided for @sLivePhotos.
  ///
  /// In ru, this message translates to:
  /// **'Живые фото'**
  String get sLivePhotos;

  /// No description provided for @sSlideshowInterval.
  ///
  /// In ru, this message translates to:
  /// **'Интервал слайд-шоу'**
  String get sSlideshowInterval;

  /// No description provided for @sSlideshowOrder.
  ///
  /// In ru, this message translates to:
  /// **'Порядок слайд-шоу'**
  String get sSlideshowOrder;

  /// No description provided for @sSlideshowTransition.
  ///
  /// In ru, this message translates to:
  /// **'Переходы слайд-шоу'**
  String get sSlideshowTransition;

  /// No description provided for @sPhotoFrame.
  ///
  /// In ru, this message translates to:
  /// **'Режим фоторамки'**
  String get sPhotoFrame;

  /// No description provided for @sMemoryWidgetLocked.
  ///
  /// In ru, this message translates to:
  /// **'Виджет «Воспоминание дня» при блокировке'**
  String get sMemoryWidgetLocked;

  /// No description provided for @dMemoryWidgetLocked.
  ///
  /// In ru, this message translates to:
  /// **'Что показывать, пока Mnemos заблокирован'**
  String get dMemoryWidgetLocked;

  /// No description provided for @sBackupEnabled.
  ///
  /// In ru, this message translates to:
  /// **'Бэкап фото и видео'**
  String get sBackupEnabled;

  /// No description provided for @sBackupFolders.
  ///
  /// In ru, this message translates to:
  /// **'Папки'**
  String get sBackupFolders;

  /// No description provided for @sBackupNetwork.
  ///
  /// In ru, this message translates to:
  /// **'Сеть'**
  String get sBackupNetwork;

  /// No description provided for @sBackupMobileLimit.
  ///
  /// In ru, this message translates to:
  /// **'Лимит мобильного трафика в месяц'**
  String get sBackupMobileLimit;

  /// No description provided for @sBackupChargingOnly.
  ///
  /// In ru, this message translates to:
  /// **'Только при зарядке'**
  String get sBackupChargingOnly;

  /// No description provided for @sBackupMinBattery.
  ///
  /// In ru, this message translates to:
  /// **'Минимальный заряд'**
  String get sBackupMinBattery;

  /// No description provided for @sBackupVideoWifiOnly.
  ///
  /// In ru, this message translates to:
  /// **'Видео только по Wi-Fi'**
  String get sBackupVideoWifiOnly;

  /// No description provided for @sBackupMaxFile.
  ///
  /// In ru, this message translates to:
  /// **'Лимит размера файла'**
  String get sBackupMaxFile;

  /// No description provided for @sSyncNow.
  ///
  /// In ru, this message translates to:
  /// **'Синхронизировать сейчас'**
  String get sSyncNow;

  /// No description provided for @dSyncNow.
  ///
  /// In ru, this message translates to:
  /// **'В обход ограничений сети и зарядки'**
  String get dSyncNow;

  /// No description provided for @sOfferTile.
  ///
  /// In ru, this message translates to:
  /// **'Добавить плитку в шторку'**
  String get sOfferTile;

  /// No description provided for @sDeviceBackupContacts.
  ///
  /// In ru, this message translates to:
  /// **'Контакты'**
  String get sDeviceBackupContacts;

  /// No description provided for @sDeviceBackupSms.
  ///
  /// In ru, this message translates to:
  /// **'SMS'**
  String get sDeviceBackupSms;

  /// No description provided for @sDeviceBackupCalls.
  ///
  /// In ru, this message translates to:
  /// **'Журнал звонков'**
  String get sDeviceBackupCalls;

  /// No description provided for @sDeviceBackupCalendar.
  ///
  /// In ru, this message translates to:
  /// **'Календарь'**
  String get sDeviceBackupCalendar;

  /// No description provided for @sDeviceBackupDocuments.
  ///
  /// In ru, this message translates to:
  /// **'Документы'**
  String get sDeviceBackupDocuments;

  /// No description provided for @sSchedule.
  ///
  /// In ru, this message translates to:
  /// **'Расписание'**
  String get sSchedule;

  /// No description provided for @sDeviceBackupVersions.
  ///
  /// In ru, this message translates to:
  /// **'Сколько версий хранить'**
  String get sDeviceBackupVersions;

  /// No description provided for @sPcBackupFolders.
  ///
  /// In ru, this message translates to:
  /// **'Папки'**
  String get sPcBackupFolders;

  /// No description provided for @sPcBackupExcludes.
  ///
  /// In ru, this message translates to:
  /// **'Исключения'**
  String get sPcBackupExcludes;

  /// No description provided for @dPcBackupExcludes.
  ///
  /// In ru, this message translates to:
  /// **'Маски, например *.tmp'**
  String get dPcBackupExcludes;

  /// No description provided for @sSendToMenu.
  ///
  /// In ru, this message translates to:
  /// **'Пункт «Отправить в Mnemos»'**
  String get sSendToMenu;

  /// No description provided for @sParallelTransfers.
  ///
  /// In ru, this message translates to:
  /// **'Одновременных загрузок'**
  String get sParallelTransfers;

  /// No description provided for @dParallelTransfers.
  ///
  /// In ru, this message translates to:
  /// **'Больше — быстрее, но выше риск ограничений Telegram'**
  String get dParallelTransfers;

  /// No description provided for @sUploadSpeedLimit.
  ///
  /// In ru, this message translates to:
  /// **'Лимит скорости отправки'**
  String get sUploadSpeedLimit;

  /// No description provided for @sDownloadSpeedLimit.
  ///
  /// In ru, this message translates to:
  /// **'Лимит скорости скачивания'**
  String get sDownloadSpeedLimit;

  /// No description provided for @sProxy.
  ///
  /// In ru, this message translates to:
  /// **'Прокси'**
  String get sProxy;

  /// No description provided for @sCautionMode.
  ///
  /// In ru, this message translates to:
  /// **'Режим осторожности'**
  String get sCautionMode;

  /// No description provided for @dCautionMode.
  ///
  /// In ru, this message translates to:
  /// **'Щадящий — одна передача и паузы между запросами'**
  String get dCautionMode;

  /// No description provided for @sRetries.
  ///
  /// In ru, this message translates to:
  /// **'Повторы при ошибке'**
  String get sRetries;

  /// No description provided for @sDownloadFolder.
  ///
  /// In ru, this message translates to:
  /// **'Папка для скачивания'**
  String get sDownloadFolder;

  /// No description provided for @sAskSaveLocation.
  ///
  /// In ru, this message translates to:
  /// **'Спрашивать, куда сохранить'**
  String get sAskSaveLocation;

  /// No description provided for @sThumbCache.
  ///
  /// In ru, this message translates to:
  /// **'Лимит кэша превью'**
  String get sThumbCache;

  /// No description provided for @sFileCache.
  ///
  /// In ru, this message translates to:
  /// **'Лимит кэша файлов'**
  String get sFileCache;

  /// No description provided for @sCacheLocation.
  ///
  /// In ru, this message translates to:
  /// **'Расположение кэша'**
  String get sCacheLocation;

  /// No description provided for @sOfflineFiles.
  ///
  /// In ru, this message translates to:
  /// **'Офлайн-файлы'**
  String get sOfflineFiles;

  /// No description provided for @sClearCache.
  ///
  /// In ru, this message translates to:
  /// **'Очистить кэш'**
  String get sClearCache;

  /// No description provided for @sFreeSpaceRules.
  ///
  /// In ru, this message translates to:
  /// **'Правила «Освободить место»'**
  String get sFreeSpaceRules;

  /// No description provided for @sAutoCleanupRules.
  ///
  /// In ru, this message translates to:
  /// **'Правила автоочистки'**
  String get sAutoCleanupRules;

  /// No description provided for @dAutoCleanupRules.
  ///
  /// In ru, this message translates to:
  /// **'По умолчанию правил нет'**
  String get dAutoCleanupRules;

  /// No description provided for @sLinkExpiry.
  ///
  /// In ru, this message translates to:
  /// **'Срок ссылки по умолчанию'**
  String get sLinkExpiry;

  /// No description provided for @sOfferLinkPassword.
  ///
  /// In ru, this message translates to:
  /// **'Предлагать пароль для ссылки'**
  String get sOfferLinkPassword;

  /// No description provided for @sLiveFoldersDefault.
  ///
  /// In ru, this message translates to:
  /// **'Живые папки по умолчанию'**
  String get sLiveFoldersDefault;

  /// No description provided for @sWarnSharedFolderAdd.
  ///
  /// In ru, this message translates to:
  /// **'Предупреждать при добавлении в общую папку'**
  String get sWarnSharedFolderAdd;

  /// No description provided for @sShowSenderName.
  ///
  /// In ru, this message translates to:
  /// **'Показывать отправителя по имени'**
  String get sShowSenderName;

  /// No description provided for @sStripGeo.
  ///
  /// In ru, this message translates to:
  /// **'Удалять геоданные'**
  String get sStripGeo;

  /// No description provided for @sRecreateShareChannel.
  ///
  /// In ru, this message translates to:
  /// **'Пересоздать канал шаринга'**
  String get sRecreateShareChannel;

  /// No description provided for @sReceivedMute.
  ///
  /// In ru, this message translates to:
  /// **'Полученные ссылки: выключать уведомления'**
  String get sReceivedMute;

  /// No description provided for @sReceivedArchive.
  ///
  /// In ru, this message translates to:
  /// **'Полученные ссылки: архивировать чат'**
  String get sReceivedArchive;

  /// No description provided for @sReceivedMarkRead.
  ///
  /// In ru, this message translates to:
  /// **'Полученные ссылки: отмечать прочитанным'**
  String get sReceivedMarkRead;

  /// No description provided for @sReceivedExcludeFolders.
  ///
  /// In ru, this message translates to:
  /// **'Полученные ссылки: исключать из папок с непрочитанными'**
  String get sReceivedExcludeFolders;

  /// No description provided for @sLeaveAfterDownload.
  ///
  /// In ru, this message translates to:
  /// **'Выходить из канала после скачивания'**
  String get sLeaveAfterDownload;

  /// No description provided for @sAskBeforeJoin.
  ///
  /// In ru, this message translates to:
  /// **'Спрашивать перед вступлением'**
  String get sAskBeforeJoin;

  /// No description provided for @sTrashDays.
  ///
  /// In ru, this message translates to:
  /// **'Срок хранения в корзине'**
  String get sTrashDays;

  /// No description provided for @dTrashDays.
  ///
  /// In ru, this message translates to:
  /// **'Общий для всех устройств хранилища'**
  String get dTrashDays;

  /// No description provided for @sLetheCaption.
  ///
  /// In ru, this message translates to:
  /// **'Подпись «Лета»'**
  String get sLetheCaption;

  /// No description provided for @sEmptyTrash.
  ///
  /// In ru, this message translates to:
  /// **'Очистить корзину'**
  String get sEmptyTrash;

  /// No description provided for @sAppLock.
  ///
  /// In ru, this message translates to:
  /// **'Замок приложения'**
  String get sAppLock;

  /// No description provided for @dAppLock.
  ///
  /// In ru, this message translates to:
  /// **'PIN, пароль приложения, биометрия'**
  String get dAppLock;

  /// No description provided for @sProfileLock.
  ///
  /// In ru, this message translates to:
  /// **'Замок профиля'**
  String get sProfileLock;

  /// No description provided for @dProfileLock.
  ///
  /// In ru, this message translates to:
  /// **'В том числе строгий режим по паролю хранилища'**
  String get dProfileLock;

  /// No description provided for @sAutoLock.
  ///
  /// In ru, this message translates to:
  /// **'Автоблокировка'**
  String get sAutoLock;

  /// No description provided for @sLockOnScreenOff.
  ///
  /// In ru, this message translates to:
  /// **'Блокировать при блокировке экрана'**
  String get sLockOnScreenOff;

  /// No description provided for @sWipeAfterFailures.
  ///
  /// In ru, this message translates to:
  /// **'Стирать локальные данные после неверных попыток'**
  String get sWipeAfterFailures;

  /// No description provided for @dWipeAfterFailures.
  ///
  /// In ru, this message translates to:
  /// **'На ПК не защищает от того, кто заранее скопировал папку приложения. Данные в Telegram не затрагиваются. Изменения, которые ещё не отправлены в Telegram, пропадут.'**
  String get dWipeAfterFailures;

  /// No description provided for @sWipeAttempts.
  ///
  /// In ru, this message translates to:
  /// **'Число попыток'**
  String get sWipeAttempts;

  /// No description provided for @sHideNamesWhenLocked.
  ///
  /// In ru, this message translates to:
  /// **'Скрывать имена файлов в уведомлениях, пока заблокировано'**
  String get sHideNamesWhenLocked;

  /// No description provided for @sSecureScreen.
  ///
  /// In ru, this message translates to:
  /// **'Запретить снимки экрана везде'**
  String get sSecureScreen;

  /// No description provided for @dSecureScreen.
  ///
  /// In ru, this message translates to:
  /// **'Экраны ключа восстановления и замка закрыты всегда. Эта настройка закрывает все экраны'**
  String get dSecureScreen;

  /// No description provided for @sHiddenFolder.
  ///
  /// In ru, this message translates to:
  /// **'Скрытая папка'**
  String get sHiddenFolder;

  /// No description provided for @sPadSizes.
  ///
  /// In ru, this message translates to:
  /// **'Выравнивание размеров файлов'**
  String get sPadSizes;

  /// No description provided for @dPadSizes.
  ///
  /// In ru, this message translates to:
  /// **'Скрывает точный размер файлов от Telegram ценой лишнего трафика'**
  String get dPadSizes;

  /// No description provided for @sChangePassword.
  ///
  /// In ru, this message translates to:
  /// **'Сменить пароль хранилища'**
  String get sChangePassword;

  /// No description provided for @sNewRecoveryKey.
  ///
  /// In ru, this message translates to:
  /// **'Создать новый ключ восстановления'**
  String get sNewRecoveryKey;

  /// No description provided for @dNewRecoveryKey.
  ///
  /// In ru, this message translates to:
  /// **'Показать старый нельзя: он нигде не хранится'**
  String get dNewRecoveryKey;

  /// No description provided for @sRotateMainKey.
  ///
  /// In ru, this message translates to:
  /// **'Сменить главный ключ'**
  String get sRotateMainKey;

  /// No description provided for @dRotateMainKey.
  ///
  /// In ru, this message translates to:
  /// **'С полной перешифровкой; завершается не раньше чем через ~30 дней'**
  String get dRotateMainKey;

  /// No description provided for @sEndOtherSessions.
  ///
  /// In ru, this message translates to:
  /// **'Завершить сеансы на других устройствах'**
  String get sEndOtherSessions;

  /// No description provided for @sProfilesList.
  ///
  /// In ru, this message translates to:
  /// **'Профили'**
  String get sProfilesList;

  /// No description provided for @sDefaultProfile.
  ///
  /// In ru, this message translates to:
  /// **'Профиль по умолчанию'**
  String get sDefaultProfile;

  /// No description provided for @sBackupProfilePriority.
  ///
  /// In ru, this message translates to:
  /// **'Приоритет профилей для бэкапа'**
  String get sBackupProfilePriority;

  /// No description provided for @sAccountAndChannel.
  ///
  /// In ru, this message translates to:
  /// **'Аккаунт и канал'**
  String get sAccountAndChannel;

  /// No description provided for @sCustomApiId.
  ///
  /// In ru, this message translates to:
  /// **'Свой api_id'**
  String get sCustomApiId;

  /// No description provided for @sAccountTtl.
  ///
  /// In ru, this message translates to:
  /// **'Срок самоуничтожения аккаунта'**
  String get sAccountTtl;

  /// No description provided for @dAccountTtl.
  ///
  /// In ru, this message translates to:
  /// **'Telegram удаляет аккаунт, если в него долго не входить'**
  String get dAccountTtl;

  /// No description provided for @sMirrorAccount.
  ///
  /// In ru, this message translates to:
  /// **'Зеркало во втором аккаунте'**
  String get sMirrorAccount;

  /// No description provided for @dMirrorAccount.
  ///
  /// In ru, this message translates to:
  /// **'Копия хранилища на случай блокировки аккаунта'**
  String get dMirrorAccount;

  /// No description provided for @sSaveFromTelegram.
  ///
  /// In ru, this message translates to:
  /// **'Сохранить из Telegram'**
  String get sSaveFromTelegram;

  /// No description provided for @sLogOut.
  ///
  /// In ru, this message translates to:
  /// **'Выйти'**
  String get sLogOut;

  /// No description provided for @sDevicesList.
  ///
  /// In ru, this message translates to:
  /// **'Устройства'**
  String get sDevicesList;

  /// No description provided for @dDevicesList.
  ///
  /// In ru, this message translates to:
  /// **'Когда каждое выходило на связь'**
  String get dDevicesList;

  /// No description provided for @sLostDevice.
  ///
  /// In ru, this message translates to:
  /// **'Потеряно или украдено'**
  String get sLostDevice;

  /// No description provided for @dLostDevice.
  ///
  /// In ru, this message translates to:
  /// **'Отключить устройство от хранилища'**
  String get dLostDevice;

  /// No description provided for @sSendToDevices.
  ///
  /// In ru, this message translates to:
  /// **'«Отправить на телефон / ПК»'**
  String get sSendToDevices;

  /// No description provided for @sConflicts.
  ///
  /// In ru, this message translates to:
  /// **'Конфликты правок'**
  String get sConflicts;

  /// No description provided for @dConflicts.
  ///
  /// In ru, this message translates to:
  /// **'Когда один файл изменён на двух устройствах'**
  String get dConflicts;

  /// No description provided for @sSyncSettings.
  ///
  /// In ru, this message translates to:
  /// **'Синхронизировать настройки'**
  String get sSyncSettings;

  /// No description provided for @dSyncSettings.
  ///
  /// In ru, this message translates to:
  /// **'Тема, язык и настройки профиля на всех устройствах'**
  String get dSyncSettings;

  /// No description provided for @sNotifyBackupProgress.
  ///
  /// In ru, this message translates to:
  /// **'Ход бэкапа'**
  String get sNotifyBackupProgress;

  /// No description provided for @sNotifyDone.
  ///
  /// In ru, this message translates to:
  /// **'Завершение'**
  String get sNotifyDone;

  /// No description provided for @sNotifyErrors.
  ///
  /// In ru, this message translates to:
  /// **'Ошибки'**
  String get sNotifyErrors;

  /// No description provided for @sNotifyShared.
  ///
  /// In ru, this message translates to:
  /// **'Новые общие файлы'**
  String get sNotifyShared;

  /// No description provided for @sQuietHours.
  ///
  /// In ru, this message translates to:
  /// **'Тихие часы'**
  String get sQuietHours;

  /// No description provided for @sQuietFrom.
  ///
  /// In ru, this message translates to:
  /// **'Начало'**
  String get sQuietFrom;

  /// No description provided for @sQuietTo.
  ///
  /// In ru, this message translates to:
  /// **'Конец'**
  String get sQuietTo;

  /// No description provided for @sCloseToTray.
  ///
  /// In ru, this message translates to:
  /// **'Закрывать в трей'**
  String get sCloseToTray;

  /// No description provided for @sAutostart.
  ///
  /// In ru, this message translates to:
  /// **'Автозапуск'**
  String get sAutostart;

  /// No description provided for @sStartMinimized.
  ///
  /// In ru, this message translates to:
  /// **'Запускать свёрнутым'**
  String get sStartMinimized;

  /// No description provided for @sHotkeys.
  ///
  /// In ru, this message translates to:
  /// **'Горячие клавиши'**
  String get sHotkeys;

  /// No description provided for @dHotkeys.
  ///
  /// In ru, this message translates to:
  /// **'Работают при любой раскладке'**
  String get dHotkeys;

  /// No description provided for @sCommandPalette.
  ///
  /// In ru, this message translates to:
  /// **'Командная палитра (Ctrl+K)'**
  String get sCommandPalette;

  /// No description provided for @sWebdav.
  ///
  /// In ru, this message translates to:
  /// **'Локальный WebDAV'**
  String get sWebdav;

  /// No description provided for @dWebdav.
  ///
  /// In ru, this message translates to:
  /// **'Только для этого компьютера (127.0.0.1)'**
  String get dWebdav;

  /// No description provided for @sWebdavPort.
  ///
  /// In ru, this message translates to:
  /// **'Порт WebDAV'**
  String get sWebdavPort;

  /// No description provided for @sWebdavPassword.
  ///
  /// In ru, this message translates to:
  /// **'Пароль WebDAV'**
  String get sWebdavPassword;

  /// No description provided for @sExportAll.
  ///
  /// In ru, this message translates to:
  /// **'Экспорт всего'**
  String get sExportAll;

  /// No description provided for @sExportReminder.
  ///
  /// In ru, this message translates to:
  /// **'Напоминание об экспорте'**
  String get sExportReminder;

  /// No description provided for @sIntegrityEvery.
  ///
  /// In ru, this message translates to:
  /// **'Проверка целостности'**
  String get sIntegrityEvery;

  /// No description provided for @dIntegrityEvery.
  ///
  /// In ru, this message translates to:
  /// **'Выборочная, в окне обслуживания (зарядка и Wi-Fi)'**
  String get dIntegrityEvery;

  /// No description provided for @sIntegritySample.
  ///
  /// In ru, this message translates to:
  /// **'Объём проверки'**
  String get sIntegritySample;

  /// No description provided for @sRecoveryKeyReminder.
  ///
  /// In ru, this message translates to:
  /// **'Напоминание о ключе восстановления'**
  String get sRecoveryKeyReminder;

  /// No description provided for @sRebuildIndex.
  ///
  /// In ru, this message translates to:
  /// **'Восстановить индекс'**
  String get sRebuildIndex;

  /// No description provided for @sCompactYearly.
  ///
  /// In ru, this message translates to:
  /// **'Сжимать историю раз в год'**
  String get sCompactYearly;

  /// No description provided for @dCompactYearly.
  ///
  /// In ru, this message translates to:
  /// **'Автоматически, когда все устройства дочитали'**
  String get dCompactYearly;

  /// No description provided for @sCompactNow.
  ///
  /// In ru, this message translates to:
  /// **'Сжать историю сейчас'**
  String get sCompactNow;

  /// No description provided for @sDiskMirror.
  ///
  /// In ru, this message translates to:
  /// **'Зеркало на диске или NAS'**
  String get sDiskMirror;

  /// No description provided for @dDiskMirror.
  ///
  /// In ru, this message translates to:
  /// **'Зашифрованная копия хранилища в папке'**
  String get dDiskMirror;

  /// No description provided for @sImportTakeout.
  ///
  /// In ru, this message translates to:
  /// **'Импорт из Google Takeout'**
  String get sImportTakeout;

  /// No description provided for @sImportFolder.
  ///
  /// In ru, this message translates to:
  /// **'Импорт папки'**
  String get sImportFolder;

  /// No description provided for @sActionLog.
  ///
  /// In ru, this message translates to:
  /// **'Журнал действий'**
  String get sActionLog;

  /// No description provided for @sStatistics.
  ///
  /// In ru, this message translates to:
  /// **'Статистика'**
  String get sStatistics;

  /// No description provided for @sSettingsExport.
  ///
  /// In ru, this message translates to:
  /// **'Экспорт настроек'**
  String get sSettingsExport;

  /// No description provided for @sSettingsImport.
  ///
  /// In ru, this message translates to:
  /// **'Импорт настроек'**
  String get sSettingsImport;

  /// No description provided for @sSettingsReset.
  ///
  /// In ru, this message translates to:
  /// **'Сбросить настройки'**
  String get sSettingsReset;

  /// No description provided for @dSettingsReset.
  ///
  /// In ru, this message translates to:
  /// **'Вернуть значения по умолчанию'**
  String get dSettingsReset;

  /// No description provided for @sAlwaysOnline.
  ///
  /// In ru, this message translates to:
  /// **'Всегда на связи'**
  String get sAlwaysOnline;

  /// No description provided for @dAlwaysOnline.
  ///
  /// In ru, this message translates to:
  /// **'Мгновенная синхронизация ценой батареи'**
  String get dAlwaysOnline;

  /// No description provided for @sBgSyncInterval.
  ///
  /// In ru, this message translates to:
  /// **'Интервал фоновой синхронизации'**
  String get sBgSyncInterval;

  /// No description provided for @dBgSyncInterval.
  ///
  /// In ru, this message translates to:
  /// **'Без «Всегда на связи» Mnemos просыпается только так'**
  String get dBgSyncInterval;

  /// No description provided for @sRoamingPause.
  ///
  /// In ru, this message translates to:
  /// **'Пауза в роуминге'**
  String get sRoamingPause;

  /// No description provided for @sHeavyOnChargerWifi.
  ///
  /// In ru, this message translates to:
  /// **'Тяжёлое обслуживание только на зарядке и по Wi-Fi'**
  String get sHeavyOnChargerWifi;

  /// No description provided for @dHeavyOnChargerWifi.
  ///
  /// In ru, this message translates to:
  /// **'Выключать не рекомендуется'**
  String get dHeavyOnChargerWifi;

  /// No description provided for @sCostWarnings.
  ///
  /// In ru, this message translates to:
  /// **'Предупреждать о расходе батареи и трафика'**
  String get sCostWarnings;

  /// No description provided for @sResetDontAsk.
  ///
  /// In ru, this message translates to:
  /// **'Сбросить «больше не спрашивать»'**
  String get sResetDontAsk;

  /// No description provided for @askAgainDone.
  ///
  /// In ru, this message translates to:
  /// **'Mnemos снова будет предупреждать'**
  String get askAgainDone;

  /// No description provided for @cwDontAsk.
  ///
  /// In ru, this message translates to:
  /// **'Больше не спрашивать'**
  String get cwDontAsk;

  /// No description provided for @cwAlwaysTitle.
  ///
  /// In ru, this message translates to:
  /// **'Включить «Всегда на связи»?'**
  String get cwAlwaysTitle;

  /// No description provided for @cwAlwaysBody.
  ///
  /// In ru, this message translates to:
  /// **'Изменения с других устройств будут приходить сразу, даже когда Mnemos свёрнут.'**
  String get cwAlwaysBody;

  /// No description provided for @cwAlwaysBattery.
  ///
  /// In ru, this message translates to:
  /// **'Расходует батарею'**
  String get cwAlwaysBattery;

  /// No description provided for @cwAlwaysTraffic.
  ///
  /// In ru, this message translates to:
  /// **'Расходует трафик, в том числе мобильный'**
  String get cwAlwaysTraffic;

  /// No description provided for @cwAlwaysNotification.
  ///
  /// In ru, this message translates to:
  /// **'Постоянное уведомление в шторке. Смахнёте Mnemos из недавних — связь прервётся'**
  String get cwAlwaysNotification;

  /// No description provided for @cwTurnOn.
  ///
  /// In ru, this message translates to:
  /// **'Включить'**
  String get cwTurnOn;

  /// No description provided for @alwaysOnlineNotification.
  ///
  /// In ru, this message translates to:
  /// **'Изменения приходят сразу'**
  String get alwaysOnlineNotification;

  /// No description provided for @sDiagLogSize.
  ///
  /// In ru, this message translates to:
  /// **'Размер журнала ошибок'**
  String get sDiagLogSize;

  /// No description provided for @sReportBug.
  ///
  /// In ru, this message translates to:
  /// **'Сообщить об ошибке'**
  String get sReportBug;

  /// No description provided for @dReportBug.
  ///
  /// In ru, this message translates to:
  /// **'Вы увидите всё содержимое отчёта; Mnemos ничего не отправляет сам'**
  String get dReportBug;

  /// No description provided for @sOfferReportAfterCrash.
  ///
  /// In ru, this message translates to:
  /// **'Предлагать отчёт после сбоя'**
  String get sOfferReportAfterCrash;

  /// No description provided for @reportNote.
  ///
  /// In ru, this message translates to:
  /// **'Mnemos ничего не отправляет сам. Сохраните отчёт или скопируйте его и приложите к сообщению об ошибке на GitHub.'**
  String get reportNote;

  /// No description provided for @reportOpenIssues.
  ///
  /// In ru, this message translates to:
  /// **'Открыть страницу ошибок на GitHub'**
  String get reportOpenIssues;

  /// No description provided for @reportIssuesFailed.
  ///
  /// In ru, this message translates to:
  /// **'Не удалось открыть страницу — ссылка скопирована'**
  String get reportIssuesFailed;

  /// No description provided for @reportSteps.
  ///
  /// In ru, this message translates to:
  /// **'Что вы делали перед ошибкой'**
  String get reportSteps;

  /// No description provided for @reportStepsHelp.
  ///
  /// In ru, this message translates to:
  /// **'Этот текст попадёт в отчёт как есть'**
  String get reportStepsHelp;

  /// No description provided for @reportContent.
  ///
  /// In ru, this message translates to:
  /// **'Содержимое отчёта'**
  String get reportContent;

  /// No description provided for @reportContentNote.
  ///
  /// In ru, this message translates to:
  /// **'Ниже — всё, что попадёт в файл.'**
  String get reportContentNote;

  /// No description provided for @reportSave.
  ///
  /// In ru, this message translates to:
  /// **'Сохранить файл'**
  String get reportSave;

  /// No description provided for @reportCopy.
  ///
  /// In ru, this message translates to:
  /// **'Скопировать текст'**
  String get reportCopy;

  /// No description provided for @reportSaved.
  ///
  /// In ru, this message translates to:
  /// **'Отчёт сохранён'**
  String get reportSaved;

  /// No description provided for @reportNotSaved.
  ///
  /// In ru, this message translates to:
  /// **'Не удалось сохранить отчёт'**
  String get reportNotSaved;

  /// No description provided for @reportCopied.
  ///
  /// In ru, this message translates to:
  /// **'Отчёт скопирован'**
  String get reportCopied;

  /// No description provided for @bannersNext.
  ///
  /// In ru, this message translates to:
  /// **'Следующее сообщение'**
  String get bannersNext;

  /// No description provided for @crashOfferText.
  ///
  /// In ru, this message translates to:
  /// **'В прошлый раз в Mnemos произошла ошибка. Посмотреть отчёт?'**
  String get crashOfferText;

  /// No description provided for @crashOfferView.
  ///
  /// In ru, this message translates to:
  /// **'Посмотреть отчёт'**
  String get crashOfferView;

  /// No description provided for @crashOfferLater.
  ///
  /// In ru, this message translates to:
  /// **'Не сейчас'**
  String get crashOfferLater;

  /// No description provided for @sCheckUpdates.
  ///
  /// In ru, this message translates to:
  /// **'Проверять обновления'**
  String get sCheckUpdates;

  /// No description provided for @dCheckUpdates.
  ///
  /// In ru, this message translates to:
  /// **'Запрос к GitHub раскрывает ваш IP-адрес GitHub'**
  String get dCheckUpdates;

  /// No description provided for @sUpdateChannel.
  ///
  /// In ru, this message translates to:
  /// **'Канал обновлений'**
  String get sUpdateChannel;

  /// No description provided for @sCheckUpdatesNow.
  ///
  /// In ru, this message translates to:
  /// **'Проверить сейчас'**
  String get sCheckUpdatesNow;

  /// No description provided for @settingsSearch.
  ///
  /// In ru, this message translates to:
  /// **'Поиск по настройкам'**
  String get settingsSearch;

  /// No description provided for @settingsNothingFound.
  ///
  /// In ru, this message translates to:
  /// **'Ничего не найдено'**
  String get settingsNothingFound;

  /// No description provided for @settingsSoon.
  ///
  /// In ru, this message translates to:
  /// **'скоро'**
  String get settingsSoon;

  /// No description provided for @settingsChangeFailed.
  ///
  /// In ru, this message translates to:
  /// **'Не удалось изменить настройку'**
  String get settingsChangeFailed;

  /// No description provided for @settingsSaveFailed.
  ///
  /// In ru, this message translates to:
  /// **'Не удалось сохранить настройки на устройстве. Изменения действуют до перезапуска, следующее изменение попробует сохранить их снова.'**
  String get settingsSaveFailed;

  /// No description provided for @settingsNeedsStorage.
  ///
  /// In ru, this message translates to:
  /// **'Станет доступно после подключения хранилища'**
  String get settingsNeedsStorage;

  /// No description provided for @settingsSynced.
  ///
  /// In ru, this message translates to:
  /// **'Синхронизируется'**
  String get settingsSynced;

  /// No description provided for @settingsDependsOn.
  ///
  /// In ru, this message translates to:
  /// **'Зависит от «{name}»'**
  String settingsDependsOn(String name);

  /// No description provided for @settingsFoldersNone.
  ///
  /// In ru, this message translates to:
  /// **'Не выбрано'**
  String get settingsFoldersNone;

  /// No description provided for @settingsFoldersCount.
  ///
  /// In ru, this message translates to:
  /// **'Выбрано: {count}'**
  String settingsFoldersCount(int count);

  /// No description provided for @settingsExportTitle.
  ///
  /// In ru, this message translates to:
  /// **'Экспорт настроек'**
  String get settingsExportTitle;

  /// No description provided for @settingsExportCopy.
  ///
  /// In ru, this message translates to:
  /// **'Скопировать'**
  String get settingsExportCopy;

  /// No description provided for @settingsExportSave.
  ///
  /// In ru, this message translates to:
  /// **'Сохранить файл'**
  String get settingsExportSave;

  /// No description provided for @settingsExportCopied.
  ///
  /// In ru, this message translates to:
  /// **'Скопировано'**
  String get settingsExportCopied;

  /// No description provided for @settingsExportSaved.
  ///
  /// In ru, this message translates to:
  /// **'Файл сохранён'**
  String get settingsExportSaved;

  /// No description provided for @settingsExportNotSaved.
  ///
  /// In ru, this message translates to:
  /// **'Не удалось сохранить файл. Выберите другое место или скопируйте текст'**
  String get settingsExportNotSaved;

  /// No description provided for @settingsImportTitle.
  ///
  /// In ru, this message translates to:
  /// **'Импорт настроек'**
  String get settingsImportTitle;

  /// No description provided for @settingsImportPaste.
  ///
  /// In ru, this message translates to:
  /// **'Вставьте JSON или откройте файл'**
  String get settingsImportPaste;

  /// No description provided for @settingsImportOpen.
  ///
  /// In ru, this message translates to:
  /// **'Открыть файл'**
  String get settingsImportOpen;

  /// No description provided for @settingsImportApply.
  ///
  /// In ru, this message translates to:
  /// **'Импортировать'**
  String get settingsImportApply;

  /// No description provided for @settingsImportDone.
  ///
  /// In ru, this message translates to:
  /// **'Применено: {applied}. Пропущено: {skipped}'**
  String settingsImportDone(int applied, int skipped);

  /// No description provided for @settingsImportBad.
  ///
  /// In ru, this message translates to:
  /// **'Это не файл настроек Mnemos'**
  String get settingsImportBad;

  /// No description provided for @settingsResetTitle.
  ///
  /// In ru, this message translates to:
  /// **'Сбросить все настройки?'**
  String get settingsResetTitle;

  /// No description provided for @settingsResetBody.
  ///
  /// In ru, this message translates to:
  /// **'Настройки этого устройства вернутся к значениям по умолчанию. Синхронизируемые настройки изменятся и на других устройствах.'**
  String get settingsResetBody;

  /// No description provided for @settingsResetDone.
  ///
  /// In ru, this message translates to:
  /// **'Настройки сброшены'**
  String get settingsResetDone;

  /// No description provided for @settingsReset.
  ///
  /// In ru, this message translates to:
  /// **'Сбросить'**
  String get settingsReset;

  /// No description provided for @cancel.
  ///
  /// In ru, this message translates to:
  /// **'Отмена'**
  String get cancel;

  /// No description provided for @close.
  ///
  /// In ru, this message translates to:
  /// **'Закрыть'**
  String get close;

  /// No description provided for @soonMessage.
  ///
  /// In ru, this message translates to:
  /// **'Появится в следующих версиях'**
  String get soonMessage;

  /// No description provided for @themePickerTitle.
  ///
  /// In ru, this message translates to:
  /// **'Цветовая тема'**
  String get themePickerTitle;

  /// No description provided for @themeSelected.
  ///
  /// In ru, this message translates to:
  /// **'Выбрана'**
  String get themeSelected;

  /// No description provided for @previewFolder.
  ///
  /// In ru, this message translates to:
  /// **'Папка'**
  String get previewFolder;

  /// No description provided for @previewFile.
  ///
  /// In ru, this message translates to:
  /// **'Документ.pdf'**
  String get previewFile;

  /// No description provided for @hotkeysTitle.
  ///
  /// In ru, this message translates to:
  /// **'Горячие клавиши'**
  String get hotkeysTitle;

  /// No description provided for @hotkeysNote.
  ///
  /// In ru, this message translates to:
  /// **'Сочетания работают при любой раскладке клавиатуры. Изменить их можно будет в следующих версиях.'**
  String get hotkeysNote;

  /// No description provided for @hkGoPhotos.
  ///
  /// In ru, this message translates to:
  /// **'Перейти в «Фото»'**
  String get hkGoPhotos;

  /// No description provided for @hkGoFiles.
  ///
  /// In ru, this message translates to:
  /// **'Перейти в «Файлы»'**
  String get hkGoFiles;

  /// No description provided for @hkGoTransfers.
  ///
  /// In ru, this message translates to:
  /// **'Перейти в «Загрузки»'**
  String get hkGoTransfers;

  /// No description provided for @hkGoShared.
  ///
  /// In ru, this message translates to:
  /// **'Перейти в «Общие»'**
  String get hkGoShared;

  /// No description provided for @hkSettings.
  ///
  /// In ru, this message translates to:
  /// **'Открыть настройки'**
  String get hkSettings;

  /// No description provided for @hkSearch.
  ///
  /// In ru, this message translates to:
  /// **'Поиск'**
  String get hkSearch;

  /// No description provided for @hkCopy.
  ///
  /// In ru, this message translates to:
  /// **'Копировать'**
  String get hkCopy;

  /// No description provided for @hkCut.
  ///
  /// In ru, this message translates to:
  /// **'Вырезать'**
  String get hkCut;

  /// No description provided for @hkPaste.
  ///
  /// In ru, this message translates to:
  /// **'Вставить'**
  String get hkPaste;

  /// No description provided for @hkSelectAll.
  ///
  /// In ru, this message translates to:
  /// **'Выделить всё'**
  String get hkSelectAll;

  /// No description provided for @hkUndo.
  ///
  /// In ru, this message translates to:
  /// **'Отменить'**
  String get hkUndo;

  /// No description provided for @hkRedo.
  ///
  /// In ru, this message translates to:
  /// **'Повторить'**
  String get hkRedo;

  /// No description provided for @aboutVersion.
  ///
  /// In ru, this message translates to:
  /// **'Версия'**
  String get aboutVersion;

  /// No description provided for @aboutTagline.
  ///
  /// In ru, this message translates to:
  /// **'Зашифрованные файлы и фото в вашем канале Telegram'**
  String get aboutTagline;

  /// No description provided for @aboutTelegramApi.
  ///
  /// In ru, this message translates to:
  /// **'Mnemos использует Telegram API'**
  String get aboutTelegramApi;

  /// No description provided for @aboutNotOfficial.
  ///
  /// In ru, this message translates to:
  /// **'Неофициальное приложение, не связанное с Telegram'**
  String get aboutNotOfficial;

  /// No description provided for @aboutComponents.
  ///
  /// In ru, this message translates to:
  /// **'Компоненты'**
  String get aboutComponents;

  /// No description provided for @aboutLicenses.
  ///
  /// In ru, this message translates to:
  /// **'Лицензии'**
  String get aboutLicenses;

  /// No description provided for @aboutLicense.
  ///
  /// In ru, this message translates to:
  /// **'Лицензия Mnemos: GPL-3.0'**
  String get aboutLicense;

  /// No description provided for @licensesMnemos.
  ///
  /// In ru, this message translates to:
  /// **'Свободная программа: её можно запускать, изучать, менять и распространять на условиях GNU GPL версии 3'**
  String get licensesMnemos;

  /// No description provided for @licensesNative.
  ///
  /// In ru, this message translates to:
  /// **'Встроенные библиотеки'**
  String get licensesNative;

  /// No description provided for @licensesData.
  ///
  /// In ru, this message translates to:
  /// **'Данные и шрифты'**
  String get licensesData;

  /// No description provided for @licensesPackages.
  ///
  /// In ru, this message translates to:
  /// **'Пакеты Dart и Flutter'**
  String get licensesPackages;

  /// No description provided for @licensesCount.
  ///
  /// In ru, this message translates to:
  /// **'{count, plural, one{{count} текст лицензии} few{{count} текста лицензии} other{{count} текстов лицензии}}'**
  String licensesCount(int count);

  /// No description provided for @licensesLoading.
  ///
  /// In ru, this message translates to:
  /// **'Загрузка лицензий…'**
  String get licensesLoading;

  /// No description provided for @licensesError.
  ///
  /// In ru, this message translates to:
  /// **'Не удалось прочитать лицензии'**
  String get licensesError;

  /// No description provided for @aboutTapsLeft.
  ///
  /// In ru, this message translates to:
  /// **'Ещё {count}…'**
  String aboutTapsLeft(int count);

  /// No description provided for @componentsChecking.
  ///
  /// In ru, this message translates to:
  /// **'Проверка…'**
  String get componentsChecking;

  /// No description provided for @componentsNotFound.
  ///
  /// In ru, this message translates to:
  /// **'не найден'**
  String get componentsNotFound;

  /// No description provided for @componentsOk.
  ///
  /// In ru, this message translates to:
  /// **'ок'**
  String get componentsOk;

  /// No description provided for @componentsError.
  ///
  /// In ru, this message translates to:
  /// **'ошибка'**
  String get componentsError;

  /// No description provided for @componentsCrypto.
  ///
  /// In ru, this message translates to:
  /// **'Шифрование'**
  String get componentsCrypto;

  /// No description provided for @componentsTdlibClient.
  ///
  /// In ru, this message translates to:
  /// **'Клиент TDLib'**
  String get componentsTdlibClient;

  /// No description provided for @sRestrictionRecheck.
  ///
  /// In ru, this message translates to:
  /// **'Перепроверка ограничений аккаунта'**
  String get sRestrictionRecheck;

  /// No description provided for @dRestrictionRecheck.
  ///
  /// In ru, this message translates to:
  /// **'Если Telegram ограничил аккаунт, Mnemos проверяет, снято ли ограничение, не чаще этого и только когда и так на связи'**
  String get dRestrictionRecheck;

  /// No description provided for @accSpamTitle.
  ///
  /// In ru, this message translates to:
  /// **'Telegram ограничил аккаунт'**
  String get accSpamTitle;

  /// No description provided for @accSpamWhat.
  ///
  /// In ru, this message translates to:
  /// **'Telegram посчитал аккаунт подозрительным и запретил ему публиковать. Новые файлы и изменения ждут на этом устройстве и не потеряются.'**
  String get accSpamWhat;

  /// No description provided for @accFrozenTitle.
  ///
  /// In ru, this message translates to:
  /// **'Telegram заморозил аккаунт'**
  String get accFrozenTitle;

  /// No description provided for @accFrozenWhat.
  ///
  /// In ru, this message translates to:
  /// **'В замороженном аккаунте можно только смотреть. Новые файлы и изменения ждут на этом устройстве и не потеряются.'**
  String get accFrozenWhat;

  /// No description provided for @accGoneTitle.
  ///
  /// In ru, this message translates to:
  /// **'Аккаунт Telegram недоступен'**
  String get accGoneTitle;

  /// No description provided for @accGoneWhat.
  ///
  /// In ru, this message translates to:
  /// **'Telegram заблокировал или удалил аккаунт. Хранилище в нём больше не открыть.'**
  String get accGoneWhat;

  /// No description provided for @accSessionTitle.
  ///
  /// In ru, this message translates to:
  /// **'Сеанс Telegram завершён'**
  String get accSessionTitle;

  /// No description provided for @accSessionWhat.
  ///
  /// In ru, this message translates to:
  /// **'Сеанс Mnemos в Telegram закрыт — например, его завершили на другом устройстве.'**
  String get accSessionWhat;

  /// No description provided for @accWorksLabel.
  ///
  /// In ru, this message translates to:
  /// **'Что работает'**
  String get accWorksLabel;

  /// No description provided for @accSpamWorks.
  ///
  /// In ru, this message translates to:
  /// **'Просмотр и скачивание. Раз в {hours} Mnemos осторожно проверяет, снято ли ограничение, и сам отправит всё, что ждёт.'**
  String accSpamWorks(String hours);

  /// No description provided for @accFrozenWorks.
  ///
  /// In ru, this message translates to:
  /// **'Просмотр и скачивание, пока Telegram их разрешает. Когда заморозку снимут, Mnemos сам отправит всё, что ждёт.'**
  String get accFrozenWorks;

  /// No description provided for @accGoneWorks.
  ///
  /// In ru, this message translates to:
  /// **'Файлы, уже сохранённые на устройстве, остаются на месте.'**
  String get accGoneWorks;

  /// No description provided for @accSessionWorks.
  ///
  /// In ru, this message translates to:
  /// **'Данные на устройстве и в канале не пострадали.'**
  String get accSessionWorks;

  /// No description provided for @accTodoLabel.
  ///
  /// In ru, this message translates to:
  /// **'Что делать'**
  String get accTodoLabel;

  /// No description provided for @accSpamTodo.
  ///
  /// In ru, this message translates to:
  /// **'Узнайте статус у официального бота @SpamBot в Telegram. Если ограничение ошибочное, подайте там апелляцию. Часто оно снимается само через несколько дней. Не создавайте новые аккаунты и не повторяйте действия — это продлевает ограничение.'**
  String get accSpamTodo;

  /// No description provided for @accFrozenTodo.
  ///
  /// In ru, this message translates to:
  /// **'Подайте апелляцию в Telegram — по ссылке ниже или через бота @SpamBot. Без апелляции Telegram может удалить аккаунт: сохраните важное на диск (экспорт или зеркало на диске).'**
  String get accFrozenTodo;

  /// No description provided for @accGoneTodo.
  ///
  /// In ru, this message translates to:
  /// **'Восстановите хранилище из зеркала, если оно настроено. Причину можно узнать в поддержке Telegram.'**
  String get accGoneTodo;

  /// No description provided for @accSessionTodo.
  ///
  /// In ru, this message translates to:
  /// **'Войдите в Telegram заново. Хранилище откроется с того же места.'**
  String get accSessionTodo;

  /// No description provided for @accCopyAppeal.
  ///
  /// In ru, this message translates to:
  /// **'Скопировать ссылку на апелляцию'**
  String get accCopyAppeal;

  /// No description provided for @accCopySpamBot.
  ///
  /// In ru, this message translates to:
  /// **'Скопировать ссылку на @SpamBot'**
  String get accCopySpamBot;

  /// No description provided for @accCopied.
  ///
  /// In ru, this message translates to:
  /// **'Ссылка скопирована'**
  String get accCopied;

  /// No description provided for @accDetails.
  ///
  /// In ru, this message translates to:
  /// **'Подробнее'**
  String get accDetails;

  /// No description provided for @accLoginAgain.
  ///
  /// In ru, this message translates to:
  /// **'Войти снова'**
  String get accLoginAgain;

  /// No description provided for @accOtherAccount.
  ///
  /// In ru, this message translates to:
  /// **'Это другой аккаунт Telegram.'**
  String get accOtherAccount;

  /// No description provided for @sMouseBackForward.
  ///
  /// In ru, this message translates to:
  /// **'Боковые кнопки мыши «назад» и «вперёд»'**
  String get sMouseBackForward;

  /// No description provided for @dMouseBackForward.
  ///
  /// In ru, this message translates to:
  /// **'Переходят назад и вперёд по истории, как в браузере'**
  String get dMouseBackForward;

  /// No description provided for @sRotateScreen.
  ///
  /// In ru, this message translates to:
  /// **'Поворот экрана'**
  String get sRotateScreen;

  /// No description provided for @dRotateScreen.
  ///
  /// In ru, this message translates to:
  /// **'Поворачивать интерфейс вместе с телефоном'**
  String get dRotateScreen;

  /// No description provided for @accOpenSpamBot.
  ///
  /// In ru, this message translates to:
  /// **'Открыть @SpamBot'**
  String get accOpenSpamBot;

  /// No description provided for @accOpenAppeal.
  ///
  /// In ru, this message translates to:
  /// **'Подать апелляцию'**
  String get accOpenAppeal;

  /// No description provided for @accOpenFailed.
  ///
  /// In ru, this message translates to:
  /// **'Не удалось открыть ссылку — она скопирована'**
  String get accOpenFailed;

  /// No description provided for @accBannerOfProfile.
  ///
  /// In ru, this message translates to:
  /// **'{profile}: {title}'**
  String accBannerOfProfile(String profile, String title);

  /// No description provided for @frNoTelegram.
  ///
  /// In ru, this message translates to:
  /// **'В этой сборке нет ключей Telegram, вход невозможен.'**
  String get frNoTelegram;

  /// No description provided for @frWelcomeTitle.
  ///
  /// In ru, this message translates to:
  /// **'Добро пожаловать в Mnemos'**
  String get frWelcomeTitle;

  /// No description provided for @frWelcomeText.
  ///
  /// In ru, this message translates to:
  /// **'Mnemos хранит ваши файлы и фото в приватном канале вашего аккаунта Telegram, зашифрованными. Ключ есть только у вас.'**
  String get frWelcomeText;

  /// No description provided for @frStart.
  ///
  /// In ru, this message translates to:
  /// **'Начать'**
  String get frStart;

  /// No description provided for @frNext.
  ///
  /// In ru, this message translates to:
  /// **'Далее'**
  String get frNext;

  /// No description provided for @frBack.
  ///
  /// In ru, this message translates to:
  /// **'Назад'**
  String get frBack;

  /// No description provided for @frCancel.
  ///
  /// In ru, this message translates to:
  /// **'Прервать'**
  String get frCancel;

  /// No description provided for @frCancelTitle.
  ///
  /// In ru, this message translates to:
  /// **'Прервать настройку?'**
  String get frCancelTitle;

  /// No description provided for @frCancelText.
  ///
  /// In ru, this message translates to:
  /// **'Mnemos выйдет из аккаунта на этом устройстве, всё начатое будет удалено.'**
  String get frCancelText;

  /// No description provided for @frStay.
  ///
  /// In ru, this message translates to:
  /// **'Остаться'**
  String get frStay;

  /// No description provided for @frPhoneTitle.
  ///
  /// In ru, this message translates to:
  /// **'Вход в Telegram'**
  String get frPhoneTitle;

  /// No description provided for @frPhoneText.
  ///
  /// In ru, this message translates to:
  /// **'Введите номер телефона аккаунта Telegram в международном формате. Код придёт в Telegram или по SMS.'**
  String get frPhoneText;

  /// No description provided for @frPhone.
  ///
  /// In ru, this message translates to:
  /// **'Номер телефона'**
  String get frPhone;

  /// No description provided for @frCodeTitle.
  ///
  /// In ru, this message translates to:
  /// **'Код подтверждения'**
  String get frCodeTitle;

  /// No description provided for @frCodeInTelegram.
  ///
  /// In ru, this message translates to:
  /// **'Код отправлен в Telegram на другом вашем устройстве.'**
  String get frCodeInTelegram;

  /// No description provided for @frCodeBySms.
  ///
  /// In ru, this message translates to:
  /// **'Код отправлен по SMS.'**
  String get frCodeBySms;

  /// No description provided for @frCodeByCall.
  ///
  /// In ru, this message translates to:
  /// **'Код продиктуют в звонке.'**
  String get frCodeByCall;

  /// No description provided for @frCodeOther.
  ///
  /// In ru, this message translates to:
  /// **'Код отправлен.'**
  String get frCodeOther;

  /// No description provided for @frCode.
  ///
  /// In ru, this message translates to:
  /// **'Код'**
  String get frCode;

  /// No description provided for @frResend.
  ///
  /// In ru, this message translates to:
  /// **'Отправить код другим способом'**
  String get frResend;

  /// No description provided for @frTwoFaTitle.
  ///
  /// In ru, this message translates to:
  /// **'Облачный пароль'**
  String get frTwoFaTitle;

  /// No description provided for @frTwoFaText.
  ///
  /// In ru, this message translates to:
  /// **'У аккаунта включена двухэтапная проверка. Введите облачный пароль Telegram (это не пароль Mnemos).'**
  String get frTwoFaText;

  /// No description provided for @frTwoFa.
  ///
  /// In ru, this message translates to:
  /// **'Облачный пароль'**
  String get frTwoFa;

  /// No description provided for @frHint.
  ///
  /// In ru, this message translates to:
  /// **'Подсказка: {hint}'**
  String frHint(String hint);

  /// No description provided for @frQrTitle.
  ///
  /// In ru, this message translates to:
  /// **'Вход по QR-коду'**
  String get frQrTitle;

  /// No description provided for @frQrLabel.
  ///
  /// In ru, this message translates to:
  /// **'QR-код для входа в Telegram'**
  String get frQrLabel;

  /// No description provided for @frNoAccountTitle.
  ///
  /// In ru, this message translates to:
  /// **'Аккаунта нет'**
  String get frNoAccountTitle;

  /// No description provided for @frNoAccountText.
  ///
  /// In ru, this message translates to:
  /// **'С этим номером нет аккаунта Telegram. Зарегистрируйтесь в официальном приложении Telegram и вернитесь.'**
  String get frNoAccountText;

  /// No description provided for @frOfficialTitle.
  ///
  /// In ru, this message translates to:
  /// **'Нужно официальное приложение'**
  String get frOfficialTitle;

  /// No description provided for @frOfficialText.
  ///
  /// In ru, this message translates to:
  /// **'Telegram просит подтвердить почту. Сделайте это в официальном приложении Telegram и начните вход снова.'**
  String get frOfficialText;

  /// No description provided for @frCheckFailedTitle.
  ///
  /// In ru, this message translates to:
  /// **'Нет связи с Telegram'**
  String get frCheckFailedTitle;

  /// No description provided for @frRetry.
  ///
  /// In ru, this message translates to:
  /// **'Повторить'**
  String get frRetry;

  /// No description provided for @frRefusedTitle.
  ///
  /// In ru, this message translates to:
  /// **'Этот аккаунт нельзя использовать'**
  String get frRefusedTitle;

  /// No description provided for @frRefusedText.
  ///
  /// In ru, this message translates to:
  /// **'Эта сборка не работает с этим аккаунтом. Сеанс на устройстве удалён.'**
  String get frRefusedText;

  /// No description provided for @frBadPhone.
  ///
  /// In ru, this message translates to:
  /// **'Неверный номер.'**
  String get frBadPhone;

  /// No description provided for @frBadCode.
  ///
  /// In ru, this message translates to:
  /// **'Неверный код.'**
  String get frBadCode;

  /// No description provided for @frCodeExpired.
  ///
  /// In ru, this message translates to:
  /// **'Код устарел, запросите новый.'**
  String get frCodeExpired;

  /// No description provided for @frPhoneBanned.
  ///
  /// In ru, this message translates to:
  /// **'Этот номер заблокирован в Telegram.'**
  String get frPhoneBanned;

  /// No description provided for @frNetwork.
  ///
  /// In ru, this message translates to:
  /// **'Нет связи с Telegram. Проверьте сеть и повторите.'**
  String get frNetwork;

  /// No description provided for @frOther.
  ///
  /// In ru, this message translates to:
  /// **'Что-то пошло не так. Повторите позже.'**
  String get frOther;

  /// No description provided for @frSecurityTitle.
  ///
  /// In ru, this message translates to:
  /// **'Безопасность аккаунта'**
  String get frSecurityTitle;

  /// No description provided for @frTtlText.
  ///
  /// In ru, this message translates to:
  /// **'Telegram удалит аккаунт, если в него не заходить {days} дн. Вместе с аккаунтом исчезнет и хранилище.'**
  String frTtlText(int days);

  /// No description provided for @frTtlLengthen.
  ///
  /// In ru, this message translates to:
  /// **'Увеличить срок до максимума'**
  String get frTtlLengthen;

  /// No description provided for @frTwoFaOn.
  ///
  /// In ru, this message translates to:
  /// **'Облачный пароль включён: аккаунт защищён от входа по одному коду.'**
  String get frTwoFaOn;

  /// No description provided for @frTwoFaOff.
  ///
  /// In ru, this message translates to:
  /// **'Облачный пароль не включён. Советуем включить его в Telegram: Настройки → Конфиденциальность → Облачный пароль.'**
  String get frTwoFaOff;

  /// No description provided for @frStoragesTitle.
  ///
  /// In ru, this message translates to:
  /// **'Хранилище'**
  String get frStoragesTitle;

  /// No description provided for @frStoragesNone.
  ///
  /// In ru, this message translates to:
  /// **'В аккаунте нет хранилищ Mnemos. Создадим новое.'**
  String get frStoragesNone;

  /// No description provided for @frStorageFound.
  ///
  /// In ru, this message translates to:
  /// **'Хранилище Mnemos'**
  String get frStorageFound;

  /// No description provided for @frStorageUnfinished.
  ///
  /// In ru, this message translates to:
  /// **'Недостроенное хранилище: создание прервалось'**
  String get frStorageUnfinished;

  /// No description provided for @frConnect.
  ///
  /// In ru, this message translates to:
  /// **'Подключить'**
  String get frConnect;

  /// No description provided for @frFinish.
  ///
  /// In ru, this message translates to:
  /// **'Достроить'**
  String get frFinish;

  /// No description provided for @frDelete.
  ///
  /// In ru, this message translates to:
  /// **'Удалить'**
  String get frDelete;

  /// No description provided for @frDeleteTitle.
  ///
  /// In ru, this message translates to:
  /// **'Удалить канал?'**
  String get frDeleteTitle;

  /// No description provided for @frDeleteText.
  ///
  /// In ru, this message translates to:
  /// **'Канал «{title}» будет удалён из Telegram. В нём нет файлов, только пояснение Mnemos.'**
  String frDeleteText(String title);

  /// No description provided for @frCreateNew.
  ///
  /// In ru, this message translates to:
  /// **'Создать новое хранилище'**
  String get frCreateNew;

  /// No description provided for @frCannotCreate.
  ///
  /// In ru, this message translates to:
  /// **'Telegram не даёт этому аккаунту создать канал. Создайте пустой приватный канал в официальном приложении Telegram и выберите его ниже.'**
  String get frCannotCreate;

  /// No description provided for @frRestrictedText.
  ///
  /// In ru, this message translates to:
  /// **'Пустые каналы, где вы владелец или администратор:'**
  String get frRestrictedText;

  /// No description provided for @frChannelUnfit.
  ///
  /// In ru, this message translates to:
  /// **'Канал не подходит: выключите автоудаление и запрет пересылки, дайте право публиковать, редактировать и удалять.'**
  String get frChannelUnfit;

  /// No description provided for @frChannelNotEmpty.
  ///
  /// In ru, this message translates to:
  /// **'В канале уже есть сообщения. Нужен пустой канал.'**
  String get frChannelNotEmpty;

  /// No description provided for @frChannelEmpty.
  ///
  /// In ru, this message translates to:
  /// **'Подходит'**
  String get frChannelEmpty;

  /// No description provided for @frNotOwner.
  ///
  /// In ru, this message translates to:
  /// **'Подходит, но владелец — другой аккаунт: он сможет удалить канал.'**
  String get frNotOwner;

  /// No description provided for @frUse.
  ///
  /// In ru, this message translates to:
  /// **'Выбрать'**
  String get frUse;

  /// No description provided for @frRefresh.
  ///
  /// In ru, this message translates to:
  /// **'Обновить список'**
  String get frRefresh;

  /// No description provided for @frPasswordTitle.
  ///
  /// In ru, this message translates to:
  /// **'Пароль хранилища'**
  String get frPasswordTitle;

  /// No description provided for @frPasswordText.
  ///
  /// In ru, this message translates to:
  /// **'Пароль шифрует ключи хранилища. Он нужен на каждом новом устройстве. Не короче {min} символов; длинная фраза из слов надёжнее сложного короткого пароля.'**
  String frPasswordText(int min);

  /// No description provided for @frPassword.
  ///
  /// In ru, this message translates to:
  /// **'Пароль'**
  String get frPassword;

  /// No description provided for @frPasswordAgain.
  ///
  /// In ru, this message translates to:
  /// **'Пароль ещё раз'**
  String get frPasswordAgain;

  /// No description provided for @frPasswordsDiffer.
  ///
  /// In ru, this message translates to:
  /// **'Пароли не совпадают.'**
  String get frPasswordsDiffer;

  /// No description provided for @frShow.
  ///
  /// In ru, this message translates to:
  /// **'Показать'**
  String get frShow;

  /// No description provided for @frHide.
  ///
  /// In ru, this message translates to:
  /// **'Скрыть'**
  String get frHide;

  /// No description provided for @frSuggest.
  ///
  /// In ru, this message translates to:
  /// **'Предложить фразу'**
  String get frSuggest;

  /// No description provided for @frStrength.
  ///
  /// In ru, this message translates to:
  /// **'Надёжность: {level}'**
  String frStrength(String level);

  /// No description provided for @frStrength0.
  ///
  /// In ru, this message translates to:
  /// **'очень низкая'**
  String get frStrength0;

  /// No description provided for @frStrength1.
  ///
  /// In ru, this message translates to:
  /// **'низкая'**
  String get frStrength1;

  /// No description provided for @frStrength2.
  ///
  /// In ru, this message translates to:
  /// **'средняя'**
  String get frStrength2;

  /// No description provided for @frStrength3.
  ///
  /// In ru, this message translates to:
  /// **'хорошая'**
  String get frStrength3;

  /// No description provided for @frStrength4.
  ///
  /// In ru, this message translates to:
  /// **'отличная'**
  String get frStrength4;

  /// No description provided for @frKeyTitle.
  ///
  /// In ru, this message translates to:
  /// **'Ключ восстановления'**
  String get frKeyTitle;

  /// No description provided for @frKeyText.
  ///
  /// In ru, this message translates to:
  /// **'Если забудете пароль, открыть хранилище можно только этими 24 словами. Запишите их на бумаге или сохраните в надёжном месте. После создания хранилища ключ больше не покажется.'**
  String get frKeyText;

  /// No description provided for @frKeyQrLabel.
  ///
  /// In ru, this message translates to:
  /// **'QR-код ключа восстановления'**
  String get frKeyQrLabel;

  /// No description provided for @frKeySave.
  ///
  /// In ru, this message translates to:
  /// **'Сохранить в файл'**
  String get frKeySave;

  /// No description provided for @frKeyCopy.
  ///
  /// In ru, this message translates to:
  /// **'Скопировать'**
  String get frKeyCopy;

  /// No description provided for @frKeyWritten.
  ///
  /// In ru, this message translates to:
  /// **'Ключ записан'**
  String get frKeyWritten;

  /// No description provided for @frKeyFileHeader.
  ///
  /// In ru, this message translates to:
  /// **'Ключ восстановления Mnemos. Храните в тайне.'**
  String get frKeyFileHeader;

  /// No description provided for @frVerifyTitle.
  ///
  /// In ru, this message translates to:
  /// **'Проверка ключа'**
  String get frVerifyTitle;

  /// No description provided for @frVerifyText.
  ///
  /// In ru, this message translates to:
  /// **'Введите два слова из записанного ключа.'**
  String get frVerifyText;

  /// No description provided for @frWordNo.
  ///
  /// In ru, this message translates to:
  /// **'Слово № {n}'**
  String frWordNo(int n);

  /// No description provided for @frWrongWords.
  ///
  /// In ru, this message translates to:
  /// **'Слова не совпадают. Проверьте запись ключа.'**
  String get frWrongWords;

  /// No description provided for @frCreate.
  ///
  /// In ru, this message translates to:
  /// **'Создать хранилище'**
  String get frCreate;

  /// No description provided for @frUnlockTitle.
  ///
  /// In ru, this message translates to:
  /// **'Подключение к хранилищу'**
  String get frUnlockTitle;

  /// No description provided for @frKeyWords.
  ///
  /// In ru, this message translates to:
  /// **'Ключ восстановления'**
  String get frKeyWords;

  /// No description provided for @frKeyWordsHint.
  ///
  /// In ru, this message translates to:
  /// **'24 слова через пробел'**
  String get frKeyWordsHint;

  /// No description provided for @frWrongPassword.
  ///
  /// In ru, this message translates to:
  /// **'Неверный пароль.'**
  String get frWrongPassword;

  /// No description provided for @frWrongRecoveryKey.
  ///
  /// In ru, this message translates to:
  /// **'Слова ключа верные, но это ключ другого хранилища.'**
  String get frWrongRecoveryKey;

  /// No description provided for @frWorking.
  ///
  /// In ru, this message translates to:
  /// **'Готовим хранилище…'**
  String get frWorking;

  /// No description provided for @frBackupTitle.
  ///
  /// In ru, this message translates to:
  /// **'Бэкап фото'**
  String get frBackupTitle;

  /// No description provided for @frBackupText.
  ///
  /// In ru, this message translates to:
  /// **'Сохранять фото и видео с этого устройства в хранилище? Настроить папки и сеть можно будет в настройках.'**
  String get frBackupText;

  /// No description provided for @frMirrorTitle.
  ///
  /// In ru, this message translates to:
  /// **'Зеркало'**
  String get frMirrorTitle;

  /// No description provided for @frMirrorText.
  ///
  /// In ru, this message translates to:
  /// **'Зеркало — вторая копия хранилища на диске или во втором аккаунте Telegram, на случай если аккаунт пропадёт. Настроить зеркало?'**
  String get frMirrorText;

  /// No description provided for @frYes.
  ///
  /// In ru, this message translates to:
  /// **'Да'**
  String get frYes;

  /// No description provided for @frLater.
  ///
  /// In ru, this message translates to:
  /// **'Позже'**
  String get frLater;

  /// No description provided for @sFirstRunBackup.
  ///
  /// In ru, this message translates to:
  /// **'Ответ мастера: бэкап фото'**
  String get sFirstRunBackup;

  /// No description provided for @sFirstRunMirror.
  ///
  /// In ru, this message translates to:
  /// **'Ответ мастера: зеркало'**
  String get sFirstRunMirror;

  /// No description provided for @oFirstRunAsk.
  ///
  /// In ru, this message translates to:
  /// **'не спрашивали'**
  String get oFirstRunAsk;

  /// No description provided for @oFirstRunYes.
  ///
  /// In ru, this message translates to:
  /// **'да'**
  String get oFirstRunYes;

  /// No description provided for @oFirstRunLater.
  ///
  /// In ru, this message translates to:
  /// **'позже'**
  String get oFirstRunLater;

  /// No description provided for @frOpenFailed.
  ///
  /// In ru, this message translates to:
  /// **'Не удалось открыть хранилище на этом устройстве.'**
  String get frOpenFailed;

  /// No description provided for @frSessionLost.
  ///
  /// In ru, this message translates to:
  /// **'Сеанс Telegram на этом устройстве завершён. Нужно войти снова.'**
  String get frSessionLost;

  /// No description provided for @frWelcomeRisks.
  ///
  /// In ru, this message translates to:
  /// **'Mnemos использует Telegram API и входит в ваш аккаунт как ещё одно устройство. Telegram может ограничить или удалить аккаунт, поэтому:\n• лучше завести для Mnemos отдельный аккаунт;\n• Mnemos не должен быть единственной копией важных данных.'**
  String get frWelcomeRisks;

  /// No description provided for @frKeyFileWarning.
  ///
  /// In ru, this message translates to:
  /// **'Если сохраните ключ в файл, перенесите его на флешку или в другое надёжное место и удалите с этого устройства.'**
  String get frKeyFileWarning;

  /// No description provided for @frKeySaveFailed.
  ///
  /// In ru, this message translates to:
  /// **'Не удалось сохранить файл.'**
  String get frKeySaveFailed;

  /// No description provided for @frKeyPrint.
  ///
  /// In ru, this message translates to:
  /// **'Печать или PDF'**
  String get frKeyPrint;

  /// No description provided for @frKeyPrintFailed.
  ///
  /// In ru, this message translates to:
  /// **'Не удалось открыть печать.'**
  String get frKeyPrintFailed;

  /// No description provided for @frKeyPrintWarning.
  ///
  /// In ru, this message translates to:
  /// **'Если сохраните ключ в PDF, перенесите файл на флешку или в другое надёжное место и удалите с телефона.'**
  String get frKeyPrintWarning;

  /// No description provided for @lkTitle.
  ///
  /// In ru, this message translates to:
  /// **'Mnemos заблокирован'**
  String get lkTitle;

  /// No description provided for @lkPin.
  ///
  /// In ru, this message translates to:
  /// **'PIN-код'**
  String get lkPin;

  /// No description provided for @lkPassword.
  ///
  /// In ru, this message translates to:
  /// **'Пароль приложения'**
  String get lkPassword;

  /// No description provided for @lkUnlock.
  ///
  /// In ru, this message translates to:
  /// **'Открыть'**
  String get lkUnlock;

  /// No description provided for @lkWrong.
  ///
  /// In ru, this message translates to:
  /// **'Неверно. Ошибок подряд: {count}'**
  String lkWrong(int count);

  /// No description provided for @lkWait.
  ///
  /// In ru, this message translates to:
  /// **'Слишком много ошибок. Следующая попытка через {time}'**
  String lkWait(String time);

  /// No description provided for @lkWipeWarning.
  ///
  /// In ru, this message translates to:
  /// **'Ещё неверных попыток до стирания данных на этом устройстве: {count}'**
  String lkWipeWarning(int count);

  /// No description provided for @lkWiped.
  ///
  /// In ru, this message translates to:
  /// **'После неверных попыток данные на этом устройстве стёрты. Данные в Telegram целы: войдите заново с паролем хранилища.'**
  String get lkWiped;

  /// No description provided for @lkForgot.
  ///
  /// In ru, this message translates to:
  /// **'Забыли PIN или пароль?'**
  String get lkForgot;

  /// No description provided for @lkForgotTitle.
  ///
  /// In ru, this message translates to:
  /// **'Сброс по паролю хранилища'**
  String get lkForgotTitle;

  /// No description provided for @lkForgotText.
  ///
  /// In ru, this message translates to:
  /// **'Введите пароль хранилища профиля «{name}». Забытый PIN или пароль будет удалён, и вы сразу сможете задать новый.'**
  String lkForgotText(String name);

  /// No description provided for @lkStoragePassword.
  ///
  /// In ru, this message translates to:
  /// **'Пароль хранилища'**
  String get lkStoragePassword;

  /// No description provided for @lkForgotWrong.
  ///
  /// In ru, this message translates to:
  /// **'Пароль хранилища не подошёл.'**
  String get lkForgotWrong;

  /// No description provided for @lkForgotUnavailable.
  ///
  /// In ru, this message translates to:
  /// **'Профиль ещё не открыт: нужна связь с Telegram. Попробуйте чуть позже.'**
  String get lkForgotUnavailable;

  /// No description provided for @lkChecking.
  ///
  /// In ru, this message translates to:
  /// **'Проверяю…'**
  String get lkChecking;

  /// No description provided for @lkReset.
  ///
  /// In ru, this message translates to:
  /// **'Сбросить'**
  String get lkReset;

  /// No description provided for @hkLock.
  ///
  /// In ru, this message translates to:
  /// **'Заблокировать'**
  String get hkLock;

  /// No description provided for @alOff.
  ///
  /// In ru, this message translates to:
  /// **'Замок выключен. Mnemos открывается без PIN-кода.'**
  String get alOff;

  /// No description provided for @alOnPin.
  ///
  /// In ru, this message translates to:
  /// **'Включён: PIN-код'**
  String get alOnPin;

  /// No description provided for @alOnPassword.
  ///
  /// In ru, this message translates to:
  /// **'Включён: пароль приложения'**
  String get alOnPassword;

  /// No description provided for @alSetPin.
  ///
  /// In ru, this message translates to:
  /// **'Задать PIN-код'**
  String get alSetPin;

  /// No description provided for @alSetPassword.
  ///
  /// In ru, this message translates to:
  /// **'Задать пароль приложения'**
  String get alSetPassword;

  /// No description provided for @alChange.
  ///
  /// In ru, this message translates to:
  /// **'Сменить'**
  String get alChange;

  /// No description provided for @alRemove.
  ///
  /// In ru, this message translates to:
  /// **'Выключить замок'**
  String get alRemove;

  /// No description provided for @alLockNow.
  ///
  /// In ru, this message translates to:
  /// **'Заблокировать сейчас'**
  String get alLockNow;

  /// No description provided for @alPinRule.
  ///
  /// In ru, this message translates to:
  /// **'6–12 цифр'**
  String get alPinRule;

  /// No description provided for @alPasswordRule.
  ///
  /// In ru, this message translates to:
  /// **'Не короче 8 символов'**
  String get alPasswordRule;

  /// No description provided for @alRepeat.
  ///
  /// In ru, this message translates to:
  /// **'Ещё раз'**
  String get alRepeat;

  /// No description provided for @alMismatch.
  ///
  /// In ru, this message translates to:
  /// **'Не совпадает'**
  String get alMismatch;

  /// No description provided for @alBackgroundNote.
  ///
  /// In ru, this message translates to:
  /// **'Замок закрывает интерфейс. Ключи остаются в системном хранилище, поэтому фоновый бэкап работает и при заблокированном приложении.'**
  String get alBackgroundNote;

  /// No description provided for @alSaving.
  ///
  /// In ru, this message translates to:
  /// **'Сохраняю…'**
  String get alSaving;

  /// No description provided for @wpTitle.
  ///
  /// In ru, this message translates to:
  /// **'Стирать данные после неверных попыток?'**
  String get wpTitle;

  /// No description provided for @wpBody.
  ///
  /// In ru, this message translates to:
  /// **'После {count} неверных попыток подряд Mnemos выйдет из Telegram и сотрёт на этом устройстве базы, кэш, ключи и сеансы всех профилей.\n\nНа ПК это не защищает от того, кто заранее скопировал папку приложения.'**
  String wpBody(int count);

  /// No description provided for @wpConfirm.
  ///
  /// In ru, this message translates to:
  /// **'Чтобы включить, введите PIN-код или пароль приложения'**
  String get wpConfirm;

  /// No description provided for @wpTurnOn.
  ///
  /// In ru, this message translates to:
  /// **'Включить стирание'**
  String get wpTurnOn;

  /// No description provided for @wpWrong.
  ///
  /// In ru, this message translates to:
  /// **'Неверно.'**
  String get wpWrong;

  /// No description provided for @wpNeedsLock.
  ///
  /// In ru, this message translates to:
  /// **'Сначала включите замок приложения: стирание срабатывает только на неверный PIN-код или пароль.'**
  String get wpNeedsLock;

  /// No description provided for @frProtectTitle.
  ///
  /// In ru, this message translates to:
  /// **'Защитите приложение'**
  String get frProtectTitle;

  /// No description provided for @frProtectText.
  ///
  /// In ru, this message translates to:
  /// **'PIN-код или пароль приложения закрывает Mnemos от того, кто возьмёт ваш разблокированный телефон или ПК. Фоновый бэкап при этом работает. Это можно сделать и позже в настройках.'**
  String get frProtectText;

  /// No description provided for @frProtectSkip.
  ///
  /// In ru, this message translates to:
  /// **'Пропустить'**
  String get frProtectSkip;

  /// No description provided for @lkSeconds.
  ///
  /// In ru, this message translates to:
  /// **'{count} с'**
  String lkSeconds(int count);

  /// No description provided for @lkResetDone.
  ///
  /// In ru, this message translates to:
  /// **'Замок снят: забытый PIN или пароль удалён. Задайте новый, чтобы Mnemos снова был закрыт.'**
  String get lkResetDone;

  /// No description provided for @lkResetLater.
  ///
  /// In ru, this message translates to:
  /// **'Позже, в настройках'**
  String get lkResetLater;

  /// No description provided for @alBio.
  ///
  /// In ru, this message translates to:
  /// **'Отпечаток или лицо'**
  String get alBio;

  /// No description provided for @alBioText.
  ///
  /// In ru, this message translates to:
  /// **'Быстрый способ открыть Mnemos. PIN или пароль остаются запасным способом.'**
  String get alBioText;

  /// No description provided for @alBioNeedsLock.
  ///
  /// In ru, this message translates to:
  /// **'Сначала задайте PIN-код или пароль приложения.'**
  String get alBioNeedsLock;

  /// No description provided for @alBioNone.
  ///
  /// In ru, this message translates to:
  /// **'Добавьте отпечаток или лицо в настройках Android.'**
  String get alBioNone;

  /// No description provided for @alBioUnsupported.
  ///
  /// In ru, this message translates to:
  /// **'На этом устройстве нет надёжной биометрии (класс 3): с более простой Mnemos ключ не защитит, поэтому её не использует.'**
  String get alBioUnsupported;

  /// No description provided for @alBioConfirm.
  ///
  /// In ru, this message translates to:
  /// **'Введите PIN или пароль, затем приложите палец или посмотрите в камеру.'**
  String get alBioConfirm;

  /// No description provided for @alBioPrompt.
  ///
  /// In ru, this message translates to:
  /// **'Включить вход по биометрии'**
  String get alBioPrompt;

  /// No description provided for @lkBio.
  ///
  /// In ru, this message translates to:
  /// **'Отпечаток или лицо'**
  String get lkBio;

  /// No description provided for @lkBioPrompt.
  ///
  /// In ru, this message translates to:
  /// **'Открыть Mnemos'**
  String get lkBioPrompt;

  /// No description provided for @lkBioUsePin.
  ///
  /// In ru, this message translates to:
  /// **'Ввести PIN'**
  String get lkBioUsePin;

  /// No description provided for @lkBioLockout.
  ///
  /// In ru, this message translates to:
  /// **'Слишком много попыток: система временно отключила датчик. Введите PIN или пароль.'**
  String get lkBioLockout;

  /// No description provided for @lkBioInvalidated.
  ///
  /// In ru, this message translates to:
  /// **'Биометрия выключена: в системе изменились отпечатки или лица. Введите PIN или пароль и включите её снова в настройках.'**
  String get lkBioInvalidated;

  /// No description provided for @lkBioFailed.
  ///
  /// In ru, this message translates to:
  /// **'Биометрия сейчас не сработала. Введите PIN или пароль.'**
  String get lkBioFailed;

  /// No description provided for @sIdleLock.
  ///
  /// In ru, this message translates to:
  /// **'Блокировать при бездействии'**
  String get sIdleLock;

  /// No description provided for @dIdleLock.
  ///
  /// In ru, this message translates to:
  /// **'Без мыши и клавиатуры столько минут'**
  String get dIdleLock;

  /// No description provided for @oDontLock.
  ///
  /// In ru, this message translates to:
  /// **'Не блокировать'**
  String get oDontLock;

  /// No description provided for @lkRetryLeft.
  ///
  /// In ru, this message translates to:
  /// **'Повторите через {time} · {count, plural, one{осталась {count} попытка} few{осталось {count} попытки} other{осталось {count} попыток}} до стирания'**
  String lkRetryLeft(int count, String time);

  /// No description provided for @lkRetryLast.
  ///
  /// In ru, this message translates to:
  /// **'Повторите через {time} · это последняя попытка до стирания. Ещё одна ошибка — и Mnemos выйдет из Telegram и сотрёт данные на этом устройстве. Файлы в Telegram останутся.'**
  String lkRetryLast(String time);

  /// No description provided for @wpRisk.
  ///
  /// In ru, this message translates to:
  /// **'Файлы в Telegram не пострадают: их можно вернуть, войдя заново с паролем хранилища. Без пароля хранилища или ключа восстановления их не вернуть никак.'**
  String get wpRisk;

  /// No description provided for @frPhaseIntro.
  ///
  /// In ru, this message translates to:
  /// **'Знакомство'**
  String get frPhaseIntro;

  /// No description provided for @frPhaseLogin.
  ///
  /// In ru, this message translates to:
  /// **'Вход в Telegram'**
  String get frPhaseLogin;

  /// No description provided for @frPhaseStorage.
  ///
  /// In ru, this message translates to:
  /// **'Хранилище · {step} из {count}'**
  String frPhaseStorage(int step, int count);

  /// No description provided for @frPhaseSetup.
  ///
  /// In ru, this message translates to:
  /// **'Настройка · можно пропустить'**
  String get frPhaseSetup;

  /// No description provided for @frFinishLater.
  ///
  /// In ru, this message translates to:
  /// **'Закончить позже'**
  String get frFinishLater;

  /// No description provided for @frLaterTitle.
  ///
  /// In ru, this message translates to:
  /// **'Закончить позже?'**
  String get frLaterTitle;

  /// No description provided for @frLaterText.
  ///
  /// In ru, this message translates to:
  /// **'Хранилище уже создано и работает. Пропущенное — замок, бэкап, зеркало — можно настроить в настройках; о зеркале Mnemos напомнит.'**
  String get frLaterText;

  /// No description provided for @frLaterContinue.
  ///
  /// In ru, this message translates to:
  /// **'Продолжить настройку'**
  String get frLaterContinue;

  /// No description provided for @frLaterFinish.
  ///
  /// In ru, this message translates to:
  /// **'Закончить'**
  String get frLaterFinish;

  /// No description provided for @frSignedIn.
  ///
  /// In ru, this message translates to:
  /// **'Вход выполнен'**
  String get frSignedIn;

  /// No description provided for @frHowItWorks.
  ///
  /// In ru, this message translates to:
  /// **'Как это устроено и чем рискую'**
  String get frHowItWorks;

  /// No description provided for @frHowItWorksTitle.
  ///
  /// In ru, this message translates to:
  /// **'Как это устроено'**
  String get frHowItWorksTitle;

  /// No description provided for @frUsesApi.
  ///
  /// In ru, this message translates to:
  /// **'Mnemos использует Telegram API.'**
  String get frUsesApi;

  /// No description provided for @frTrustCode.
  ///
  /// In ru, this message translates to:
  /// **'Код Mnemos открыт — его можно проверить: github.com/NotoBoto/mnemos.'**
  String get frTrustCode;

  /// No description provided for @frTrustSession.
  ///
  /// In ru, this message translates to:
  /// **'Сеанс хранится только на этом устройстве. Своих серверов у Mnemos нет.'**
  String get frTrustSession;

  /// No description provided for @frTrustDevices.
  ///
  /// In ru, this message translates to:
  /// **'Сеанс виден в Telegram: «Настройки → Устройства». Там же он завершается.'**
  String get frTrustDevices;

  /// No description provided for @frTrustChannel.
  ///
  /// In ru, this message translates to:
  /// **'Mnemos создаёт один канал и пишет только в него.'**
  String get frTrustChannel;

  /// No description provided for @frReadyTitle.
  ///
  /// In ru, this message translates to:
  /// **'Хранилище готово'**
  String get frReadyTitle;

  /// No description provided for @frConnectedTitle.
  ///
  /// In ru, this message translates to:
  /// **'Хранилище подключено'**
  String get frConnectedTitle;

  /// No description provided for @frReadyBackup.
  ///
  /// In ru, this message translates to:
  /// **'Фото с камеры начнут сохраняться по Wi-Fi и на зарядке.'**
  String get frReadyBackup;

  /// No description provided for @frConnectedText.
  ///
  /// In ru, this message translates to:
  /// **'Файлы уже можно открывать; список догружается в фоне.'**
  String get frConnectedText;

  /// No description provided for @frDoneKeys.
  ///
  /// In ru, this message translates to:
  /// **'Пароль и ключ восстановления'**
  String get frDoneKeys;

  /// No description provided for @frDoneLock.
  ///
  /// In ru, this message translates to:
  /// **'Замок приложения'**
  String get frDoneLock;

  /// No description provided for @frDoneBackup.
  ///
  /// In ru, this message translates to:
  /// **'Бэкап фото'**
  String get frDoneBackup;

  /// No description provided for @frDoneMirror.
  ///
  /// In ru, this message translates to:
  /// **'Зеркало'**
  String get frDoneMirror;

  /// No description provided for @frDoneLater.
  ///
  /// In ru, this message translates to:
  /// **'{what} — позже'**
  String frDoneLater(String what);

  /// No description provided for @frOpenApp.
  ///
  /// In ru, this message translates to:
  /// **'Открыть Mnemos'**
  String get frOpenApp;

  /// No description provided for @frEnableBackup.
  ///
  /// In ru, this message translates to:
  /// **'Включить бэкап'**
  String get frEnableBackup;

  /// No description provided for @frCoinPlaceholder.
  ///
  /// In ru, this message translates to:
  /// **'Mnemos'**
  String get frCoinPlaceholder;

  /// No description provided for @frCancelChannel.
  ///
  /// In ru, this message translates to:
  /// **'Канал, уже созданный в Telegram, останется: его можно достроить при следующем входе.'**
  String get frCancelChannel;

  /// No description provided for @frPhaseStorageOnly.
  ///
  /// In ru, this message translates to:
  /// **'Хранилище'**
  String get frPhaseStorageOnly;

  /// No description provided for @frLoginHow.
  ///
  /// In ru, this message translates to:
  /// **'Как войти?'**
  String get frLoginHow;

  /// No description provided for @frMethodPhone.
  ///
  /// In ru, this message translates to:
  /// **'По номеру телефона'**
  String get frMethodPhone;

  /// No description provided for @frMethodPhoneText.
  ///
  /// In ru, this message translates to:
  /// **'Код придёт в Telegram или по SMS.'**
  String get frMethodPhoneText;

  /// No description provided for @frMethodQr.
  ///
  /// In ru, this message translates to:
  /// **'QR-код с другого устройства'**
  String get frMethodQr;

  /// No description provided for @frMethodQrText.
  ///
  /// In ru, this message translates to:
  /// **'Telegram открыт на компьютере, планшете или втором телефоне.'**
  String get frMethodQrText;

  /// No description provided for @frPhoneHint.
  ///
  /// In ru, this message translates to:
  /// **'Номер — с кодом страны, например +7 900 000-00-00.'**
  String get frPhoneHint;

  /// No description provided for @frChange.
  ///
  /// In ru, this message translates to:
  /// **'Изменить'**
  String get frChange;

  /// No description provided for @frCodeNumber.
  ///
  /// In ru, this message translates to:
  /// **'Номер: {phone}'**
  String frCodeNumber(String phone);

  /// No description provided for @frCodeWarn.
  ///
  /// In ru, this message translates to:
  /// **'Telegram напишет, что код никому нельзя сообщать. Это правильно: вводите его только в приложение, которое установили сами.'**
  String get frCodeWarn;

  /// No description provided for @frSendSms.
  ///
  /// In ru, this message translates to:
  /// **'Отправить по SMS'**
  String get frSendSms;

  /// No description provided for @frCallMe.
  ///
  /// In ru, this message translates to:
  /// **'Позвонить'**
  String get frCallMe;

  /// No description provided for @frSendSmsIn.
  ///
  /// In ru, this message translates to:
  /// **'Отправить по SMS можно через {time}'**
  String frSendSmsIn(String time);

  /// No description provided for @frCallMeIn.
  ///
  /// In ru, this message translates to:
  /// **'Позвонить можно через {time}'**
  String frCallMeIn(String time);

  /// No description provided for @frResendIn.
  ///
  /// In ru, this message translates to:
  /// **'Отправить другим способом можно через {time}'**
  String frResendIn(String time);

  /// No description provided for @frWaitTitle.
  ///
  /// In ru, this message translates to:
  /// **'Слишком много попыток.'**
  String get frWaitTitle;

  /// No description provided for @frFloodWait.
  ///
  /// In ru, this message translates to:
  /// **'Telegram просит подождать. Попробуйте позже.'**
  String get frFloodWait;

  /// No description provided for @frWaitText.
  ///
  /// In ru, this message translates to:
  /// **'Telegram временно не принимает попытки для этого номера. Попытки до конца паузы только продлевают её, поэтому Mnemos ждёт.'**
  String get frWaitText;

  /// No description provided for @frWaitCodeAt.
  ///
  /// In ru, this message translates to:
  /// **'Ввести код можно будет в {time}'**
  String frWaitCodeAt(String time);

  /// No description provided for @frWaitAt.
  ///
  /// In ru, this message translates to:
  /// **'Попробовать снова можно будет в {time}'**
  String frWaitAt(String time);

  /// No description provided for @frWaitLeft.
  ///
  /// In ru, this message translates to:
  /// **'через {left} · можно закрыть приложение и вернуться'**
  String frWaitLeft(String left);

  /// No description provided for @frTwoFaProtocol.
  ///
  /// In ru, this message translates to:
  /// **'Пароль проверяется по протоколу Telegram и не передаётся в открытом виде.'**
  String get frTwoFaProtocol;

  /// No description provided for @frTwoFaForgot.
  ///
  /// In ru, this message translates to:
  /// **'Забыли пароль?'**
  String get frTwoFaForgot;

  /// No description provided for @frForgotTitle.
  ///
  /// In ru, this message translates to:
  /// **'Забыли облачный пароль?'**
  String get frForgotTitle;

  /// No description provided for @frForgotEmail.
  ///
  /// In ru, this message translates to:
  /// **'Сбросить облачный пароль можно в официальном приложении Telegram: «Забыли пароль?» на экране облачного пароля. Код сброса придёт на почту восстановления, указанную в аккаунте.'**
  String get frForgotEmail;

  /// No description provided for @frForgotNoEmail.
  ///
  /// In ru, this message translates to:
  /// **'Сбросить облачный пароль можно только в официальном приложении Telegram: «Забыли пароль?» на экране облачного пароля.'**
  String get frForgotNoEmail;

  /// No description provided for @frForgotRisk.
  ///
  /// In ru, this message translates to:
  /// **'Если почты восстановления нет, аккаунт после сброса будет недоступен несколько дней.'**
  String get frForgotRisk;

  /// No description provided for @frUnderstood.
  ///
  /// In ru, this message translates to:
  /// **'Понятно'**
  String get frUnderstood;

  /// No description provided for @frQrScanned.
  ///
  /// In ru, this message translates to:
  /// **'Код отсканирован, устройство подтверждено в Telegram.'**
  String get frQrScanned;

  /// No description provided for @frQrFrom.
  ///
  /// In ru, this message translates to:
  /// **'С другого устройства, где Telegram уже открыт:'**
  String get frQrFrom;

  /// No description provided for @frQrStep1.
  ///
  /// In ru, this message translates to:
  /// **'Откройте Telegram на другом устройстве.'**
  String get frQrStep1;

  /// No description provided for @frQrStep2.
  ///
  /// In ru, this message translates to:
  /// **'Откройте «Настройки → Устройства».'**
  String get frQrStep2;

  /// No description provided for @frQrStep3.
  ///
  /// In ru, this message translates to:
  /// **'Нажмите «Подключить устройство» и наведите камеру на код.'**
  String get frQrStep3;

  /// No description provided for @frQrRefresh.
  ///
  /// In ru, this message translates to:
  /// **'Код обновляется примерно раз в 30 секунд. Подтверждение — в вашем Telegram.'**
  String get frQrRefresh;

  /// No description provided for @frOfficialNote.
  ///
  /// In ru, this message translates to:
  /// **'Так бывает при первом входе с нового устройства. Почтовый код Mnemos у вас не спрашивает.'**
  String get frOfficialNote;

  /// No description provided for @frStartOver.
  ///
  /// In ru, this message translates to:
  /// **'Начать заново'**
  String get frStartOver;

  /// No description provided for @frOpenTelegram.
  ///
  /// In ru, this message translates to:
  /// **'Открыть Telegram'**
  String get frOpenTelegram;

  /// No description provided for @frBannedNote.
  ///
  /// In ru, this message translates to:
  /// **'Обжаловать блокировку можно только в Telegram. Исправьте номер, если ошиблись.'**
  String get frBannedNote;

  /// No description provided for @frNoAccountNote.
  ///
  /// In ru, this message translates to:
  /// **'Mnemos не создаёт аккаунты Telegram, только входит в существующие.'**
  String get frNoAccountNote;

  /// No description provided for @frOtherNumber.
  ///
  /// In ru, this message translates to:
  /// **'Другой номер'**
  String get frOtherNumber;

  /// No description provided for @frEndedTitle.
  ///
  /// In ru, this message translates to:
  /// **'Сеанс завершён в Telegram'**
  String get frEndedTitle;

  /// No description provided for @frEndedText.
  ///
  /// In ru, this message translates to:
  /// **'Вход этого устройства завершён в Telegram — например, в «Настройки → Устройства». Хранилище не создано; начните вход заново.'**
  String get frEndedText;

  /// No description provided for @frKeyCopied.
  ///
  /// In ru, this message translates to:
  /// **'Ключ скопирован. Буфер очистится через 5 минут.'**
  String get frKeyCopied;

  /// No description provided for @frWordsCount.
  ///
  /// In ru, this message translates to:
  /// **'Нужно 24 слова, а введено {count}.'**
  String frWordsCount(int count);

  /// No description provided for @frWordUnknown.
  ///
  /// In ru, this message translates to:
  /// **'Слово № {n} «{word}» не из словаря ключа.'**
  String frWordUnknown(int n, String word);

  /// No description provided for @frWordLooksLike.
  ///
  /// In ru, this message translates to:
  /// **'Похоже на {word}'**
  String frWordLooksLike(String word);

  /// No description provided for @frWordsChecksum.
  ///
  /// In ru, this message translates to:
  /// **'Все слова из словаря, но ключ не сходится. Проверьте порядок слов и что ни одно не пропущено и не заменено похожим.'**
  String get frWordsChecksum;

  /// No description provided for @frCountry.
  ///
  /// In ru, this message translates to:
  /// **'Страна'**
  String get frCountry;

  /// No description provided for @frCountryNone.
  ///
  /// In ru, this message translates to:
  /// **'Выберите страну'**
  String get frCountryNone;

  /// No description provided for @frCountrySearch.
  ///
  /// In ru, this message translates to:
  /// **'Название или код'**
  String get frCountrySearch;

  /// No description provided for @frCountryEmpty.
  ///
  /// In ru, this message translates to:
  /// **'Ничего не найдено'**
  String get frCountryEmpty;

  /// No description provided for @secPasswordText.
  ///
  /// In ru, this message translates to:
  /// **'Пароль открывает хранилище на новых устройствах. Главный ключ при смене пароля не меняется.'**
  String get secPasswordText;

  /// No description provided for @secLeakNote.
  ///
  /// In ru, this message translates to:
  /// **'Если пароль мог утечь, смены пароля недостаточно: нужна смена главного ключа.'**
  String get secLeakNote;

  /// No description provided for @secChange.
  ///
  /// In ru, this message translates to:
  /// **'Сменить'**
  String get secChange;

  /// No description provided for @secRestricted.
  ///
  /// In ru, this message translates to:
  /// **'Telegram ограничил аккаунт. Смена ключей подождёт снятия ограничения.'**
  String get secRestricted;

  /// No description provided for @secOffline.
  ///
  /// In ru, this message translates to:
  /// **'Изменение уйдёт в канал при следующей синхронизации. Старые копии пока остаются.'**
  String get secOffline;

  /// No description provided for @secSuperseded.
  ///
  /// In ru, this message translates to:
  /// **'Пароль изменили на другом устройстве позже, действует тот.'**
  String get secSuperseded;

  /// No description provided for @secVerifyFailed.
  ///
  /// In ru, this message translates to:
  /// **'Пароль уже действует, но копию файла ключей в канале проверить не удалось. Приложение само опубликует её снова, а старые копии удалит после проверки. До этого старый пароль тоже открывает хранилище.'**
  String get secVerifyFailed;

  /// No description provided for @secVerifyFailedKey.
  ///
  /// In ru, this message translates to:
  /// **'Новый ключ уже действует, запишите его. Копию файла ключей в канале проверить не удалось: приложение само опубликует её снова, а старые копии удалит после проверки. До этого старый ключ тоже открывает хранилище.'**
  String get secVerifyFailedKey;

  /// No description provided for @secVerifyFailedFirst.
  ///
  /// In ru, this message translates to:
  /// **'Пароль уже действует, но копию файла ключей в канале проверить не удалось. Приложение само опубликует её снова, а старые копии удалит после проверки.'**
  String get secVerifyFailedFirst;

  /// No description provided for @secFailed.
  ///
  /// In ru, this message translates to:
  /// **'Не получилось. Проверьте связь и попробуйте ещё раз.'**
  String get secFailed;

  /// No description provided for @secPasswordDone.
  ///
  /// In ru, this message translates to:
  /// **'Пароль хранилища изменён.'**
  String get secPasswordDone;

  /// No description provided for @secNoProfile.
  ///
  /// In ru, this message translates to:
  /// **'Хранилище не открыто.'**
  String get secNoProfile;

  /// No description provided for @secNewKeyText.
  ///
  /// In ru, this message translates to:
  /// **'Новый ключ заменит старый: старый перестанет работать. Показать старый ключ нельзя — он нигде не хранится.'**
  String get secNewKeyText;

  /// No description provided for @secNewKeyCreate.
  ///
  /// In ru, this message translates to:
  /// **'Создать новый ключ'**
  String get secNewKeyCreate;

  /// No description provided for @secKeyTitle.
  ///
  /// In ru, this message translates to:
  /// **'Новый ключ восстановления'**
  String get secKeyTitle;

  /// No description provided for @secKeyText.
  ///
  /// In ru, this message translates to:
  /// **'Запишите 24 слова. Ключ показывается один раз.'**
  String get secKeyText;

  /// No description provided for @secRotateWhat.
  ///
  /// In ru, this message translates to:
  /// **'Создаётся новый главный ключ, и всё хранилище перешифровывается им. Это идёт часами или днями, перерывы не мешают.'**
  String get secRotateWhat;

  /// No description provided for @secRotateOld.
  ///
  /// In ru, this message translates to:
  /// **'Старые копии в канале удаляются не раньше чем через 30 дней.'**
  String get secRotateOld;

  /// No description provided for @secRotateShare.
  ///
  /// In ru, this message translates to:
  /// **'Копии в канале шаринга и у получателей не меняются. Уже скачанное не защищается.'**
  String get secRotateShare;

  /// No description provided for @secRotatePassword.
  ///
  /// In ru, this message translates to:
  /// **'Пароль хранилища — прежний или новый.'**
  String get secRotatePassword;

  /// No description provided for @secRotateStart.
  ///
  /// In ru, this message translates to:
  /// **'Сменить ключ'**
  String get secRotateStart;

  /// No description provided for @secRotateLost.
  ///
  /// In ru, this message translates to:
  /// **'Главный ключ сменили на другом устройстве раньше. Войдите с его паролем.'**
  String get secRotateLost;

  /// No description provided for @secRotatePending.
  ///
  /// In ru, this message translates to:
  /// **'Смена решится при следующей синхронизации. Ключ ниже действует, если она пройдёт.'**
  String get secRotatePending;

  /// No description provided for @secProgress.
  ///
  /// In ru, this message translates to:
  /// **'Перешифровано: {done} из {total}'**
  String secProgress(int done, int total);

  /// No description provided for @secOldUntil.
  ///
  /// In ru, this message translates to:
  /// **'Старые копии удалятся не раньше {date}.'**
  String secOldUntil(String date);

  /// No description provided for @secSkipped.
  ///
  /// In ru, this message translates to:
  /// **'Без частей в канале: {count}. С ними смена не завершится.'**
  String secSkipped(int count);

  /// No description provided for @secMirrorsWait.
  ///
  /// In ru, this message translates to:
  /// **'Ждут зеркала: {count}.'**
  String secMirrorsWait(int count);

  /// No description provided for @secOldAwaiting.
  ///
  /// In ru, this message translates to:
  /// **'Старых копий ждут удаления: {count}.'**
  String secOldAwaiting(int count);

  /// No description provided for @secHeldLastCopy.
  ///
  /// In ru, this message translates to:
  /// **'Смену ключа держат пачки файлов: {count}. В них последние копии файлов, Mnemos сначала перенесёт их под новый ключ.'**
  String secHeldLastCopy(int count);

  /// No description provided for @secHeldNoRow.
  ///
  /// In ru, this message translates to:
  /// **'Смену ключа держат пачки файлов: {count}. Часть файлов в них ещё не попала в список хранилища, это решит проверка целостности.'**
  String secHeldNoRow(int count);

  /// No description provided for @secHeldUnread.
  ///
  /// In ru, this message translates to:
  /// **'Смену ключа держат пачки файлов: {count}. Их содержимое не удалось прочитать, Mnemos попробует ещё раз. Если не поможет, обновите приложение.'**
  String secHeldUnread(int count);

  /// No description provided for @secComplete.
  ///
  /// In ru, this message translates to:
  /// **'Старых копий больше нет. Насколько известно этому устройству, старый ключ больше ничего не открывает.'**
  String get secComplete;

  /// No description provided for @secRunning.
  ///
  /// In ru, this message translates to:
  /// **'Перешифровка идёт, пока открыт этот экран.'**
  String get secRunning;

  /// No description provided for @secResume.
  ///
  /// In ru, this message translates to:
  /// **'Продолжить перешифровку'**
  String get secResume;

  /// No description provided for @secGateText.
  ///
  /// In ru, this message translates to:
  /// **'Чтобы менять пароль и ключи, введите текущий пароль хранилища.'**
  String get secGateText;

  /// No description provided for @secGateUseKey.
  ///
  /// In ru, this message translates to:
  /// **'Забыли пароль? Ввести ключ восстановления'**
  String get secGateUseKey;

  /// No description provided for @secGateUsePassword.
  ///
  /// In ru, this message translates to:
  /// **'Ввести пароль хранилища'**
  String get secGateUsePassword;

  /// No description provided for @secGateKey.
  ///
  /// In ru, this message translates to:
  /// **'Ключ восстановления, 24 слова'**
  String get secGateKey;

  /// No description provided for @secGateCheck.
  ///
  /// In ru, this message translates to:
  /// **'Продолжить'**
  String get secGateCheck;

  /// No description provided for @secGateWrong.
  ///
  /// In ru, this message translates to:
  /// **'Не подходит. Ошибки считаются так же, как у PIN-кода.'**
  String get secGateWrong;

  /// No description provided for @secGateUnavailable.
  ///
  /// In ru, this message translates to:
  /// **'Не удалось проверить: файл ключей в канале недоступен. Проверьте связь.'**
  String get secGateUnavailable;

  /// No description provided for @secSupersededKeys.
  ///
  /// In ru, this message translates to:
  /// **'Ключи изменили на другом устройстве позже, действует то изменение.'**
  String get secSupersededKeys;

  /// No description provided for @secRotateNotVerified.
  ///
  /// In ru, this message translates to:
  /// **'Главный ключ сменён, но новый файл ключей ещё не проверен в канале. Старые копии останутся до проверки.'**
  String get secRotateNotVerified;

  /// No description provided for @secRotationGoing.
  ///
  /// In ru, this message translates to:
  /// **'Смена главного ключа идёт.'**
  String get secRotationGoing;

  /// No description provided for @secRotationOpen.
  ///
  /// In ru, this message translates to:
  /// **'Ход перешифровки'**
  String get secRotationOpen;

  /// No description provided for @secRotationUnknown.
  ///
  /// In ru, this message translates to:
  /// **'Главный ключ меняли. Ход перешифровки это устройство не знает: смотрите на устройстве, где ключ сменили.'**
  String get secRotationUnknown;

  /// No description provided for @secNoRotation.
  ///
  /// In ru, this message translates to:
  /// **'Главный ключ не меняли.'**
  String get secNoRotation;

  /// No description provided for @secNewKeyConfirmTitle.
  ///
  /// In ru, this message translates to:
  /// **'Создать новый ключ?'**
  String get secNewKeyConfirmTitle;

  /// No description provided for @secNewKeyConfirm.
  ///
  /// In ru, this message translates to:
  /// **'Старый ключ восстановления перестанет работать. Новый будет показан один раз.'**
  String get secNewKeyConfirm;

  /// No description provided for @keysBannerNeed.
  ///
  /// In ru, this message translates to:
  /// **'Главный ключ хранилища изменён на другом устройстве. Синхронизация стоит, пока не введён новый пароль хранилища.'**
  String get keysBannerNeed;

  /// No description provided for @keysBannerHeld.
  ///
  /// In ru, this message translates to:
  /// **'Ключи хранилища изменены не этим приложением. Профиль ничего не отправляет, пока не введён текущий пароль хранилища.'**
  String get keysBannerHeld;

  /// No description provided for @keysBannerAction.
  ///
  /// In ru, this message translates to:
  /// **'Ввести пароль'**
  String get keysBannerAction;

  /// No description provided for @channelPublicBanner.
  ///
  /// In ru, this message translates to:
  /// **'Канал стал публичным: файл ключей виден всем. Запись остановлена. Сделайте канал частным в его настройках в Telegram — запись продолжится сама.'**
  String get channelPublicBanner;

  /// No description provided for @channelAutoDeleteBanner.
  ///
  /// In ru, this message translates to:
  /// **'В канале включено автоудаление: Telegram сотрёт файлы. Запись остановлена. Выключите автоудаление в настройках канала в Telegram — запись продолжится сама.'**
  String get channelAutoDeleteBanner;

  /// No description provided for @channelProtectedBanner.
  ///
  /// In ru, this message translates to:
  /// **'В канале включён запрет копирования: зеркала и сохранение не работают. Запись остановлена. Выключите «Запретить копирование» в настройках канала в Telegram — запись продолжится сама.'**
  String get channelProtectedBanner;

  /// No description provided for @channelRightsBanner.
  ///
  /// In ru, this message translates to:
  /// **'Не хватает прав в канале: нужно публиковать, редактировать и удалять сообщения. Запись остановлена. Выдайте эти права в настройках канала в Telegram — запись продолжится сама.'**
  String get channelRightsBanner;

  /// No description provided for @channelWasPublicBanner.
  ///
  /// In ru, this message translates to:
  /// **'Канал был публичным: файл ключей мог скопировать кто угодно. Если пароль хранилища мог быть угадан, смените главный ключ: Безопасность → «Сменить главный ключ».'**
  String get channelWasPublicBanner;

  /// No description provided for @secBlockedPassword.
  ///
  /// In ru, this message translates to:
  /// **'Пароль не сменить, пока'**
  String get secBlockedPassword;

  /// No description provided for @secBlockedRecoveryKey.
  ///
  /// In ru, this message translates to:
  /// **'Новый ключ восстановления не создать, пока'**
  String get secBlockedRecoveryKey;

  /// No description provided for @secBlockedMainKey.
  ///
  /// In ru, this message translates to:
  /// **'Главный ключ не сменить, пока'**
  String get secBlockedMainKey;

  /// No description provided for @secBlockedSetPassword.
  ///
  /// In ru, this message translates to:
  /// **'Пароль не задать, пока'**
  String get secBlockedSetPassword;

  /// No description provided for @secBlockedPublic.
  ///
  /// In ru, this message translates to:
  /// **'канал публичный: новый файл ключей увидели бы все. Сделайте канал частным в его настройках в Telegram.'**
  String get secBlockedPublic;

  /// No description provided for @secBlockedAutoDelete.
  ///
  /// In ru, this message translates to:
  /// **'в канале включено автоудаление: Telegram стёр бы новый файл ключей. Выключите автоудаление в настройках канала в Telegram.'**
  String get secBlockedAutoDelete;

  /// No description provided for @secBlockedProtected.
  ///
  /// In ru, this message translates to:
  /// **'в канале включён запрет копирования: запись в канал остановлена. Выключите «Запретить копирование» в настройках канала в Telegram.'**
  String get secBlockedProtected;

  /// No description provided for @secBlockedRights.
  ///
  /// In ru, this message translates to:
  /// **'не хватает прав в канале: новый файл ключей не записать. Выдайте права публиковать, редактировать и удалять сообщения в настройках канала в Telegram.'**
  String get secBlockedRights;

  /// No description provided for @keysBannerCopyStuck.
  ///
  /// In ru, this message translates to:
  /// **'Копию файла ключей в канале не удаётся проверить: скачанный файл не совпадает с отправленным. Новый пароль действует, но старые копии не удалены, и старый пароль тоже открывает хранилище. Проверьте связь; если не поможет — сообщите об ошибке.'**
  String get keysBannerCopyStuck;

  /// No description provided for @keysBannerCopyStuckKey.
  ///
  /// In ru, this message translates to:
  /// **'Копию файла ключей в канале не удаётся проверить: скачанный файл не совпадает с отправленным. Новый ключ действует, но старые копии не удалены, и старый ключ тоже открывает хранилище. Проверьте связь; если не поможет — сообщите об ошибке.'**
  String get keysBannerCopyStuckKey;

  /// No description provided for @keysBannerCopyStuckFirst.
  ///
  /// In ru, this message translates to:
  /// **'Копию файла ключей в канале не удаётся проверить: скачанный файл не совпадает с отправленным. Пароль действует, но старые копии не удалены. Проверьте связь; если не поможет — сообщите об ошибке.'**
  String get keysBannerCopyStuckFirst;

  /// No description provided for @keysUnlockTitle.
  ///
  /// In ru, this message translates to:
  /// **'Пароль хранилища'**
  String get keysUnlockTitle;

  /// No description provided for @keysUnlockNeedText.
  ///
  /// In ru, this message translates to:
  /// **'Главный ключ хранилища изменён на другом устройстве. Введите пароль хранилища, заданный там, или новый ключ восстановления. Пока пароль не введён, файлы этого профиля не синхронизируются и фоновые задачи стоят.'**
  String get keysUnlockNeedText;

  /// No description provided for @keysUnlockHeldText.
  ///
  /// In ru, this message translates to:
  /// **'Ключи хранилища изменены не этим приложением. Если пароль меняли вы на другом устройстве, введите новый пароль. Если нет, файл ключей в канале мог подменить кто-то другой: смените пароль хранилища и главный ключ, когда профиль откроется.'**
  String get keysUnlockHeldText;

  /// No description provided for @keysUnlockDone.
  ///
  /// In ru, this message translates to:
  /// **'Пароль принят. Синхронизация продолжается.'**
  String get keysUnlockDone;

  /// No description provided for @keysUnlockNotFound.
  ///
  /// In ru, this message translates to:
  /// **'Текущий файл ключей не найден в канале. Проверьте связь и повторите.'**
  String get keysUnlockNotFound;

  /// No description provided for @pfTitle.
  ///
  /// In ru, this message translates to:
  /// **'Профили'**
  String get pfTitle;

  /// No description provided for @pfAvatar.
  ///
  /// In ru, this message translates to:
  /// **'Профиль «{name}». Профили'**
  String pfAvatar(String name);

  /// No description provided for @pfAdd.
  ///
  /// In ru, this message translates to:
  /// **'Добавить профиль'**
  String get pfAdd;

  /// No description provided for @pfAddHint.
  ///
  /// In ru, this message translates to:
  /// **'Другой аккаунт Telegram или другое хранилище'**
  String get pfAddHint;

  /// No description provided for @pfCurrent.
  ///
  /// In ru, this message translates to:
  /// **'Текущий'**
  String get pfCurrent;

  /// No description provided for @pfOneOpen.
  ///
  /// In ru, this message translates to:
  /// **'Пока работает только текущий профиль. Остальные ждут, параллельная работа появится позже.'**
  String get pfOneOpen;

  /// No description provided for @pfOpening.
  ///
  /// In ru, this message translates to:
  /// **'Открываем профиль…'**
  String get pfOpening;

  /// No description provided for @frBackToApp.
  ///
  /// In ru, this message translates to:
  /// **'Вернуться в приложение'**
  String get frBackToApp;

  /// No description provided for @frAlreadyHere.
  ///
  /// In ru, this message translates to:
  /// **'Хранилище этого аккаунта уже есть на этом устройстве. Можно создать ещё одно или вернуться в приложение.'**
  String get frAlreadyHere;

  /// No description provided for @pfBusyTitle.
  ///
  /// In ru, this message translates to:
  /// **'Переключить профиль?'**
  String get pfBusyTitle;

  /// No description provided for @pfBusyText.
  ///
  /// In ru, this message translates to:
  /// **'В профиле «{name}» идёт работа: передачи, синхронизация или перешифровка. Она остановится и продолжится, когда вы вернётесь к этому профилю.'**
  String pfBusyText(String name);

  /// No description provided for @pfSwitch.
  ///
  /// In ru, this message translates to:
  /// **'Переключить'**
  String get pfSwitch;

  /// No description provided for @frConnectChosen.
  ///
  /// In ru, this message translates to:
  /// **'{count, plural, one{Подключить {count} хранилище} few{Подключить {count} хранилища} many{Подключить {count} хранилищ} other{Подключить {count} хранилища}}'**
  String frConnectChosen(int count);

  /// No description provided for @frChooseHint.
  ///
  /// In ru, this message translates to:
  /// **'Отмечены все найденные хранилища. Каждое станет отдельным профилем; пароль спросим для каждого по очереди.'**
  String get frChooseHint;

  /// No description provided for @frUnlockWhich.
  ///
  /// In ru, this message translates to:
  /// **'«{title}» — {place} из {total}'**
  String frUnlockWhich(String title, int place, int total);

  /// No description provided for @frDoneStorage.
  ///
  /// In ru, this message translates to:
  /// **'«{title}»'**
  String frDoneStorage(String title);

  /// No description provided for @frDoneFailed.
  ///
  /// In ru, this message translates to:
  /// **'Вход для «{title}» не удался — подключите позже'**
  String frDoneFailed(String title);

  /// No description provided for @frLaterHint.
  ///
  /// In ru, this message translates to:
  /// **'Отложенные хранилища подключаются позже: аватар профиля → «Добавить профиль».'**
  String get frLaterHint;

  /// No description provided for @frConnectingOne.
  ///
  /// In ru, this message translates to:
  /// **'Подключаю «{title}»…'**
  String frConnectingOne(String title);

  /// No description provided for @frConnectLater.
  ///
  /// In ru, this message translates to:
  /// **'Подключить позже'**
  String get frConnectLater;

  /// No description provided for @frExtraLoginTitle.
  ///
  /// In ru, this message translates to:
  /// **'Вход для «{title}»'**
  String frExtraLoginTitle(String title);

  /// No description provided for @frExtraLoginText.
  ///
  /// In ru, this message translates to:
  /// **'У каждого хранилища свой профиль и свой сеанс Telegram. Войдите в тот же аккаунт ещё раз: в «Устройствах» Telegram появится отдельная строка Mnemos.'**
  String get frExtraLoginText;

  /// No description provided for @frOtherAccount.
  ///
  /// In ru, this message translates to:
  /// **'Это другой аккаунт Telegram. Хранилище отложено: подключите его позже, войдя в тот же аккаунт.'**
  String get frOtherAccount;

  /// No description provided for @frConnectedManyTitle.
  ///
  /// In ru, this message translates to:
  /// **'Хранилища подключены'**
  String get frConnectedManyTitle;

  /// No description provided for @pfLockedTitle.
  ///
  /// In ru, this message translates to:
  /// **'Профиль «{name}» заблокирован'**
  String pfLockedTitle(String name);

  /// No description provided for @pfLockedText.
  ///
  /// In ru, this message translates to:
  /// **'Строгий режим: ключ профиля не хранится на устройстве. Введите пароль хранилища этого профиля.'**
  String get pfLockedText;

  /// No description provided for @pfUnlock.
  ///
  /// In ru, this message translates to:
  /// **'Открыть'**
  String get pfUnlock;

  /// No description provided for @pfStrictSection.
  ///
  /// In ru, this message translates to:
  /// **'Профиль «{name}»'**
  String pfStrictSection(String name);

  /// No description provided for @pfStrict.
  ///
  /// In ru, this message translates to:
  /// **'Строгий режим'**
  String get pfStrict;

  /// No description provided for @pfStrictText.
  ///
  /// In ru, this message translates to:
  /// **'Ключ профиля не хранится на устройстве: пароль хранилища при каждом открытии. Пока приложение заблокировано, профиль закрыт и фоновый бэкап не работает.'**
  String get pfStrictText;

  /// No description provided for @pfStrictOnTitle.
  ///
  /// In ru, this message translates to:
  /// **'Включить строгий режим?'**
  String get pfStrictOnTitle;

  /// No description provided for @pfStrictOnText.
  ///
  /// In ru, this message translates to:
  /// **'Ключ профиля удалится с устройства. При каждом запуске и после блокировки приложения профиль попросит пароль хранилища; без сети его не открыть. Пока профиль закрыт, фоновый бэкап и синхронизация этого профиля не работают. Без замка приложения профиль закрывается только при перезапуске или кнопкой «Заблокировать профиль».'**
  String get pfStrictOnText;

  /// No description provided for @pfStrictOffTitle.
  ///
  /// In ru, this message translates to:
  /// **'Выключить строгий режим?'**
  String get pfStrictOffTitle;

  /// No description provided for @pfStrictOffText.
  ///
  /// In ru, this message translates to:
  /// **'Ключ профиля снова будет храниться в системном хранилище ключей этого устройства.'**
  String get pfStrictOffText;

  /// No description provided for @pfStorePassword.
  ///
  /// In ru, this message translates to:
  /// **'Пароль хранилища'**
  String get pfStorePassword;

  /// No description provided for @pfLockNow.
  ///
  /// In ru, this message translates to:
  /// **'Заблокировать профиль'**
  String get pfLockNow;

  /// No description provided for @pfStrictNotOpen.
  ///
  /// In ru, this message translates to:
  /// **'Откройте профиль, чтобы изменить строгий режим.'**
  String get pfStrictNotOpen;

  /// No description provided for @pfUnlockNetwork.
  ///
  /// In ru, this message translates to:
  /// **'Не удалось открыть: нужен доступ к Telegram. Проверьте сеть и повторите. Попытка не засчитана.'**
  String get pfUnlockNetwork;

  /// No description provided for @pfUnlocking.
  ///
  /// In ru, this message translates to:
  /// **'Открываю профиль'**
  String get pfUnlocking;

  /// No description provided for @pfStrictRotating.
  ///
  /// In ru, this message translates to:
  /// **'Сначала дождитесь, пока решится смена главного ключа.'**
  String get pfStrictRotating;

  /// No description provided for @secRotateStrict.
  ///
  /// In ru, this message translates to:
  /// **'В строгом режиме главный ключ не сменить: новый ключ хранился бы на устройстве, пока смена не решится. Выключите строгий режим в «Замке приложения», смените ключ и включите снова.'**
  String get secRotateStrict;

  /// No description provided for @pfLock.
  ///
  /// In ru, this message translates to:
  /// **'Замок профиля'**
  String get pfLock;

  /// No description provided for @pfLockOffText.
  ///
  /// In ru, this message translates to:
  /// **'Выключен. Профиль открывается вместе с приложением.'**
  String get pfLockOffText;

  /// No description provided for @pfLockOnPin.
  ///
  /// In ru, this message translates to:
  /// **'Включён: PIN-код профиля'**
  String get pfLockOnPin;

  /// No description provided for @pfLockOnPassword.
  ///
  /// In ru, this message translates to:
  /// **'Включён: пароль профиля'**
  String get pfLockOnPassword;

  /// No description provided for @pfLockStrict.
  ///
  /// In ru, this message translates to:
  /// **'В строгом режиме профиль и так открывается паролем хранилища.'**
  String get pfLockStrict;

  /// No description provided for @pfLockChoose.
  ///
  /// In ru, this message translates to:
  /// **'Чем закрыть профиль «{name}»?'**
  String pfLockChoose(String name);

  /// No description provided for @pfLockText.
  ///
  /// In ru, this message translates to:
  /// **'Спрашивается при переключении на профиль, при запуске и после блокировки приложения. Ключи остаются на устройстве, фоновый бэкап работает. Неверные попытки считаются вместе с замком приложения.'**
  String get pfLockText;

  /// No description provided for @pfLockSetPassword.
  ///
  /// In ru, this message translates to:
  /// **'Задать пароль профиля'**
  String get pfLockSetPassword;

  /// No description provided for @pfLockPinField.
  ///
  /// In ru, this message translates to:
  /// **'PIN-код профиля'**
  String get pfLockPinField;

  /// No description provided for @pfLockPasswordField.
  ///
  /// In ru, this message translates to:
  /// **'Пароль профиля'**
  String get pfLockPasswordField;

  /// No description provided for @pfLockScreenText.
  ///
  /// In ru, this message translates to:
  /// **'Профиль закрыт своим замком. Введите его PIN-код или пароль.'**
  String get pfLockScreenText;

  /// No description provided for @pfLockForgotText.
  ///
  /// In ru, this message translates to:
  /// **'Введите пароль хранилища этого профиля: замок профиля снимется, новый можно задать в «Замке приложения».'**
  String get pfLockForgotText;

  /// No description provided for @pfLockUseOwn.
  ///
  /// In ru, this message translates to:
  /// **'Ввести PIN-код или пароль профиля'**
  String get pfLockUseOwn;

  /// No description provided for @pfLockOffTitle.
  ///
  /// In ru, this message translates to:
  /// **'Выключить замок профиля?'**
  String get pfLockOffTitle;

  /// No description provided for @pfLockOff.
  ///
  /// In ru, this message translates to:
  /// **'Выключить'**
  String get pfLockOff;

  /// No description provided for @pfLockFailed.
  ///
  /// In ru, this message translates to:
  /// **'Не получилось сохранить замок профиля. Повторите.'**
  String get pfLockFailed;

  /// No description provided for @frSuggestedHint.
  ///
  /// In ru, this message translates to:
  /// **'Мы предложили фразу. Запишите её или введите свой пароль.'**
  String get frSuggestedHint;

  /// No description provided for @frModeTitle.
  ///
  /// In ru, this message translates to:
  /// **'Как настроить?'**
  String get frModeTitle;

  /// No description provided for @frModeText.
  ///
  /// In ru, this message translates to:
  /// **'Всё, что пропустите сейчас, можно настроить потом в настройках.'**
  String get frModeText;

  /// No description provided for @frModeQuick.
  ///
  /// In ru, this message translates to:
  /// **'Быстрая настройка'**
  String get frModeQuick;

  /// No description provided for @frModeQuickText.
  ///
  /// In ru, this message translates to:
  /// **'Рекомендуется. Пароль — и хранилище готово. Ключ восстановления сохраните позже, остальное — по умолчанию.'**
  String get frModeQuickText;

  /// No description provided for @frModeDetailed.
  ///
  /// In ru, this message translates to:
  /// **'Подробная'**
  String get frModeDetailed;

  /// No description provided for @frModeDetailedText.
  ///
  /// In ru, this message translates to:
  /// **'Ключ восстановления сейчас, затем защита приложения, бэкап и зеркало.'**
  String get frModeDetailedText;

  /// No description provided for @frVerifyLater.
  ///
  /// In ru, this message translates to:
  /// **'Проверить позже'**
  String get frVerifyLater;

  /// No description provided for @frSkipSetup.
  ///
  /// In ru, this message translates to:
  /// **'Пропустить всё, настроить потом'**
  String get frSkipSetup;

  /// No description provided for @frDonePassword.
  ///
  /// In ru, this message translates to:
  /// **'Пароль хранилища'**
  String get frDonePassword;

  /// No description provided for @frDoneKeyUnsaved.
  ///
  /// In ru, this message translates to:
  /// **'Ключ восстановления не сохранён — сохраните его на главном экране'**
  String get frDoneKeyUnsaved;

  /// No description provided for @frDoneKeyUnverified.
  ///
  /// In ru, this message translates to:
  /// **'Ключ восстановления не проверен — проверьте в настройках'**
  String get frDoneKeyUnverified;

  /// No description provided for @rkUnsavedBanner.
  ///
  /// In ru, this message translates to:
  /// **'Ключ восстановления не сохранён. Если забудете пароль хранилища, без ключа восстановления данные не вернуть.'**
  String get rkUnsavedBanner;

  /// No description provided for @rkUnsavedBannerNamed.
  ///
  /// In ru, this message translates to:
  /// **'«{name}»: ключ восстановления не сохранён. Если забудете пароль хранилища, без ключа восстановления данные не вернуть.'**
  String rkUnsavedBannerNamed(String name);

  /// No description provided for @rkSave.
  ///
  /// In ru, this message translates to:
  /// **'Сохранить ключ'**
  String get rkSave;

  /// No description provided for @rkUnverifiedBanner.
  ///
  /// In ru, this message translates to:
  /// **'Ключ восстановления не проверен. Убедитесь, что он записан без ошибок.'**
  String get rkUnverifiedBanner;

  /// No description provided for @rkUnverifiedBannerNamed.
  ///
  /// In ru, this message translates to:
  /// **'«{name}»: ключ восстановления не проверен. Убедитесь, что он записан без ошибок.'**
  String rkUnverifiedBannerNamed(String name);

  /// No description provided for @rkCheck.
  ///
  /// In ru, this message translates to:
  /// **'Проверить'**
  String get rkCheck;

  /// No description provided for @secNewKeyUnsaved.
  ///
  /// In ru, this message translates to:
  /// **'Ключ восстановления ещё не сохранён. Создадим его и покажем один раз: запишите, распечатайте или скопируйте.'**
  String get secNewKeyUnsaved;

  /// No description provided for @secNewKeyShow.
  ///
  /// In ru, this message translates to:
  /// **'Создать и показать ключ'**
  String get secNewKeyShow;

  /// No description provided for @sVerifyRecoveryKey.
  ///
  /// In ru, this message translates to:
  /// **'Проверить ключ восстановления'**
  String get sVerifyRecoveryKey;

  /// No description provided for @dVerifyRecoveryKey.
  ///
  /// In ru, this message translates to:
  /// **'Ввести 24 слова и убедиться, что ключ подходит'**
  String get dVerifyRecoveryKey;

  /// No description provided for @secVerifyText.
  ///
  /// In ru, this message translates to:
  /// **'Введите все 24 слова ключа восстановления — через пробел или вставкой. Ключ сверяется с файлом ключей хранилища и нигде не сохраняется.'**
  String get secVerifyText;

  /// No description provided for @secVerifyCheck.
  ///
  /// In ru, this message translates to:
  /// **'Проверить'**
  String get secVerifyCheck;

  /// No description provided for @secVerifyOk.
  ///
  /// In ru, this message translates to:
  /// **'Ключ подходит. Храните его в надёжном месте.'**
  String get secVerifyOk;

  /// No description provided for @secVerifyWrong.
  ///
  /// In ru, this message translates to:
  /// **'Этот ключ не открывает хранилище. Проверьте слова или создайте новый ключ.'**
  String get secVerifyWrong;

  /// No description provided for @secVerifyNewKey.
  ///
  /// In ru, this message translates to:
  /// **'Создать новый ключ'**
  String get secVerifyNewKey;

  /// No description provided for @secVerifyDone.
  ///
  /// In ru, this message translates to:
  /// **'Готово'**
  String get secVerifyDone;

  /// No description provided for @frSearchFailedTitle.
  ///
  /// In ru, this message translates to:
  /// **'Не удалось проверить, есть ли у аккаунта хранилище'**
  String get frSearchFailedTitle;

  /// No description provided for @frSearchFailedText.
  ///
  /// In ru, this message translates to:
  /// **'Пока это не ясно, новое хранилище не создаётся: иначе у аккаунта появилось бы второе. Проверьте связь и повторите.'**
  String get frSearchFailedText;

  /// No description provided for @frCreateFailedTitle.
  ///
  /// In ru, this message translates to:
  /// **'Не удалось создать хранилище'**
  String get frCreateFailedTitle;

  /// No description provided for @frCreateFailedText.
  ///
  /// In ru, this message translates to:
  /// **'Проверьте связь и повторите: уже начатое хранилище будет достроено.'**
  String get frCreateFailedText;

  /// No description provided for @frOtherAccountLogin.
  ///
  /// In ru, this message translates to:
  /// **'Войти другим аккаунтом'**
  String get frOtherAccountLogin;

  /// No description provided for @frSecondDeviceTitle.
  ///
  /// In ru, this message translates to:
  /// **'Откройте Mnemos на первом устройстве и нажмите «Защитить»'**
  String get frSecondDeviceTitle;

  /// No description provided for @frSecondDeviceText.
  ///
  /// In ru, this message translates to:
  /// **'У хранилища «{title}» ещё нет пароля: ключ к нему есть только на устройстве, где его создали. Задайте там пароль — и здесь можно будет войти с ним.'**
  String frSecondDeviceText(String title);

  /// No description provided for @frCheckAgain.
  ///
  /// In ru, this message translates to:
  /// **'Проверить снова'**
  String get frCheckAgain;

  /// No description provided for @frStillNoPassword.
  ///
  /// In ru, this message translates to:
  /// **'Пароль ещё не задан. Нажмите «Защитить» на первом устройстве и проверьте снова.'**
  String get frStillNoPassword;

  /// No description provided for @frFirstDeviceGoneLink.
  ///
  /// In ru, this message translates to:
  /// **'Первого устройства больше нет'**
  String get frFirstDeviceGoneLink;

  /// No description provided for @frFirstDeviceGoneTitle.
  ///
  /// In ru, this message translates to:
  /// **'Без первого устройства файлы не открыть'**
  String get frFirstDeviceGoneTitle;

  /// No description provided for @frFirstDeviceGoneText.
  ///
  /// In ru, this message translates to:
  /// **'Ключ к этому хранилищу был только на первом устройстве. Если Mnemos там переустановили или устройство сбросили, ключ пропал вместе с ним, и файлы этого хранилища не открыть ничем. Можно начать заново: удалить старое хранилище и создать новое.'**
  String get frFirstDeviceGoneText;

  /// No description provided for @frStartOverText.
  ///
  /// In ru, this message translates to:
  /// **'Канал «{title}» и все файлы в нём будут удалены. Если первое устройство на самом деле есть — например, ПК выключен, — файлы пропадут. Это нельзя отменить.'**
  String frStartOverText(String title);

  /// No description provided for @frStartOverTextKeep.
  ///
  /// In ru, this message translates to:
  /// **'Сообщения Mnemos в канале «{title}» будут удалены: старое хранилище и все его файлы. Ваши сообщения и сам канал останутся. Если первое устройство на самом деле есть — например, ПК выключен, — файлы пропадут. Это нельзя отменить.'**
  String frStartOverTextKeep(String title);

  /// No description provided for @frStartOverWord.
  ///
  /// In ru, this message translates to:
  /// **'удалить'**
  String get frStartOverWord;

  /// No description provided for @frStartOverType.
  ///
  /// In ru, this message translates to:
  /// **'Чтобы продолжить, введите слово «{word}»'**
  String frStartOverType(String word);

  /// No description provided for @frStartOverButton.
  ///
  /// In ru, this message translates to:
  /// **'Удалить и начать заново'**
  String get frStartOverButton;

  /// No description provided for @frStartOverKeep.
  ///
  /// In ru, this message translates to:
  /// **'Оставить'**
  String get frStartOverKeep;

  /// No description provided for @frStartOverNotOwner.
  ///
  /// In ru, this message translates to:
  /// **'Канал «{title}» нельзя удалить из Mnemos: этот аккаунт в нём не владелец. Канал останется в Telegram; удалить его может владелец (канал → ⋮ → «Удалить канал»). Новое хранилище создадим сейчас.'**
  String frStartOverNotOwner(String title);

  /// No description provided for @frNoPasswordMark.
  ///
  /// In ru, this message translates to:
  /// **'Пароль не задан — открывается только на первом устройстве'**
  String get frNoPasswordMark;

  /// No description provided for @frNotDeleted.
  ///
  /// In ru, this message translates to:
  /// **'Не удалось удалить канал. Ничего не изменилось — повторите.'**
  String get frNotDeleted;

  /// No description provided for @frWriteFailed.
  ///
  /// In ru, this message translates to:
  /// **'Не удалось записать профиль на это устройство. Повторите.'**
  String get frWriteFailed;

  /// No description provided for @pwUnsetBanner.
  ///
  /// In ru, this message translates to:
  /// **'Файлы можно потерять'**
  String get pwUnsetBanner;

  /// No description provided for @pwUnsetBannerNamed.
  ///
  /// In ru, this message translates to:
  /// **'«{name}»: файлы можно потерять'**
  String pwUnsetBannerNamed(String name);

  /// No description provided for @pwUnsetDetailsTitle.
  ///
  /// In ru, this message translates to:
  /// **'Почему файлы можно потерять'**
  String get pwUnsetDetailsTitle;

  /// No description provided for @pwUnsetDetails.
  ///
  /// In ru, this message translates to:
  /// **'Ключ к файлам сейчас только на этом устройстве. Удаление приложения, сброс или потеря телефона, переустановка системы — и файлы не открыть ничем. Задайте пароль — и файлы не пропадут.'**
  String get pwUnsetDetails;

  /// No description provided for @protectAction.
  ///
  /// In ru, this message translates to:
  /// **'Защитить'**
  String get protectAction;

  /// No description provided for @rkUnseenBanner.
  ///
  /// In ru, this message translates to:
  /// **'Сохраните ключ на случай, если забудете пароль'**
  String get rkUnseenBanner;

  /// No description provided for @rkUnseenBannerNamed.
  ///
  /// In ru, this message translates to:
  /// **'«{name}»: сохраните ключ на случай, если забудете пароль'**
  String rkUnseenBannerNamed(String name);

  /// No description provided for @rkSaveShort.
  ///
  /// In ru, this message translates to:
  /// **'Сохранить'**
  String get rkSaveShort;

  /// No description provided for @protectTitle.
  ///
  /// In ru, this message translates to:
  /// **'Защитить хранилище'**
  String get protectTitle;

  /// No description provided for @protectText.
  ///
  /// In ru, this message translates to:
  /// **'Ключ к файлам сейчас только на этом устройстве. Задайте пароль — и файлы не пропадут.'**
  String get protectText;

  /// No description provided for @protectLockFirst.
  ///
  /// In ru, this message translates to:
  /// **'Сначала введите PIN-код или пароль приложения.'**
  String get protectLockFirst;

  /// No description provided for @protectDone.
  ///
  /// In ru, this message translates to:
  /// **'Пароль задан. Теперь сохраните ключ восстановления — на случай, если забудете пароль.'**
  String get protectDone;

  /// No description provided for @protectFirstText.
  ///
  /// In ru, this message translates to:
  /// **'Сначала защитите хранилище: задайте пароль. Без него это недоступно — ключ к файлам только на этом устройстве.'**
  String get protectFirstText;

  /// No description provided for @wpProtectFirstNamed.
  ///
  /// In ru, this message translates to:
  /// **'Сначала защитите «{name}»: пока у хранилища нет пароля, стирание после неверных попыток выключено — иначе оно уничтожило бы единственный ключ к его файлам.'**
  String wpProtectFirstNamed(String name);

  /// No description provided for @wpResumed.
  ///
  /// In ru, this message translates to:
  /// **'Стирание после {count} ошибок снова включено'**
  String wpResumed(int count);

  /// No description provided for @wpDamagedSetup.
  ///
  /// In ru, this message translates to:
  /// **'Стирание после неверных попыток недоступно: прерванное создание хранилища оставило на устройстве повреждённую запись. Ключ к файлам этого хранилища может быть только здесь, поэтому Mnemos его не сотрёт.'**
  String get wpDamagedSetup;

  /// No description provided for @pwMoreChars.
  ///
  /// In ru, this message translates to:
  /// **'Ещё {count} символов'**
  String pwMoreChars(int count);

  /// No description provided for @pwTooSimple.
  ///
  /// In ru, this message translates to:
  /// **'Слишком простой — сделайте пароль длиннее'**
  String get pwTooSimple;

  /// No description provided for @photosQuestionTitle.
  ///
  /// In ru, this message translates to:
  /// **'Сохранять фото с телефона?'**
  String get photosQuestionTitle;

  /// No description provided for @photosQuestionText.
  ///
  /// In ru, this message translates to:
  /// **'Фото и видео с этого телефона будут сохраняться в хранилище — по Wi-Fi и на зарядке. Папки и сеть можно изменить в настройках.'**
  String get photosQuestionText;

  /// No description provided for @photosEnable.
  ///
  /// In ru, this message translates to:
  /// **'Включить'**
  String get photosEnable;

  /// No description provided for @sSetPassword.
  ///
  /// In ru, this message translates to:
  /// **'Задать пароль хранилища'**
  String get sSetPassword;

  /// No description provided for @keyMissingNoPassword.
  ///
  /// In ru, this message translates to:
  /// **'Ключ к хранилищу «{name}» на этом устройстве не прочитать. Если у хранилища есть пароль, удалите профиль и подключите хранилище заново с паролем. Если пароля не было, файлы этого хранилища открыть нечем — можно начать заново с новым хранилищем.'**
  String keyMissingNoPassword(String name);
}

class _MnemosL10nDelegate extends LocalizationsDelegate<MnemosL10n> {
  const _MnemosL10nDelegate();

  @override
  Future<MnemosL10n> load(Locale locale) {
    return SynchronousFuture<MnemosL10n>(lookupMnemosL10n(locale));
  }

  @override
  bool isSupported(Locale locale) =>
      <String>['en', 'ru'].contains(locale.languageCode);

  @override
  bool shouldReload(_MnemosL10nDelegate old) => false;
}

MnemosL10n lookupMnemosL10n(Locale locale) {
  // Lookup logic when only language code is specified.
  switch (locale.languageCode) {
    case 'en':
      return MnemosL10nEn();
    case 'ru':
      return MnemosL10nRu();
  }

  throw FlutterError(
    'MnemosL10n.delegate failed to load unsupported locale "$locale". This is likely '
    'an issue with the localizations generation tool. Please file an issue '
    'on GitHub with a reproducible sample app and the gen-l10n configuration '
    'that was used.',
  );
}
