import 'package:material_ui/material_ui.dart';

import '../../l10n/gen/mnemos_localizations.dart';

/// The 18 categories of `MNEMOS_REQUIREMENTS.md`, section 9, in its order.
enum SettingCategory {
  appearance(Icons.palette_outlined, Color(0xFFB39DDB)),
  interface(Icons.dashboard_customize_outlined, Color(0xFF7CC4F0)),
  photos(Icons.photo_library_outlined, Color(0xFFF28BA8)),
  photoBackup(Icons.backup_outlined, Color(0xFF8BD48F)),
  deviceBackup(Icons.phone_android_outlined, Color(0xFF5FD3D0)),
  pcBackup(Icons.computer_outlined, Color(0xFFA3B4E0)),
  transfer(Icons.swap_vert, Color(0xFFFFAB76)),
  storage(Icons.storage_outlined, Color(0xFFD99A7A)),
  sharing(Icons.share_outlined, Color(0xFF7CC4F0)),
  trash(Icons.delete_outline, Color(0xFFE57373)),
  security(Icons.lock_outline, Color(0xFFD9A93F)),
  profiles(Icons.account_circle_outlined, Color(0xFFB39DDB)),
  devices(Icons.devices_outlined, Color(0xFF5FD3D0)),
  notifications(Icons.notifications_outlined, Color(0xFFFFAB76)),
  window(Icons.desktop_windows_outlined, Color(0xFFA3B4E0)),
  data(Icons.inventory_2_outlined, Color(0xFF8BD48F)),
  energy(Icons.battery_charging_full_outlined, Color(0xFFD9A93F)),
  diagnostics(Icons.bug_report_outlined, Color(0xFFF28BA8));

  const SettingCategory(this.icon, this.color);
  final IconData icon;

  /// Icon tint of the category list (colored icons, as in Mihon), as for a
  /// dark background; see [iconColor].
  final Color color;

  /// [color] for [b]: darkened on light backgrounds to stay visible
  /// (at least 3:1 against the light Muse backgrounds).
  Color iconColor(Brightness b) => b == Brightness.dark
      ? color
      : Color.lerp(color, const Color(0xFF000000), 0.45)!;

  /// Stable id used in routes (`/settings/<id>`).
  String get id => name;

  static SettingCategory? byId(String id) {
    for (final c in values) {
      if (c.id == id) return c;
    }
    return null;
  }
}

/// Where a value lives (`ARCHITECTURE.md`, section 10).
enum SettingScope {
  /// This device only, never synchronised.
  device,

  /// App-wide, synchronised through the default profile (`setting.set`,
  /// `scope = 'app'`).
  app,

  /// Per profile, synchronised in that profile (`scope = 'profile'`).
  profile,
}

/// What kind of editor a setting has and what type its value is.
enum SettingKind {
  /// `bool`.
  toggle,

  /// One of [SettingDef.options] (`String` or `int`).
  choice,

  /// `int` in [SettingDef.min]..[SettingDef.max].
  number,

  /// `String` `HH:MM`.
  time,

  /// `List<String>` of folders.
  folders,

  /// `String`.
  text,

  /// A button; no value.
  action,

  /// Opens a screen; no value.
  screen,
}

/// Platform marks of section 9: 📱 phone, 🤖 Android only, 💻 PC only;
/// [handset]: a phone, not a tablet — its screen's short side is under
/// 600 dp (requirements 8.2, «Положение экрана»).
enum PlatformMark { phone, android, desktop, handset }

/// The platform the app runs on, as the registry sees it.
enum UiPlatform {
  android,
  ios,
  windows,
  macos,
  linux;

  bool get isDesktop => this == windows || this == macos || this == linux;

  static UiPlatform of(TargetPlatform p) => switch (p) {
    TargetPlatform.android => android,
    TargetPlatform.iOS => ios,
    TargetPlatform.macOS => macos,
    TargetPlatform.linux => linux,
    // Fuchsia is not a target; treat it like Windows (a desktop).
    TargetPlatform.windows || TargetPlatform.fuchsia => windows,
  };
}

