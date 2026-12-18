import 'package:mnemos_core/mnemos_core.dart' show Profile;
import 'package:mnemos_ui/mnemos_ui.dart';

/// Synced settings of an open profile: `setting.set` through the core host
/// (`INDEX_SYNC_SPEC.md` 8). Attached to the [SettingsStore] when the
/// default profile opens (stage 3b).
final class ProfileSyncedSettings implements StorageSettings {
  ProfileSyncedSettings(this.profile);

  final Profile profile;

  @override
  Map<String, Object?> all(String scope) => profile.settings(scope);

  @override
  Future<void> write(String scope, String key, Object? value) async =>
      profile.setSetting(scope, key, value);
}
