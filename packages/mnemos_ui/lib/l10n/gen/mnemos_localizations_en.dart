// ignore: unused_import
import 'package:intl/intl.dart' as intl;

import 'mnemos_localizations.dart';

// ignore_for_file: type=lint

/// The translations for English (`en`).
class MnemosL10nEn extends MnemosL10n {
  MnemosL10nEn([String locale = 'en']) : super(locale);

  @override
  String nDays(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count days',
      one: '$count day',
    );
    return '$_temp0';
  }

  @override
  String nHours(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count hours',
      one: '$count hour',
    );
    return '$_temp0';
  }

  @override
  String nMinutes(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count minutes',
      one: '$count minute',
    );
    return '$_temp0';
  }

  @override
  String nMonths(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count months',
      one: '$count month',
    );
    return '$_temp0';
  }

  @override
  String nSeconds(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count seconds',
      one: '$count second',
    );
    return '$_temp0';
  }

  @override
  String nFiles(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count files',
      one: '$count file',
    );
    return '$_temp0';
  }

  @override
  String nKb(int count) {
    return '$count KB';
  }

  @override
  String nMb(int count) {
    return '$count MB';
  }

  @override
  String nGb(int count) {
    return '$count GB';
  }

  @override
  String nMbit(int count) {
    return '$count Mbit/s';
  }

  @override
  String nPercent(int count) {
    return '$count%';
  }

  @override
  String get navPhotos => 'Photos';

  @override
  String get navFiles => 'Files';

  @override
  String get navTransfers => 'Transfers';

  @override
  String get navShared => 'Shared';

  @override
  String get navMore => 'More';

  @override
  String get navSettings => 'Settings';

  @override
  String get navFavorites => 'Favorites';

  @override
  String get navRecent => 'Recent';

  @override
  String get navPcBackup => 'PC backup';

  @override
  String get navHiddenFolder => 'Hidden folder';

  @override
  String get navTrash => 'Trash';

  @override
  String get navDeviceBackup => 'Device backup';

  @override
  String get navFreeSpace => 'Free up space';

  @override
  String get navExport => 'Export';

  @override
  String get navAbout => 'About';

  @override
  String get photosFeed => 'Feed';

  @override
  String get photosAlbums => 'Albums';

  @override
  String get photosPlaces => 'Places';

  @override
  String get photosMemories => 'Memories';

  @override
  String get sharedByMe => 'Shared by me';

  @override
  String get sharedWithMe => 'Shared with me';

  @override
  String get emptyPhotos => 'Your photos and videos will appear here';

  @override
  String get emptyFiles => 'Your files and folders will appear here';

  @override
  String get emptyTransfers => 'No uploads or downloads yet';

  @override
  String get emptyShared => 'Nothing is shared yet';

  @override
  String get emptyScreen => 'This section is coming later';

  @override
  String get dropHint => 'Drop to upload here';

  @override
  String get lostFolderName => 'Lost and found';

  @override
  String get conflictCopyLabel => 'Conflict copy';

  @override
  String conflictCopyOf(String name) {
    return 'Conflict copy of “$name”';
  }

  @override
  String get catAppearance => 'Appearance';

  @override
  String get catInterface => 'Interface and navigation';

  @override
  String get catPhotos => 'Photos';

  @override
  String get catPhotoBackup => 'Photo and video backup';

  @override
  String get catDeviceBackup => 'Device backup';

  @override
  String get catPcBackup => 'PC backup';

  @override
  String get catTransfer => 'Transfer and network';

  @override
  String get catStorage => 'Storage and cache';

  @override
  String get catSharing => 'Sharing';

  @override
  String get catTrash => 'Trash';

  @override
  String get catSecurity => 'Security';

  @override
  String get catProfiles => 'Profiles and Telegram';

  @override
  String get catDevices => 'Device sync';

  @override
  String get catNotifications => 'Notifications';

  @override
  String get catWindow => 'Window and system';

  @override
  String get catData => 'Data and maintenance';

  @override
  String get catEnergy => 'Energy and traffic';

  @override
  String get catDiagnostics => 'Diagnostics and updates';

  @override
  String get museMnemosyne => 'Mnemosyne';

  @override
  String get museAttrMnemosyne => 'memory, gold';

  @override
  String get museCalliope => 'Calliope';

  @override
  String get museAttrCalliope => 'epic, royal purple';

  @override
  String get museClio => 'Clio';

  @override
  String get museAttrClio => 'history, scroll sepia';

  @override
  String get museErato => 'Erato';

  @override
  String get museAttrErato => 'love poetry, rose';

  @override
  String get museEuterpe => 'Euterpe';

  @override
  String get museAttrEuterpe => 'music, heavenly flute';

  @override
  String get museMelpomene => 'Melpomene';

  @override
  String get museAttrMelpomene => 'tragedy, blood and wine';

  @override
  String get musePolyhymnia => 'Polyhymnia';

  @override
  String get museAttrPolyhymnia => 'hymns, misty veil';

  @override
  String get museTerpsichore => 'Terpsichore';

  @override
  String get museAttrTerpsichore => 'dance, sunset';

  @override
  String get museThalia => 'Thalia';

  @override
  String get museAttrThalia => 'comedy, ivy wreath';

  @override
  String get museUrania => 'Urania';

  @override
  String get museAttrUrania => 'astronomy, starry turquoise';

  @override
  String get oSystem => 'System';

  @override
  String get oLight => 'Light';

  @override
  String get oDark => 'Dark';

  @override
  String get oCompact => 'Compact';

  @override
  String get oStandard => 'Standard';

  @override
  String get oComfortable => 'Comfortable';

  @override
  String get oDmy => 'DD.MM.YYYY';

  @override
  String get oYmd => 'YYYY-MM-DD';

  @override
  String get oDecimal => 'KB = 1000 bytes';

  @override
  String get oBinary => 'KB = 1024 bytes';

  @override
  String get oList => 'List';

  @override
  String get oGrid => 'Grid';

  @override
  String get oByName => 'By name';

  @override
  String get oByDate => 'By date';

  @override
  String get oBySize => 'By size';

  @override
  String get oByType => 'By type';

  @override
  String get oAlways => 'Always';

  @override
  String get oOnButton => 'On demand';

  @override
  String get oHidden => 'Hidden';

  @override
  String get oDestructiveOnly => 'Only for deleting';

  @override
  String get oNever => 'Never';

  @override
  String get oByDay => 'By day';

  @override
  String get oByMonth => 'By month';

  @override
  String get oByYear => 'By year';

  @override
  String get oInOrder => 'In order';

  @override
  String get oRandom => 'Random';

  @override
  String get oFade => 'Fade';

  @override
  String get oSlide => 'Slide';

  @override
  String get oNoTransition => 'None';

  @override
  String get oBlur => 'Blur';

  @override
  String get oHide => 'Hide';

  @override
  String get oShowAlways => 'Always show';

  @override
  String get oWifiOnly => 'Wi-Fi only';

  @override
  String get oWifiAndMobile => 'Wi-Fi and mobile data';

  @override
  String get oGentle => 'Gentle';

  @override
  String get oNormal => 'Normal';

  @override
  String get oAsk => 'Ask';

  @override
  String get oConflictCopy => 'Keep a conflict copy';

  @override
  String get oLastWins => 'Last edit wins';

  @override
  String get oStable => 'Stable';

  @override
  String get oBeta => 'Beta';

  @override
  String get oNoLimit => 'No limit';

  @override
  String get oAnyCharge => 'Any';

  @override
  String get oManualOnly => 'Manually only';

  @override
  String get oOff => 'Off';

  @override
  String get oNeverPurge => 'Never empty';

  @override
  String get oNoExpiry => 'No expiry';

  @override
  String get oImmediately => 'Immediately';

  @override
  String get oHourly => 'Hourly';

  @override
  String get oDaily => 'Daily';

  @override
  String get oWeekly => 'Weekly';

  @override
  String get oMonthly => 'Monthly';

  @override
  String get oManual => 'Manually';

  @override
  String get sThemeMode => 'Mode';

  @override
  String get sTheme => 'Color theme';

  @override
  String get dTheme => 'Mnemosyne and the nine Muses';

  @override
  String get sDynamicColor => 'Wallpaper colors';

  @override
  String get dDynamicColor => 'Material You, Android 12 and later';

  @override
  String get sAmoled => 'Pure black background';

  @override
  String get dAmoled => 'For AMOLED screens in dark mode';

  @override
  String get sTextScale => 'Text size';

  @override
  String get dTextScale => 'On top of the system font size';

  @override
  String get sDensity => 'Interface density';

  @override
  String get sLanguage => 'Language';

  @override
  String get sDateFormat => 'Date format';

  @override
  String get sSizeUnits => 'Size units';

  @override
  String get sShowExtensions => 'Show file extensions';

  @override
  String get sAnimations => 'Animations';

  @override
  String get dAnimations =>
      'Also turned off by the system “reduce motion” setting';

  @override
  String get sStartSection => 'Start section';

  @override
  String get sTabsLayout => 'Tab order and visibility';

  @override
  String get sFilesView => 'Default file view';

  @override
  String get sViewPerFolder => 'Remember the view per folder';

  @override
  String get sSort => 'Sorting';

  @override
  String get sFoldersFirst => 'Folders first';

  @override
  String get sPhotoColumns => 'Photo grid columns';

  @override
  String get sDetailsPanel => 'Details panel';

  @override
  String get sConfirmActions => 'Confirm actions';

  @override
  String get sFeedGrouping => 'Feed grouping';

  @override
  String get sShowNotUploaded => 'Show photos not yet uploaded';

  @override
  String get sMemories => 'Memories';

  @override
  String get sPlacesMap => 'Places map';

  @override
  String get sAutoplayVideo => 'Autoplay videos';

  @override
  String get sLivePhotos => 'Live photos';

  @override
  String get sSlideshowInterval => 'Slideshow interval';

  @override
  String get sSlideshowOrder => 'Slideshow order';

  @override
  String get sSlideshowTransition => 'Slideshow transitions';

  @override
  String get sPhotoFrame => 'Photo frame mode';

  @override
  String get sMemoryWidgetLocked => '“Memory of the day” widget while locked';

  @override
  String get dMemoryWidgetLocked => 'What to show while Mnemos is locked';

  @override
  String get sBackupEnabled => 'Back up photos and videos';

  @override
  String get sBackupFolders => 'Folders';

  @override
  String get sBackupNetwork => 'Network';

  @override
  String get sBackupMobileLimit => 'Monthly mobile data limit';

  @override
  String get sBackupChargingOnly => 'Only while charging';

  @override
  String get sBackupMinBattery => 'Minimum battery level';

  @override
  String get sBackupVideoWifiOnly => 'Videos over Wi-Fi only';

  @override
  String get sBackupMaxFile => 'File size limit';

  @override
  String get sSyncNow => 'Sync now';

  @override
  String get dSyncNow => 'Ignores the network and charging limits';

  @override
  String get sOfferTile => 'Add a quick settings tile';

  @override
  String get sDeviceBackupContacts => 'Contacts';

  @override
  String get sDeviceBackupSms => 'SMS';

  @override
  String get sDeviceBackupCalls => 'Call log';

  @override
  String get sDeviceBackupCalendar => 'Calendar';

  @override
  String get sDeviceBackupDocuments => 'Documents';

  @override
  String get sSchedule => 'Schedule';

  @override
  String get sDeviceBackupVersions => 'Versions to keep';

  @override
  String get sPcBackupFolders => 'Folders';

  @override
  String get sPcBackupExcludes => 'Exclusions';

  @override
  String get dPcBackupExcludes => 'Masks, for example *.tmp';

  @override
  String get sSendToMenu => '“Send to Mnemos” menu item';

  @override
  String get sParallelTransfers => 'Parallel transfers';

  @override
  String get dParallelTransfers => 'More is faster but risks Telegram limits';

  @override
  String get sUploadSpeedLimit => 'Upload speed limit';

  @override
  String get sDownloadSpeedLimit => 'Download speed limit';

  @override
  String get sProxy => 'Proxy';

  @override
  String get sCautionMode => 'Caution mode';

  @override
  String get dCautionMode => 'Gentle: one transfer and pauses between requests';

  @override
  String get sRetries => 'Retries on error';

  @override
  String get sDownloadFolder => 'Download folder';

  @override
  String get sAskSaveLocation => 'Ask where to save';

  @override
  String get sThumbCache => 'Thumbnail cache limit';

  @override
  String get sFileCache => 'File cache limit';

  @override
  String get sCacheLocation => 'Cache location';

  @override
  String get sOfflineFiles => 'Offline files';

  @override
  String get sClearCache => 'Clear cache';

  @override
  String get sFreeSpaceRules => '“Free up space” rules';

  @override
  String get sAutoCleanupRules => 'Auto-cleanup rules';

  @override
  String get dAutoCleanupRules => 'No rules by default';

  @override
  String get sLinkExpiry => 'Default link expiry';

  @override
  String get sOfferLinkPassword => 'Suggest a link password';

  @override
  String get sLiveFoldersDefault => 'Live folders by default';

  @override
  String get sWarnSharedFolderAdd => 'Warn when adding to a shared folder';

  @override
  String get sShowSenderName => 'Show the sender by name';

  @override
  String get sStripGeo => 'Remove location data';

  @override
  String get sRecreateShareChannel => 'Recreate the sharing channel';

  @override
  String get sReceivedMute => 'Received links: mute notifications';

  @override
  String get sReceivedArchive => 'Received links: archive the chat';

  @override
  String get sReceivedMarkRead => 'Received links: mark as read';

  @override
  String get sReceivedExcludeFolders =>
      'Received links: exclude from unread folders';

  @override
  String get sLeaveAfterDownload => 'Leave the channel after downloading';

  @override
  String get sAskBeforeJoin => 'Ask before joining';

  @override
  String get sTrashDays => 'Keep in trash';

  @override
  String get dTrashDays => 'Shared by all devices of the storage';

  @override
  String get sLetheCaption => '“Lethe” caption';

  @override
  String get sEmptyTrash => 'Empty trash';

  @override
  String get sAppLock => 'App lock';

  @override
  String get dAppLock => 'PIN, app password, biometrics';

  @override
  String get sProfileLock => 'Profile lock';

  @override
  String get dProfileLock => 'Including strict mode with the storage password';

  @override
  String get sAutoLock => 'Auto-lock';

  @override
  String get sLockOnScreenOff => 'Lock when the screen locks';

  @override
  String get sWipeAfterFailures => 'Erase local data after failed attempts';

  @override
  String get dWipeAfterFailures =>
      'On a PC it does not protect against someone who copied the app folder beforehand. Data in Telegram is not affected. Changes not yet sent to Telegram are lost.';

  @override
  String get sWipeAttempts => 'Number of attempts';

  @override
  String get sHideNamesWhenLocked =>
      'Hide file names in notifications while locked';

  @override
  String get sSecureScreen => 'Block screenshots everywhere';

  @override
  String get dSecureScreen =>
      'Recovery key and lock screens are always blocked. This blocks every screen';

  @override
  String get sHiddenFolder => 'Hidden folder';

  @override
  String get sPadSizes => 'File size padding';

  @override
  String get dPadSizes =>
      'Hides exact file sizes from Telegram at the cost of extra traffic';

  @override
  String get sChangePassword => 'Change the storage password';

  @override
  String get sNewRecoveryKey => 'Create a new recovery key';

  @override
  String get dNewRecoveryKey =>
      'The old one cannot be shown: it is not stored anywhere';

  @override
  String get sRotateMainKey => 'Change the main key';

  @override
  String get dRotateMainKey =>
      'With full re-encryption; finishes no earlier than in ~30 days';

  @override
  String get sEndOtherSessions => 'End sessions on other devices';

  @override
  String get sProfilesList => 'Profiles';

  @override
  String get sDefaultProfile => 'Default profile';

  @override
  String get sBackupProfilePriority => 'Profile priority for backup';

  @override
  String get sAccountAndChannel => 'Account and channel';

  @override
  String get sCustomApiId => 'Own api_id';

  @override
  String get sAccountTtl => 'Account self-destruct period';

  @override
  String get dAccountTtl =>
      'Telegram deletes an account that is not used for a long time';

  @override
  String get sMirrorAccount => 'Mirror in a second account';

  @override
  String get dMirrorAccount =>
      'A copy of the storage in case the account is banned';

  @override
  String get sSaveFromTelegram => 'Save from Telegram';

  @override
  String get sLogOut => 'Log out';

  @override
  String get sDevicesList => 'Devices';

  @override
  String get dDevicesList => 'When each one was last online';

  @override
  String get sLostDevice => 'Lost or stolen';

  @override
  String get dLostDevice => 'Disconnect a device from the storage';

  @override
  String get sSendToDevices => '“Send to phone / PC”';

  @override
  String get sConflicts => 'Edit conflicts';

  @override
  String get dConflicts => 'When a file is changed on two devices';

  @override
  String get sSyncSettings => 'Sync settings';

  @override
  String get dSyncSettings =>
      'Theme, language and profile settings on all devices';

  @override
  String get sNotifyBackupProgress => 'Backup progress';

  @override
  String get sNotifyDone => 'Completion';

  @override
  String get sNotifyErrors => 'Errors';

  @override
  String get sNotifyShared => 'New shared files';

  @override
  String get sQuietHours => 'Quiet hours';

  @override
  String get sQuietFrom => 'From';

  @override
  String get sQuietTo => 'To';

  @override
  String get sCloseToTray => 'Close to tray';

  @override
  String get sAutostart => 'Start with the system';

  @override
  String get sStartMinimized => 'Start minimized';

  @override
  String get sHotkeys => 'Keyboard shortcuts';

  @override
  String get dHotkeys => 'Work with any keyboard layout';

  @override
  String get sCommandPalette => 'Command palette (Ctrl+K)';

  @override
  String get sWebdav => 'Local WebDAV';

  @override
  String get dWebdav => 'Only for this computer (127.0.0.1)';

  @override
  String get sWebdavPort => 'WebDAV port';

  @override
  String get sWebdavPassword => 'WebDAV password';

  @override
  String get sExportAll => 'Export everything';

  @override
  String get sExportReminder => 'Export reminder';

  @override
  String get sIntegrityEvery => 'Integrity check';

  @override
  String get dIntegrityEvery =>
      'Sampled, in the maintenance window (charging and Wi-Fi)';

  @override
  String get sIntegritySample => 'Check size';

  @override
  String get sRecoveryKeyReminder => 'Recovery key reminder';

  @override
  String get sRebuildIndex => 'Rebuild the index';

  @override
  String get sCompactYearly => 'Compact history once a year';

  @override
  String get dCompactYearly => 'Automatically, once all devices have caught up';

  @override
  String get sCompactNow => 'Compact history now';

  @override
  String get sDiskMirror => 'Mirror on a disk or NAS';

  @override
  String get dDiskMirror => 'An encrypted copy of the storage in a folder';

  @override
  String get sImportTakeout => 'Import from Google Takeout';

  @override
  String get sImportFolder => 'Import a folder';

  @override
  String get sActionLog => 'Action log';

  @override
  String get sStatistics => 'Statistics';

  @override
  String get sSettingsExport => 'Export settings';

  @override
  String get sSettingsImport => 'Import settings';

  @override
  String get sSettingsReset => 'Reset settings';

  @override
  String get dSettingsReset => 'Restore the default values';

  @override
  String get sAlwaysOnline => 'Always online';

  @override
  String get dAlwaysOnline => 'Instant sync at the cost of battery';

  @override
  String get sBgSyncInterval => 'Background sync interval';

  @override
  String get dBgSyncInterval =>
      'Without “Always online” Mnemos wakes up only this often';

  @override
  String get sRoamingPause => 'Pause while roaming';

  @override
  String get sHeavyOnChargerWifi =>
      'Heavy maintenance only on charger and Wi-Fi';

  @override
  String get dHeavyOnChargerWifi => 'Turning this off is not recommended';

  @override
  String get sCostWarnings => 'Warn about battery and data use';

  @override
  String get sResetDontAsk => 'Reset “don’t ask again”';

  @override
  String get askAgainDone => 'Mnemos will warn you again';

  @override
  String get cwDontAsk => 'Don’t ask again';

  @override
  String get cwAlwaysTitle => 'Turn on “Always online”?';

  @override
  String get cwAlwaysBody =>
      'Changes from your other devices will arrive at once, even while Mnemos is in the background.';

  @override
  String get cwAlwaysBattery => 'Uses battery';

  @override
  String get cwAlwaysTraffic => 'Uses data, mobile data too';

  @override
  String get cwAlwaysNotification =>
      'A permanent notification. Swipe Mnemos away from recent apps and the connection ends';

  @override
  String get cwTurnOn => 'Turn on';

  @override
  String get alwaysOnlineNotification => 'Changes arrive at once';

  @override
  String get sDiagLogSize => 'Error log size';

  @override
  String get sReportBug => 'Report a problem';

  @override
  String get dReportBug =>
      'You will see the whole report; Mnemos sends nothing by itself';

  @override
  String get sOfferReportAfterCrash => 'Offer a report after a crash';

  @override
  String get reportNote =>
      'Mnemos sends nothing by itself. Save the report or copy it and attach it to your issue on GitHub.';

  @override
  String get reportOpenIssues => 'Open the issues page on GitHub';

  @override
  String get reportIssuesFailed =>
      'Couldn\'t open the page, so the link was copied';

  @override
  String get reportSteps => 'What you did before the error';

  @override
  String get reportStepsHelp => 'This text goes into the report as it is';

  @override
  String get reportContent => 'Report contents';

  @override
  String get reportContentNote =>
      'Below is everything that goes into the file.';

  @override
  String get reportSave => 'Save file';

  @override
  String get reportCopy => 'Copy text';

  @override
  String get reportSaved => 'Report saved';

  @override
  String get reportNotSaved => 'Couldn\'t save the report';

  @override
  String get reportCopied => 'Report copied';

  @override
  String get bannersNext => 'Next notice';

  @override
  String get crashOfferText =>
      'Last time Mnemos ran into an error. Look at the report?';

  @override
  String get crashOfferView => 'View report';

  @override
  String get crashOfferLater => 'Not now';

  @override
  String get sCheckUpdates => 'Check for updates';

  @override
  String get dCheckUpdates =>
      'The request to GitHub reveals your IP address to GitHub';

  @override
  String get sUpdateChannel => 'Update channel';

  @override
  String get sCheckUpdatesNow => 'Check now';

  @override
  String get settingsSearch => 'Search settings';

  @override
  String get settingsNothingFound => 'Nothing found';

  @override
  String get settingsSoon => 'soon';

  @override
  String get settingsChangeFailed => 'Could not change the setting';

  @override
  String get settingsSaveFailed =>
      'Could not save settings on this device. Changes apply until restart; the next change will try to save them again.';

  @override
  String get settingsNeedsStorage => 'Available once a storage is connected';

  @override
  String get settingsSynced => 'Synced';

  @override
  String settingsDependsOn(String name) {
    return 'Depends on “$name”';
  }

  @override
  String get settingsFoldersNone => 'None selected';

  @override
  String settingsFoldersCount(int count) {
    return 'Selected: $count';
  }

  @override
  String get settingsExportTitle => 'Export settings';

  @override
  String get settingsExportCopy => 'Copy';

  @override
  String get settingsExportSave => 'Save file';

  @override
  String get settingsExportCopied => 'Copied';

  @override
  String get settingsExportSaved => 'File saved';

  @override
  String get settingsExportNotSaved =>
      'Could not save the file. Choose another place or copy the text';

  @override
  String get settingsImportTitle => 'Import settings';

  @override
  String get settingsImportPaste => 'Paste JSON or open a file';

  @override
  String get settingsImportOpen => 'Open file';

  @override
  String get settingsImportApply => 'Import';

  @override
  String settingsImportDone(int applied, int skipped) {
    return 'Applied: $applied. Skipped: $skipped';
  }

  @override
  String get settingsImportBad => 'This is not a Mnemos settings file';

  @override
  String get settingsResetTitle => 'Reset all settings?';

  @override
  String get settingsResetBody =>
      'Settings of this device return to defaults. Synced settings also change on other devices.';

  @override
  String get settingsResetDone => 'Settings reset';

  @override
  String get settingsReset => 'Reset';

  @override
  String get cancel => 'Cancel';

  @override
  String get close => 'Close';

  @override
  String get soonMessage => 'Coming in a later version';

  @override
  String get themePickerTitle => 'Color theme';

  @override
  String get themeSelected => 'Selected';

  @override
  String get previewFolder => 'Folder';

  @override
  String get previewFile => 'Document.pdf';

  @override
  String get hotkeysTitle => 'Keyboard shortcuts';

  @override
  String get hotkeysNote =>
      'Shortcuts work with any keyboard layout. Changing them comes in a later version.';

  @override
  String get hkGoPhotos => 'Go to Photos';

  @override
  String get hkGoFiles => 'Go to Files';

  @override
  String get hkGoTransfers => 'Go to Transfers';

  @override
  String get hkGoShared => 'Go to Shared';

  @override
  String get hkSettings => 'Open settings';

  @override
  String get hkSearch => 'Search';

  @override
  String get hkCopy => 'Copy';

  @override
  String get hkCut => 'Cut';

  @override
  String get hkPaste => 'Paste';

  @override
  String get hkSelectAll => 'Select all';

  @override
  String get hkUndo => 'Undo';

  @override
  String get hkRedo => 'Redo';

  @override
  String get aboutVersion => 'Version';

  @override
  String get aboutTagline =>
      'Encrypted files and photos in your own Telegram channel';

  @override
  String get aboutTelegramApi => 'Mnemos uses the Telegram API';

  @override
  String get aboutNotOfficial =>
      'An unofficial app, not affiliated with Telegram';

  @override
  String get aboutComponents => 'Components';

  @override
  String get aboutLicenses => 'Licenses';

  @override
  String get aboutLicense => 'Mnemos license: GPL-3.0';

  @override
  String get licensesMnemos =>
      'Free software: you may run, study, change and share it under the GNU GPL version 3';

  @override
  String get licensesNative => 'Built-in libraries';

  @override
  String get licensesData => 'Data and fonts';

  @override
  String get licensesPackages => 'Dart and Flutter packages';

  @override
  String licensesCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count license texts',
      one: '$count license text',
    );
    return '$_temp0';
  }

  @override
  String get licensesLoading => 'Loading licenses…';

  @override
  String get licensesError => 'Could not read the licenses';

  @override
  String aboutTapsLeft(int count) {
    return '$count more…';
  }

  @override
  String get componentsChecking => 'Checking…';

  @override
  String get componentsNotFound => 'not found';

  @override
  String get componentsOk => 'ok';

  @override
  String get componentsError => 'error';

  @override
  String get componentsCrypto => 'Encryption';

  @override
  String get componentsTdlibClient => 'TDLib client';

  @override
  String get sRestrictionRecheck => 'Account restriction recheck';

  @override
  String get dRestrictionRecheck =>
      'If Telegram restricts the account, Mnemos checks whether the restriction is lifted no more often than this, and only while it is online anyway';

  @override
  String get accSpamTitle => 'Telegram restricted the account';

  @override
  String get accSpamWhat =>
      'Telegram found the account suspicious and does not let it post. New files and changes wait on this device and will not be lost.';

  @override
  String get accFrozenTitle => 'Telegram froze the account';

  @override
  String get accFrozenWhat =>
      'A frozen account can only view. New files and changes wait on this device and will not be lost.';

  @override
  String get accGoneTitle => 'The Telegram account is unavailable';

  @override
  String get accGoneWhat =>
      'Telegram banned or deleted the account. The storage in it cannot be opened any more.';

  @override
  String get accSessionTitle => 'The Telegram session has ended';

  @override
  String get accSessionWhat =>
      'The Mnemos session in Telegram was closed, for example from another device.';

  @override
  String get accWorksLabel => 'What still works';

  @override
  String accSpamWorks(String hours) {
    return 'Viewing and downloading. Every $hours Mnemos carefully checks whether the restriction is lifted and then sends everything that waits by itself.';
  }

  @override
  String get accFrozenWorks =>
      'Viewing and downloading, while Telegram allows them. Once the freeze is lifted, Mnemos sends everything that waits by itself.';

  @override
  String get accGoneWorks =>
      'Files already saved on the device stay where they are.';

  @override
  String get accSessionWorks =>
      'Data on the device and in the channel are not affected.';

  @override
  String get accTodoLabel => 'What to do';

  @override
  String get accSpamTodo =>
      'Check the status with the official @SpamBot in Telegram. If the restriction is a mistake, appeal there. It often goes away by itself in a few days. Do not create new accounts or repeat actions: that makes it last longer.';

  @override
  String get accFrozenTodo =>
      'Appeal in Telegram, with the link below or through @SpamBot. Without an appeal Telegram may delete the account: save what matters to a disk (export or a disk mirror).';

  @override
  String get accGoneTodo =>
      'Restore the storage from a mirror if you set one up. Telegram support can tell the reason.';

  @override
  String get accSessionTodo =>
      'Log in to Telegram again. The storage opens where it left off.';

  @override
  String get accCopyAppeal => 'Copy the appeal link';

  @override
  String get accCopySpamBot => 'Copy the @SpamBot link';

  @override
  String get accCopied => 'Link copied';

  @override
  String get accDetails => 'Details';

  @override
  String get accLoginAgain => 'Log in again';

  @override
  String get accOtherAccount => 'This is a different Telegram account.';

  @override
  String get sMouseBackForward => 'Mouse back and forward buttons';

  @override
  String get dMouseBackForward =>
      'Go back and forward through your history, like in a browser';

  @override
  String get sRotateScreen => 'Screen rotation';

  @override
  String get dRotateScreen => 'Rotate the interface with the phone';

  @override
  String get accOpenSpamBot => 'Open @SpamBot';

  @override
  String get accOpenAppeal => 'Appeal';

  @override
  String get accOpenFailed => 'Couldn\'t open the link, so it was copied';

  @override
  String accBannerOfProfile(String profile, String title) {
    return '$profile: $title';
  }

  @override
  String get frNoTelegram =>
      'This build has no Telegram keys; logging in is not possible.';

  @override
  String get frWelcomeTitle => 'Welcome to Mnemos';

  @override
  String get frWelcomeText =>
      'Mnemos keeps your files and photos in a private channel of your Telegram account, encrypted. Only you have the key.';

  @override
  String get frStart => 'Start';

  @override
  String get frNext => 'Next';

  @override
  String get frBack => 'Back';

  @override
  String get frCancel => 'Cancel';

  @override
  String get frCancelTitle => 'Cancel the setup?';

  @override
  String get frCancelText =>
      'Mnemos logs out of the account on this device and removes everything started.';

  @override
  String get frStay => 'Stay';

  @override
  String get frPhoneTitle => 'Log in to Telegram';

  @override
  String get frPhoneText =>
      'Enter the phone number of your Telegram account in international format. The code comes in Telegram or by SMS.';

  @override
  String get frPhone => 'Phone number';

  @override
  String get frCodeTitle => 'Confirmation code';

  @override
  String get frCodeInTelegram =>
      'The code was sent to Telegram on your other device.';

  @override
  String get frCodeBySms => 'The code was sent by SMS.';

  @override
  String get frCodeByCall => 'The code comes in a phone call.';

  @override
  String get frCodeOther => 'The code was sent.';

  @override
  String get frCode => 'Code';

  @override
  String get frResend => 'Send the code another way';

  @override
  String get frTwoFaTitle => 'Cloud password';

  @override
  String get frTwoFaText =>
      'Two-step verification is on for this account. Enter your Telegram cloud password (not the Mnemos password).';

  @override
  String get frTwoFa => 'Cloud password';

  @override
  String frHint(String hint) {
    return 'Hint: $hint';
  }

  @override
  String get frQrTitle => 'Log in with a QR code';

  @override
  String get frQrLabel => 'QR code to log in to Telegram';

  @override
  String get frNoAccountTitle => 'No account';

  @override
  String get frNoAccountText =>
      'There is no Telegram account with this number. Sign up in the official Telegram app and come back.';

  @override
  String get frOfficialTitle => 'The official app is needed';

  @override
  String get frOfficialText =>
      'Telegram asks to confirm an email address. Do it in the official Telegram app and log in again.';

  @override
  String get frCheckFailedTitle => 'No connection to Telegram';

  @override
  String get frRetry => 'Retry';

  @override
  String get frRefusedTitle => 'This account cannot be used';

  @override
  String get frRefusedText =>
      'This build does not work with this account. The session on this device was removed.';

  @override
  String get frBadPhone => 'Invalid number.';

  @override
  String get frBadCode => 'Wrong code.';

  @override
  String get frCodeExpired => 'The code expired; ask for a new one.';

  @override
  String get frPhoneBanned => 'This number is banned in Telegram.';

  @override
  String get frNetwork =>
      'No connection to Telegram. Check the network and retry.';

  @override
  String get frOther => 'Something went wrong. Try again later.';

  @override
  String get frSecurityTitle => 'Account security';

  @override
  String frTtlText(int days) {
    return 'Telegram deletes the account after $days days without a login. The storage goes with it.';
  }

  @override
  String get frTtlLengthen => 'Lengthen to the maximum';

  @override
  String get frTwoFaOn =>
      'The cloud password is on: a code alone is not enough to log in.';

  @override
  String get frTwoFaOff =>
      'There is no cloud password. We suggest turning it on in Telegram: Settings → Privacy → Two-Step Verification.';

  @override
  String get frStoragesTitle => 'Storage';

  @override
  String get frStoragesNone =>
      'The account has no Mnemos storage. Let\'s create one.';

  @override
  String get frStorageFound => 'Mnemos storage';

  @override
  String get frStorageUnfinished => 'Unfinished storage: its creation stopped';

  @override
  String get frConnect => 'Connect';

  @override
  String get frFinish => 'Finish';

  @override
  String get frDelete => 'Delete';

  @override
  String get frDeleteTitle => 'Delete the channel?';

  @override
  String frDeleteText(String title) {
    return 'The channel «$title» will be deleted from Telegram. It holds no files, only the Mnemos notice.';
  }

  @override
  String get frCreateNew => 'Create a new storage';

  @override
  String get frCannotCreate =>
      'Telegram does not let this account create a channel. Create an empty private channel in the official Telegram app and pick it below.';

  @override
  String get frRestrictedText => 'Empty channels you own or administer:';

  @override
  String get frChannelUnfit =>
      'The channel does not fit: turn off auto-delete and restricted content, allow posting, editing and deleting.';

  @override
  String get frChannelNotEmpty =>
      'The channel already has messages. An empty channel is needed.';

  @override
  String get frChannelEmpty => 'Fits';

  @override
  String get frNotOwner =>
      'Fits, but another account owns it and can delete it.';

  @override
  String get frUse => 'Pick';

  @override
  String get frRefresh => 'Refresh';

  @override
  String get frPasswordTitle => 'Storage password';

  @override
  String frPasswordText(int min) {
    return 'The password encrypts the storage keys. Every new device needs it. At least $min characters; a long phrase of words is stronger than a short complex password.';
  }

  @override
  String get frPassword => 'Password';

  @override
  String get frPasswordAgain => 'Password again';

  @override
  String get frPasswordsDiffer => 'The passwords differ.';

  @override
  String get frShow => 'Show';

  @override
  String get frHide => 'Hide';

  @override
  String get frSuggest => 'Suggest a phrase';

  @override
  String frStrength(String level) {
    return 'Strength: $level';
  }

  @override
  String get frStrength0 => 'very weak';

  @override
  String get frStrength1 => 'weak';

  @override
  String get frStrength2 => 'fair';

  @override
  String get frStrength3 => 'good';

  @override
  String get frStrength4 => 'strong';

  @override
  String get frKeyTitle => 'Recovery key';

  @override
  String get frKeyText =>
      'If you forget the password, only these 24 words open the storage. Write them on paper or keep them somewhere safe. Once the storage is made, the key is not shown again.';

  @override
  String get frKeyQrLabel => 'QR code of the recovery key';

  @override
  String get frKeySave => 'Save to a file';

  @override
  String get frKeyCopy => 'Copy';

  @override
  String get frKeyWritten => 'Key written down';

  @override
  String get frKeyFileHeader => 'Mnemos recovery key. Keep it secret.';

  @override
  String get frVerifyTitle => 'Check the key';

  @override
  String get frVerifyText => 'Type two words of the key you wrote down.';

  @override
  String frWordNo(int n) {
    return 'Word $n';
  }

  @override
  String get frWrongWords =>
      'The words do not match. Check the key you wrote down.';

  @override
  String get frCreate => 'Create the storage';

  @override
  String get frUnlockTitle => 'Connect to the storage';

  @override
  String get frKeyWords => 'Recovery key';

  @override
  String get frKeyWordsHint => '24 words separated by spaces';

  @override
  String get frWrongPassword => 'Wrong password.';

  @override
  String get frWrongRecoveryKey =>
      'The words make a valid key, but for another storage.';

  @override
  String get frWorking => 'Preparing the storage…';

  @override
  String get frBackupTitle => 'Photo backup';

  @override
  String get frBackupText =>
      'Back up photos and videos from this device to the storage? Folders and network can be set in the settings.';

  @override
  String get frMirrorTitle => 'Mirror';

  @override
  String get frMirrorText =>
      'A mirror is a second copy of the storage on a disk or in a second Telegram account, in case the account is lost. Set up a mirror?';

  @override
  String get frYes => 'Yes';

  @override
  String get frLater => 'Later';

  @override
  String get sFirstRunBackup => 'First-run answer: photo backup';

  @override
  String get sFirstRunMirror => 'First-run answer: mirror';

  @override
  String get oFirstRunAsk => 'not asked';

  @override
  String get oFirstRunYes => 'yes';

  @override
  String get oFirstRunLater => 'later';

  @override
  String get frOpenFailed => 'The storage could not be opened on this device.';

  @override
  String get frSessionLost =>
      'The Telegram session on this device has ended. A new login is needed.';

  @override
  String get frWelcomeRisks =>
      'Mnemos uses the Telegram API and logs in to your account as one more device. Telegram may restrict or delete an account, so:\n• a separate account for Mnemos is better;\n• Mnemos must not be the only copy of important data.';

  @override
  String get frKeyFileWarning =>
      'If you save the key to a file, move it to a USB stick or another safe place and delete it from this device.';

  @override
  String get frKeySaveFailed => 'The file could not be saved.';

  @override
  String get frKeyPrint => 'Print or PDF';

  @override
  String get frKeyPrintFailed => 'Could not open printing.';

  @override
  String get frKeyPrintWarning =>
      'If you save the key as a PDF, move the file to a USB drive or another safe place and delete it from the phone.';

  @override
  String get lkTitle => 'Mnemos is locked';

  @override
  String get lkPin => 'PIN';

  @override
  String get lkPassword => 'App password';

  @override
  String get lkUnlock => 'Unlock';

  @override
  String lkWrong(int count) {
    return 'Wrong. Wrong tries in a row: $count';
  }

  @override
  String lkWait(String time) {
    return 'Too many wrong tries. Next try in $time';
  }

  @override
  String lkWipeWarning(int count) {
    return 'Wrong tries left before the data on this device are wiped: $count';
  }

  @override
  String get lkWiped =>
      'After the wrong tries, the data on this device were wiped. The data in Telegram are intact: log in again with the storage password.';

  @override
  String get lkForgot => 'Forgot the PIN or password?';

  @override
  String get lkForgotTitle => 'Reset with the storage password';

  @override
  String lkForgotText(String name) {
    return 'Enter the storage password of the profile «$name». The forgotten PIN or password is removed, and you can set a new one at once.';
  }

  @override
  String get lkStoragePassword => 'Storage password';

  @override
  String get lkForgotWrong => 'The storage password is wrong.';

  @override
  String get lkForgotUnavailable =>
      'The profile is not open yet: it needs a connection to Telegram. Try again a bit later.';

  @override
  String get lkChecking => 'Checking…';

  @override
  String get lkReset => 'Reset';

  @override
  String get hkLock => 'Lock';

  @override
  String get alOff => 'The lock is off. Mnemos opens without a PIN.';

  @override
  String get alOnPin => 'On: PIN';

  @override
  String get alOnPassword => 'On: app password';

  @override
  String get alSetPin => 'Set a PIN';

  @override
  String get alSetPassword => 'Set an app password';

  @override
  String get alChange => 'Change';

  @override
  String get alRemove => 'Turn the lock off';

  @override
  String get alLockNow => 'Lock now';

  @override
  String get alPinRule => '6–12 digits';

  @override
  String get alPasswordRule => 'At least 8 characters';

  @override
  String get alRepeat => 'Again';

  @override
  String get alMismatch => 'Does not match';

  @override
  String get alBackgroundNote =>
      'The lock closes the interface. The keys stay in the system key store, so background backup goes on while the app is locked.';

  @override
  String get alSaving => 'Saving…';

  @override
  String get wpTitle => 'Wipe the data after wrong tries?';

  @override
  String wpBody(int count) {
    return 'After $count wrong tries in a row, Mnemos logs out of Telegram and wipes the databases, cache, keys and sessions of all profiles from this device.\n\nOn a PC this does not protect against someone who copied the app folder beforehand.';
  }

  @override
  String get wpConfirm => 'To turn it on, enter the PIN or app password';

  @override
  String get wpTurnOn => 'Turn wiping on';

  @override
  String get wpWrong => 'Wrong.';

  @override
  String get wpNeedsLock =>
      'Turn the app lock on first: wiping works only on a wrong PIN or password.';

  @override
  String get frProtectTitle => 'Protect the app';

  @override
  String get frProtectText =>
      'A PIN or app password keeps Mnemos closed to anyone who picks up your unlocked phone or PC. Background backup keeps working. You can also do it later in the settings.';

  @override
  String get frProtectSkip => 'Skip';

  @override
  String lkSeconds(int count) {
    return '$count s';
  }

  @override
  String get lkResetDone =>
      'The lock is off: the forgotten PIN or password is gone. Set a new one to keep Mnemos closed.';

  @override
  String get lkResetLater => 'Later, in the settings';

  @override
  String get alBio => 'Fingerprint or face';

  @override
  String get alBioText =>
      'A quick way to open Mnemos. The PIN or password stays as the fallback.';

  @override
  String get alBioNeedsLock => 'Set a PIN or an app password first.';

  @override
  String get alBioNone => 'Add a fingerprint or face in the Android settings.';

  @override
  String get alBioUnsupported =>
      'This device has no strong biometrics (class 3): a weaker one could not protect the key, so Mnemos does not use it.';

  @override
  String get alBioConfirm =>
      'Enter the PIN or password, then touch the sensor or look at the camera.';

  @override
  String get alBioPrompt => 'Turn on biometric unlock';

  @override
  String get lkBio => 'Fingerprint or face';

  @override
  String get lkBioPrompt => 'Open Mnemos';

  @override
  String get lkBioUsePin => 'Use PIN';

  @override
  String get lkBioLockout =>
      'Too many tries: the system has turned the sensor off for a while. Enter the PIN or password.';

  @override
  String get lkBioInvalidated =>
      'Biometrics is off: the fingerprints or faces in the system changed. Enter the PIN or password and turn it on again in the settings.';

  @override
  String get lkBioFailed =>
      'Biometrics did not work now. Enter the PIN or password.';

  @override
  String get sIdleLock => 'Lock when idle';

  @override
  String get dIdleLock => 'After this many minutes without mouse or keyboard';

  @override
  String get oDontLock => 'Never lock';

  @override
  String lkRetryLeft(int count, String time) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count tries',
      one: '$count try',
    );
    return 'Try again in $time · $_temp0 left before the wipe';
  }

  @override
  String lkRetryLast(String time) {
    return 'Try again in $time · this is the last try before the wipe. One more mistake and Mnemos logs out of Telegram and wipes the data on this device. Your files in Telegram stay.';
  }

  @override
  String get wpRisk =>
      'Your files in Telegram are not affected: log in again with the storage password to get them back. Without the storage password or the recovery key there is no way to get them back.';

  @override
  String get frPhaseIntro => 'Getting started';

  @override
  String get frPhaseLogin => 'Telegram login';

  @override
  String frPhaseStorage(int step, int count) {
    return 'Storage · $step of $count';
  }

  @override
  String get frPhaseSetup => 'Setup · can be skipped';

  @override
  String get frFinishLater => 'Finish later';

  @override
  String get frLaterTitle => 'Finish later?';

  @override
  String get frLaterText =>
      'The storage is created and works. What you skip — the lock, backup, the mirror — can be set up in the settings; Mnemos will remind you about the mirror.';

  @override
  String get frLaterContinue => 'Continue setup';

  @override
  String get frLaterFinish => 'Finish';

  @override
  String get frSignedIn => 'Signed in';

  @override
  String get frHowItWorks => 'How it works and what I risk';

  @override
  String get frHowItWorksTitle => 'How it works';

  @override
  String get frUsesApi => 'Mnemos uses the Telegram API.';

  @override
  String get frTrustCode =>
      'The code of Mnemos is open, so it can be checked: github.com/NotoBoto/mnemos.';

  @override
  String get frTrustSession =>
      'The session is kept on this device only. Mnemos has no servers of its own.';

  @override
  String get frTrustDevices =>
      'The session is shown in Telegram: «Settings → Devices». It is ended there too.';

  @override
  String get frTrustChannel =>
      'Mnemos creates one channel and writes only to it.';

  @override
  String get frReadyTitle => 'The storage is ready';

  @override
  String get frConnectedTitle => 'The storage is connected';

  @override
  String get frReadyBackup =>
      'Camera photos will be saved on Wi-Fi while charging.';

  @override
  String get frConnectedText =>
      'Files can be opened now; the list keeps loading in the background.';

  @override
  String get frDoneKeys => 'Password and recovery key';

  @override
  String get frDoneLock => 'App lock';

  @override
  String get frDoneBackup => 'Photo backup';

  @override
  String get frDoneMirror => 'Mirror';

  @override
  String frDoneLater(String what) {
    return '$what — later';
  }

  @override
  String get frOpenApp => 'Open Mnemos';

  @override
  String get frEnableBackup => 'Turn on backup';

  @override
  String get frCoinPlaceholder => 'Mnemos';

  @override
  String get frCancelChannel =>
      'The channel already created in Telegram stays: it can be finished on the next login.';

  @override
  String get frPhaseStorageOnly => 'Storage';

  @override
  String get frLoginHow => 'How to log in?';

  @override
  String get frMethodPhone => 'With the phone number';

  @override
  String get frMethodPhoneText => 'The code comes in Telegram or by SMS.';

  @override
  String get frMethodQr => 'QR code from another device';

  @override
  String get frMethodQrText =>
      'Telegram is open on a computer, a tablet or another phone.';

  @override
  String get frPhoneHint =>
      'The number with the country code, for example +44 7700 900000.';

  @override
  String get frChange => 'Change';

  @override
  String frCodeNumber(String phone) {
    return 'Number: $phone';
  }

  @override
  String get frCodeWarn =>
      'Telegram will say the code must not be shared with anyone. That is right: type it only into an app you installed yourself.';

  @override
  String get frSendSms => 'Send by SMS';

  @override
  String get frCallMe => 'Call me';

  @override
  String frSendSmsIn(String time) {
    return 'Send by SMS in $time';
  }

  @override
  String frCallMeIn(String time) {
    return 'Call in $time';
  }

  @override
  String frResendIn(String time) {
    return 'Send another way in $time';
  }

  @override
  String get frWaitTitle => 'Too many attempts.';

  @override
  String get frFloodWait => 'Telegram asks to wait. Try again later.';

  @override
  String get frWaitText =>
      'Telegram does not take attempts for this number for a while. Trying before the pause ends only makes it longer, so Mnemos waits.';

  @override
  String frWaitCodeAt(String time) {
    return 'You can enter the code at $time';
  }

  @override
  String frWaitAt(String time) {
    return 'You can try again at $time';
  }

  @override
  String frWaitLeft(String left) {
    return 'in $left · you can close the app and come back';
  }

  @override
  String get frTwoFaProtocol =>
      'The password is checked by Telegram\'s protocol and is never sent in the clear.';

  @override
  String get frTwoFaForgot => 'Forgot the password?';

  @override
  String get frForgotTitle => 'Forgot the cloud password?';

  @override
  String get frForgotEmail =>
      'The cloud password is reset in the official Telegram app: «Forgot password?» on its cloud password screen. The reset code goes to the recovery e-mail of the account.';

  @override
  String get frForgotNoEmail =>
      'The cloud password can be reset only in the official Telegram app: «Forgot password?» on its cloud password screen.';

  @override
  String get frForgotRisk =>
      'Without a recovery e-mail the account is out of reach for several days after the reset.';

  @override
  String get frUnderstood => 'Got it';

  @override
  String get frQrScanned =>
      'The code was scanned; Telegram confirmed the device.';

  @override
  String get frQrFrom => 'On another device where Telegram is open:';

  @override
  String get frQrStep1 => 'Open Telegram on the other device.';

  @override
  String get frQrStep2 => 'Open «Settings → Devices».';

  @override
  String get frQrStep3 =>
      'Tap «Link Desktop Device» and point the camera at the code.';

  @override
  String get frQrRefresh =>
      'The code changes about every 30 seconds. You confirm in your Telegram.';

  @override
  String get frOfficialNote =>
      'This happens at the first login from a new device. Mnemos never asks for the e-mail code.';

  @override
  String get frStartOver => 'Start over';

  @override
  String get frOpenTelegram => 'Open Telegram';

  @override
  String get frBannedNote =>
      'A ban can be appealed only in Telegram. Fix the number if it is wrong.';

  @override
  String get frNoAccountNote =>
      'Mnemos does not create Telegram accounts; it only logs in to existing ones.';

  @override
  String get frOtherNumber => 'Another number';

  @override
  String get frEndedTitle => 'The session was ended in Telegram';

  @override
  String get frEndedText =>
      'This device\'s login was ended in Telegram, for example in «Settings → Devices». No storage was made; start the login again.';

  @override
  String get frKeyCopied =>
      'Key copied. The clipboard is cleared in 5 minutes.';

  @override
  String frWordsCount(int count) {
    return '24 words are needed; $count typed.';
  }

  @override
  String frWordUnknown(int n, String word) {
    return 'Word $n «$word» is not in the key\'s word list.';
  }

  @override
  String frWordLooksLike(String word) {
    return 'Looks like $word';
  }

  @override
  String get frWordsChecksum =>
      'Every word is in the list, but the key does not add up. Check the order and that no word is missing or swapped for a similar one.';

  @override
  String get frCountry => 'Country';

  @override
  String get frCountryNone => 'Choose a country';

  @override
  String get frCountrySearch => 'Name or code';

  @override
  String get frCountryEmpty => 'Nothing found';

  @override
  String get secPasswordText =>
      'The password opens the storage on new devices. Changing it does not change the main key.';

  @override
  String get secLeakNote =>
      'If the password may have leaked, changing it is not enough: change the main key.';

  @override
  String get secChange => 'Change';

  @override
  String get secRestricted =>
      'Telegram has restricted the account. Key changes wait until the restriction is lifted.';

  @override
  String get secOffline =>
      'The change goes to the channel with the next sync. The old copies stay until then.';

  @override
  String get secSuperseded =>
      'The password was changed later on another device; that one stands.';

  @override
  String get secVerifyFailed =>
      'The password is already in force, but the copy of the key file in the channel could not be checked. The app will publish it again by itself and delete the old copies once it is checked. Until then the old password opens the storage too.';

  @override
  String get secVerifyFailedKey =>
      'The new key is already in force: write it down. The copy of the key file in the channel could not be checked: the app will publish it again by itself and delete the old copies once it is checked. Until then the old key opens the storage too.';

  @override
  String get secVerifyFailedFirst =>
      'The password is already in force, but the copy of the key file in the channel could not be checked. The app will publish it again by itself and delete the old copies once it is checked.';

  @override
  String get secFailed =>
      'It did not work. Check the connection and try again.';

  @override
  String get secPasswordDone => 'The storage password is changed.';

  @override
  String get secNoProfile => 'The storage is not open.';

  @override
  String get secNewKeyText =>
      'The new key replaces the old one: the old one stops working. The old key cannot be shown: it is not kept anywhere.';

  @override
  String get secNewKeyCreate => 'Create a new key';

  @override
  String get secKeyTitle => 'New recovery key';

  @override
  String get secKeyText => 'Write down the 24 words. The key is shown once.';

  @override
  String get secRotateWhat =>
      'A new main key is made and the whole storage is re-encrypted with it. It takes hours or days; breaks do not hurt.';

  @override
  String get secRotateOld =>
      'Old copies in the channel are deleted no sooner than in 30 days.';

  @override
  String get secRotateShare =>
      'Copies in the sharing channel and with recipients do not change. What was already downloaded is not protected.';

  @override
  String get secRotatePassword =>
      'The storage password, the same or a new one.';

  @override
  String get secRotateStart => 'Change the key';

  @override
  String get secRotateLost =>
      'The main key was changed earlier on another device. Log in with its password.';

  @override
  String get secRotatePending =>
      'The change is decided with the next sync. The key below is valid if it goes through.';

  @override
  String secProgress(int done, int total) {
    return 'Re-encrypted: $done of $total';
  }

  @override
  String secOldUntil(String date) {
    return 'Old copies are deleted no sooner than $date.';
  }

  @override
  String secSkipped(int count) {
    return 'Without parts in the channel: $count. The change cannot complete with them.';
  }

  @override
  String secMirrorsWait(int count) {
    return 'Mirrors waiting: $count.';
  }

  @override
  String secOldAwaiting(int count) {
    return 'Old copies waiting to be deleted: $count.';
  }

  @override
  String secHeldLastCopy(int count) {
    return 'File packs holding up the key change: $count. They have the last copies of files, Mnemos moves those under the new key first.';
  }

  @override
  String secHeldNoRow(int count) {
    return 'File packs holding up the key change: $count. Some of their files are not in the storage list yet, the integrity check settles that.';
  }

  @override
  String secHeldUnread(int count) {
    return 'File packs holding up the key change: $count. Their contents could not be read, Mnemos will try again. If that does not help, update the app.';
  }

  @override
  String get secComplete =>
      'No old copies are left. As far as this device knows, the old key no longer opens anything.';

  @override
  String get secRunning => 'Re-encryption runs while this screen is open.';

  @override
  String get secResume => 'Continue re-encryption';

  @override
  String get secGateText =>
      'To change the password and keys, enter the current storage password.';

  @override
  String get secGateUseKey => 'Forgot the password? Enter the recovery key';

  @override
  String get secGateUsePassword => 'Enter the storage password';

  @override
  String get secGateKey => 'Recovery key, 24 words';

  @override
  String get secGateCheck => 'Continue';

  @override
  String get secGateWrong => 'Wrong. Mistakes count as for the PIN.';

  @override
  String get secGateUnavailable =>
      'Could not check: the key file in the channel is not reachable. Check the connection.';

  @override
  String get secSupersededKeys =>
      'The keys were changed later on another device; that change stands.';

  @override
  String get secRotateNotVerified =>
      'The main key is changed, but the new key file is not checked in the channel yet. The old copies stay until it is.';

  @override
  String get secRotationGoing => 'A main key change is in progress.';

  @override
  String get secRotationOpen => 'Re-encryption progress';

  @override
  String get secRotationUnknown =>
      'The main key was changed. This device does not know the re-encryption progress: look on the device where the key was changed.';

  @override
  String get secNoRotation => 'The main key has not been changed.';

  @override
  String get secNewKeyConfirmTitle => 'Create a new key?';

  @override
  String get secNewKeyConfirm =>
      'The old recovery key stops working. The new one is shown once.';

  @override
  String get keysBannerNeed =>
      'The storage master key was changed on another device. Sync is stopped until the new storage password is entered.';

  @override
  String get keysBannerHeld =>
      'The storage keys were changed outside this app. The profile sends nothing until the current storage password is entered.';

  @override
  String get keysBannerAction => 'Enter password';

  @override
  String get channelPublicBanner =>
      'The channel became public: the key file is visible to everyone. Writing is stopped. Make the channel private in its Telegram settings — writing will resume by itself.';

  @override
  String get channelAutoDeleteBanner =>
      'Auto-delete is on in the channel: Telegram will erase the files. Writing is stopped. Turn off auto-delete in the channel settings in Telegram — writing will resume by itself.';

  @override
  String get channelProtectedBanner =>
      'Copy restriction is on in the channel: mirrors and saving do not work. Writing is stopped. Turn off “Restrict saving content” in the channel settings in Telegram — writing will resume by itself.';

  @override
  String get channelRightsBanner =>
      'Not enough rights in the channel: posting, editing and deleting messages are needed. Writing is stopped. Grant these rights in the channel settings in Telegram — writing will resume by itself.';

  @override
  String get channelWasPublicBanner =>
      'The channel was public: anyone could have copied the key file. If the storage password could have been guessed, change the main key: Security → “Change the main key”.';

  @override
  String get secBlockedPassword => 'The password can\'t be changed while';

  @override
  String get secBlockedRecoveryKey => 'A new recovery key can\'t be made while';

  @override
  String get secBlockedMainKey => 'The main key can\'t be changed while';

  @override
  String get secBlockedSetPassword => 'The password can\'t be set while';

  @override
  String get secBlockedPublic =>
      'the channel is public: everyone would see the new key file. Make the channel private in its Telegram settings.';

  @override
  String get secBlockedAutoDelete =>
      'auto-delete is on in the channel: Telegram would erase the new key file. Turn off auto-delete in the channel settings in Telegram.';

  @override
  String get secBlockedProtected =>
      'copy restriction is on in the channel: writing to the channel is stopped. Turn off “Restrict saving content” in the channel settings in Telegram.';

  @override
  String get secBlockedRights =>
      'there are not enough rights in the channel: the new key file can\'t be written. Grant the rights to post, edit and delete messages in the channel settings in Telegram.';

  @override
  String get keysBannerCopyStuck =>
      'The copy of the key file in the channel cannot be checked: the downloaded file differs from the one sent. The new password is in force, but the old copies are not deleted, and the old password also opens the storage. Check the connection; if that does not help, report the error.';

  @override
  String get keysBannerCopyStuckKey =>
      'The copy of the key file in the channel cannot be checked: the downloaded file differs from the one sent. The new key is in force, but the old copies are not deleted, and the old key also opens the storage. Check the connection; if that does not help, report the error.';

  @override
  String get keysBannerCopyStuckFirst =>
      'The copy of the key file in the channel cannot be checked: the downloaded file differs from the one sent. The password is in force, but the old copies are not deleted. Check the connection; if that does not help, report the error.';

  @override
  String get keysUnlockTitle => 'Storage password';

  @override
  String get keysUnlockNeedText =>
      'The storage master key was changed on another device. Enter the storage password set there, or the new recovery key. Until then this profile\'s files do not sync and background tasks wait.';

  @override
  String get keysUnlockHeldText =>
      'The storage keys were changed outside this app. If you changed the password on another device, enter the new one. If not, someone else may have replaced the keys file in the channel: change the storage password and the master key once the profile opens.';

  @override
  String get keysUnlockDone => 'Password accepted. Sync goes on.';

  @override
  String get keysUnlockNotFound =>
      'The current keys file was not found in the channel. Check the connection and retry.';

  @override
  String get pfTitle => 'Profiles';

  @override
  String pfAvatar(String name) {
    return 'Profile “$name”. Profiles';
  }

  @override
  String get pfAdd => 'Add a profile';

  @override
  String get pfAddHint => 'Another Telegram account or another storage';

  @override
  String get pfCurrent => 'Current';

  @override
  String get pfOneOpen =>
      'Only the current profile works for now. The others wait; working in parallel comes later.';

  @override
  String get pfOpening => 'Opening the profile…';

  @override
  String get frBackToApp => 'Back to the app';

  @override
  String get frAlreadyHere =>
      'This account\'s storage is already on this device. You can create another one or go back to the app.';

  @override
  String get pfBusyTitle => 'Switch the profile?';

  @override
  String pfBusyText(String name) {
    return 'Work is going on in “$name”: transfers, sync or re-encryption. It stops and goes on when you come back to this profile.';
  }

  @override
  String get pfSwitch => 'Switch';

  @override
  String frConnectChosen(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Connect $count storages',
      one: 'Connect $count storage',
    );
    return '$_temp0';
  }

  @override
  String get frChooseHint =>
      'All found storages are checked. Each becomes a profile of its own; the password is asked for each in turn.';

  @override
  String frUnlockWhich(String title, int place, int total) {
    return '“$title” — $place of $total';
  }

  @override
  String frDoneStorage(String title) {
    return '“$title”';
  }

  @override
  String frDoneFailed(String title) {
    return 'Could not log in for “$title”; connect it later';
  }

  @override
  String get frLaterHint =>
      'Storages put off are connected later: profile avatar → “Add a profile”.';

  @override
  String frConnectingOne(String title) {
    return 'Connecting “$title”…';
  }

  @override
  String get frConnectLater => 'Connect later';

  @override
  String frExtraLoginTitle(String title) {
    return 'Log in for “$title”';
  }

  @override
  String get frExtraLoginText =>
      'Each storage has a profile and a Telegram session of its own. Log in to the same account once more: Telegram\'s Devices list gets one more Mnemos entry.';

  @override
  String get frOtherAccount =>
      'That is another Telegram account. The storage is put off: connect it later with the same account.';

  @override
  String get frConnectedManyTitle => 'Storages connected';

  @override
  String pfLockedTitle(String name) {
    return 'Profile “$name” is locked';
  }

  @override
  String get pfLockedText =>
      'Strict mode: the profile key is not kept on this device. Enter this profile\'s storage password.';

  @override
  String get pfUnlock => 'Open';

  @override
  String pfStrictSection(String name) {
    return 'Profile “$name”';
  }

  @override
  String get pfStrict => 'Strict mode';

  @override
  String get pfStrictText =>
      'The profile key is not kept on this device: the storage password at every opening. While the app is locked the profile is closed and background backup stops.';

  @override
  String get pfStrictOnTitle => 'Turn strict mode on?';

  @override
  String get pfStrictOnText =>
      'The profile key is removed from this device. At every start and after the app is locked the profile asks for the storage password; it cannot be opened without a network. While the profile is closed its background backup and sync stop. Without an app lock the profile closes only at a restart or with «Lock the profile».';

  @override
  String get pfStrictOffTitle => 'Turn strict mode off?';

  @override
  String get pfStrictOffText =>
      'The profile key is kept in this device\'s key store again.';

  @override
  String get pfStorePassword => 'Storage password';

  @override
  String get pfLockNow => 'Lock the profile';

  @override
  String get pfStrictNotOpen => 'Open the profile to change strict mode.';

  @override
  String get pfUnlockNetwork =>
      'Could not open: Telegram must be reachable. Check the network and try again. This try was not counted.';

  @override
  String get pfUnlocking => 'Opening the profile';

  @override
  String get pfStrictRotating =>
      'Wait until the main key change is decided first.';

  @override
  String get secRotateStrict =>
      'The main key cannot be changed in strict mode: the new key would be kept on the device until the change is decided. Turn strict mode off in App lock, change the key, then turn it on again.';

  @override
  String get pfLock => 'Profile lock';

  @override
  String get pfLockOffText => 'Off. The profile opens with the app.';

  @override
  String get pfLockOnPin => 'On: the profile PIN';

  @override
  String get pfLockOnPassword => 'On: the profile password';

  @override
  String get pfLockStrict =>
      'In strict mode the profile is opened by the storage password anyway.';

  @override
  String pfLockChoose(String name) {
    return 'How to lock the profile «$name»?';
  }

  @override
  String get pfLockText =>
      'Asked when switching to the profile, at start and after the app is locked. The keys stay on the device, background backup goes on. Wrong tries count with the app lock\'s.';

  @override
  String get pfLockSetPassword => 'Set a profile password';

  @override
  String get pfLockPinField => 'Profile PIN';

  @override
  String get pfLockPasswordField => 'Profile password';

  @override
  String get pfLockScreenText =>
      'The profile has its own lock. Enter its PIN or password.';

  @override
  String get pfLockForgotText =>
      'Enter this profile\'s storage password: the profile lock is removed, a new one can be set in App lock.';

  @override
  String get pfLockUseOwn => 'Enter the profile PIN or password';

  @override
  String get pfLockOffTitle => 'Turn the profile lock off?';

  @override
  String get pfLockOff => 'Turn off';

  @override
  String get pfLockFailed => 'Could not save the profile lock. Try again.';

  @override
  String get frSuggestedHint =>
      'We suggested a phrase. Write it down or type your own password.';

  @override
  String get frModeTitle => 'How to set up?';

  @override
  String get frModeText =>
      'Anything you skip now can be set up later in the settings.';

  @override
  String get frModeQuick => 'Quick setup';

  @override
  String get frModeQuickText =>
      'Recommended. A password, and the storage is ready. Save the recovery key later; everything else stays default.';

  @override
  String get frModeDetailed => 'Detailed';

  @override
  String get frModeDetailedText =>
      'The recovery key now, then app protection, backup and mirror.';

  @override
  String get frVerifyLater => 'Check later';

  @override
  String get frSkipSetup => 'Skip all, set up later';

  @override
  String get frDonePassword => 'Storage password';

  @override
  String get frDoneKeyUnsaved =>
      'The recovery key is not saved: save it from the main screen';

  @override
  String get frDoneKeyUnverified =>
      'The recovery key is not checked: check it in the settings';

  @override
  String get rkUnsavedBanner =>
      'The recovery key is not saved. If you forget the storage password, your data cannot be recovered without the recovery key.';

  @override
  String rkUnsavedBannerNamed(String name) {
    return '«$name»: the recovery key is not saved. If you forget the storage password, your data cannot be recovered without the recovery key.';
  }

  @override
  String get rkSave => 'Save the key';

  @override
  String get rkUnverifiedBanner =>
      'The recovery key is not checked. Make sure it is written down without mistakes.';

  @override
  String rkUnverifiedBannerNamed(String name) {
    return '«$name»: the recovery key is not checked. Make sure it is written down without mistakes.';
  }

  @override
  String get rkCheck => 'Check';

  @override
  String get secNewKeyUnsaved =>
      'The recovery key is not saved yet. It will be made and shown once: write it down, print it or copy it.';

  @override
  String get secNewKeyShow => 'Make and show the key';

  @override
  String get sVerifyRecoveryKey => 'Check the recovery key';

  @override
  String get dVerifyRecoveryKey =>
      'Type the 24 words and make sure the key fits';

  @override
  String get secVerifyText =>
      'Type all 24 words of the recovery key, separated by spaces, or paste them. The key is checked against the storage\'s key file and is not stored anywhere.';

  @override
  String get secVerifyCheck => 'Check';

  @override
  String get secVerifyOk => 'The key fits. Keep it in a safe place.';

  @override
  String get secVerifyWrong =>
      'This key does not open the storage. Check the words or make a new key.';

  @override
  String get secVerifyNewKey => 'Make a new key';

  @override
  String get secVerifyDone => 'Done';

  @override
  String get frSearchFailedTitle =>
      'Could not check whether the account has a storage';

  @override
  String get frSearchFailedText =>
      'Until this is clear, no new storage is made: the account would get a second one. Check the connection and try again.';

  @override
  String get frCreateFailedTitle => 'Could not create the storage';

  @override
  String get frCreateFailedText =>
      'Check the connection and try again: the storage already started will be finished.';

  @override
  String get frOtherAccountLogin => 'Sign in with another account';

  @override
  String get frSecondDeviceTitle =>
      'Open Mnemos on the first device and tap «Protect»';

  @override
  String frSecondDeviceText(String title) {
    return 'The storage «$title» has no password yet: its key is only on the device where it was made. Set a password there, then sign in with it here.';
  }

  @override
  String get frCheckAgain => 'Check again';

  @override
  String get frStillNoPassword =>
      'No password yet. Tap «Protect» on the first device and check again.';

  @override
  String get frFirstDeviceGoneLink => 'The first device is gone';

  @override
  String get frFirstDeviceGoneTitle =>
      'Without the first device the files cannot be opened';

  @override
  String get frFirstDeviceGoneText =>
      'The key of this storage was only on the first device. If Mnemos was reinstalled there or the device was reset, the key is gone with it and nothing can open the files of this storage. You can start over: delete the old storage and make a new one.';

  @override
  String frStartOverText(String title) {
    return 'The channel «$title» and all files in it will be deleted. If the first device does exist after all — say, the PC is off — the files will be lost. This cannot be undone.';
  }

  @override
  String frStartOverTextKeep(String title) {
    return 'The messages of Mnemos in the channel «$title» will be deleted: the old storage and all its files. Your own messages and the channel itself stay. If the first device does exist after all — say, the PC is off — the files will be lost. This cannot be undone.';
  }

  @override
  String get frStartOverWord => 'delete';

  @override
  String frStartOverType(String word) {
    return 'To go on, type the word «$word»';
  }

  @override
  String get frStartOverButton => 'Delete and start over';

  @override
  String get frStartOverKeep => 'Keep';

  @override
  String frStartOverNotOwner(String title) {
    return 'The channel «$title» cannot be deleted from Mnemos: this account does not own it. It stays in Telegram; its owner can delete it (channel → ⋮ → «Delete channel»). A new storage is made now.';
  }

  @override
  String get frNoPasswordMark =>
      'No password yet — opens only on the first device';

  @override
  String get frNotDeleted =>
      'The channel could not be deleted. Nothing changed — try again.';

  @override
  String get frWriteFailed =>
      'The profile could not be written on this device. Try again.';

  @override
  String get pwUnsetBanner => 'Files can be lost';

  @override
  String pwUnsetBannerNamed(String name) {
    return '«$name»: files can be lost';
  }

  @override
  String get pwUnsetDetailsTitle => 'Why files can be lost';

  @override
  String get pwUnsetDetails =>
      'The key to the files is only on this device now. Remove the app, reset or lose the phone, reinstall the system — and nothing opens the files. Set a password and the files will not be lost.';

  @override
  String get protectAction => 'Protect';

  @override
  String get rkUnseenBanner => 'Save the key in case you forget the password';

  @override
  String rkUnseenBannerNamed(String name) {
    return '«$name»: save the key in case you forget the password';
  }

  @override
  String get rkSaveShort => 'Save';

  @override
  String get protectTitle => 'Protect the storage';

  @override
  String get protectText =>
      'The key to the files is only on this device now. Set a password and the files will not be lost.';

  @override
  String get protectLockFirst => 'First enter the app PIN or password.';

  @override
  String get protectDone =>
      'The password is set. Now save the recovery key — in case you forget the password.';

  @override
  String get protectFirstText =>
      'Protect the storage first: set a password. Without it this is not available — the key to the files is only on this device.';

  @override
  String wpProtectFirstNamed(String name) {
    return 'Protect «$name» first: while its storage has no password, the wipe after wrong tries is off — it would destroy the only key to its files.';
  }

  @override
  String wpResumed(int count) {
    return 'The wipe after $count wrong tries is on again';
  }

  @override
  String get wpDamagedSetup =>
      'The wipe after wrong tries is unavailable: an interrupted storage setup left a damaged record on this device. The key to that storage\'s files may exist only here, so Mnemos will not wipe it.';

  @override
  String pwMoreChars(int count) {
    return '$count more characters';
  }

  @override
  String get pwTooSimple => 'Too simple — make the password longer';

  @override
  String get photosQuestionTitle => 'Save photos from the phone?';

  @override
  String get photosQuestionText =>
      'Photos and videos of this phone will be saved to the storage — on Wi-Fi and while charging. Folders and network can be changed in the settings.';

  @override
  String get photosEnable => 'Turn on';

  @override
  String get sSetPassword => 'Set the storage password';

  @override
  String keyMissingNoPassword(String name) {
    return 'The key of the storage «$name» cannot be read on this device. If the storage has a password, remove the profile and connect the storage again with it. If it had no password, nothing can open its files — you can start over with a new storage.';
  }
}