/// Read access to current values, for dependencies between settings.
abstract interface class SettingsReader {
  Object? value(String key);
}

typedef L10nText = String Function(MnemosL10n l);
typedef OptionLabel = String Function(MnemosL10n l, Object value);

/// One entry of the settings registry (`registry.dart`).
final class SettingDef {
  const SettingDef({
    required this.key,
    required this.category,
    required this.kind,
    required this.title,
    this.scope = SettingScope.device,
    this.defaultValue,
    this.options,
    this.optionLabel,
    this.min,
    this.max,
    this.description,
    this.platforms = const {},
    this.ready = false,
    this.dependsOn,
    this.enabledWhen,
    this.editor,
  });

  /// Stable key. For `app`/`profile` it is the `setting.set` key and is
  /// never renamed after the format freeze (`INDEX_SYNC_SPEC.md`, 8).
  final String key;
  final SettingCategory category;
  final SettingKind kind;
  final SettingScope scope;
  final L10nText title;
  final L10nText? description;

  /// Default value; null for [SettingKind.action] and [SettingKind.screen].
  final Object? defaultValue;
  final List<Object>? options;
  final OptionLabel? optionLabel;
  final int? min;
  final int? max;

  /// Empty: every platform.
  final Set<PlatformMark> platforms;

  /// False: «скоро» — shown with a mark in debug builds, hidden in release.
  final bool ready;

  /// The setting this one depends on (shown greyed out while
  /// [enabledWhen] is false).
  final String? dependsOn;
  final bool Function(SettingsReader r)? enabledWhen;

  /// Id of a custom editor or action the app handles (theme picker,
  /// export...). Null: the generic editor of [kind].
  final String? editor;

  bool get hasValue => kind != SettingKind.action && kind != SettingKind.screen;

  bool get synced => scope != SettingScope.device;

  /// [handset]: the device is a phone, not a tablet ([PlatformMark.handset]).
  bool availableOn(UiPlatform p, {bool handset = false}) {
    if (platforms.isEmpty) return true;
    final mobile = p == UiPlatform.android || p == UiPlatform.ios;
    return (platforms.contains(PlatformMark.phone) && mobile) ||
        (platforms.contains(PlatformMark.handset) && mobile && handset) ||
        (platforms.contains(PlatformMark.android) && p == UiPlatform.android) ||
        (platforms.contains(PlatformMark.desktop) && p.isDesktop);
  }

  /// Whether [v] is an acceptable value. Anything else reads as not set,
  /// i.e. the default, on every device (`INDEX_SYNC_SPEC.md`, 8).
  bool accepts(Object? v) {
    switch (kind) {
      case SettingKind.toggle:
        return v is bool;
      case SettingKind.choice:
        // Same type too: in Dart 60.0 == 60, but the core reads only ints.
        return v != null &&
            options!.any((o) => o == v && (o is int) == (v is int));
      case SettingKind.number:
        return v is int &&
            (min == null || v >= min!) &&
            (max == null || v <= max!);
      case SettingKind.time:
        return v is String && isValidTime(v);
      case SettingKind.folders:
        return v is List && v.every((e) => e is String);
      case SettingKind.text:
        return v is String;
      case SettingKind.action:
      case SettingKind.screen:
        return false;
    }
  }

  static bool isValidTime(String v) {
    final m = RegExp(r'^(\d\d):(\d\d)$').firstMatch(v);
    if (m == null) return false;
    return int.parse(m[1]!) < 24 && int.parse(m[2]!) < 60;
  }

  /// Label of option [v] (choice) or of a value for display.
  String labelOf(MnemosL10n l, Object v) =>
      optionLabel != null ? optionLabel!(l, v) : '$v';
}
