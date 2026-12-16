// Whether the recovery key is saved (requirements 8.4 «Напоминания о ключе
// восстановления», owner's decision 17.12.2026; CRYPTO-4.2-e): the state
// kept in `profiles.json`, the banner of the main screen and its «Позже».
// No mockups yet: built from SeverityBanner.
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../core/core_providers.dart';
import '../core/profiles.dart';

/// Sets the recovery key state of the default profile (the one the
/// security screens change). A record read anew: a rename meanwhile is
/// kept.
Future<void> markRecoveryKey(WidgetRef ref, RecoveryKeyState state) async {
  final profiles = ref.read(profilesProvider.notifier);
  final list = await profiles.latest();
  final id = list.defaultId;
  final r = id == null ? null : list.byId(id);
  if (r == null || r.recoveryKey == state) return;
  await profiles.put(r.copyWith(recoveryKey: state));
}

/// «Позже» on the «не проверен» banner: hidden until the app starts again.
/// The «не сохранён» banner has no «Позже» (owner's decision: it stays
/// until the key is saved).
final class RecoveryBannerHidden extends Notifier<bool> {
  @override
  bool build() => false;

  void hide() => state = true;
}

final recoveryBannerHiddenProvider =
    NotifierProvider<RecoveryBannerHidden, bool>(RecoveryBannerHidden.new);

/// The banner over the main screen while the default profile's key is not
/// saved («Риск», no way to close it) or not checked («Риск», «Позже»).
/// Null when there is nothing to remind of.
Widget? recoveryKeyBanner(BuildContext context, WidgetRef ref) {
  final list = ref.watch(profilesProvider).value;
  final id = list?.defaultId;
  final r = id == null ? null : list!.byId(id);
  if (r == null) return null;
  final l = MnemosL10n.of(context);
  // Named when the device has several profiles, like the account banner.
  final name = list!.profiles.length > 1 ? r.name : null;
  switch (r.recoveryKey) {
    case RecoveryKeyState.saved:
      return null;
    case RecoveryKeyState.unsaved:
      return SeverityBanner(
        key: const ValueKey('rk-unsaved'),
        severity: Severity.risk,
        text: name == null ? l.rkUnsavedBanner : l.rkUnsavedBannerNamed(name),
        actions: [
          FilledButton(
            key: const ValueKey('rk-save'),
            onPressed: () => context.go('/more/settings/new-recovery-key'),
            child: Text(l.rkSave),
          ),
        ],
      );
    case RecoveryKeyState.unverified:
      if (ref.watch(recoveryBannerHiddenProvider)) return null;
      return SeverityBanner(
        key: const ValueKey('rk-unverified'),
        severity: Severity.risk,
        text: name == null
            ? l.rkUnverifiedBanner
            : l.rkUnverifiedBannerNamed(name),
        actions: [
          TextButton(
            key: const ValueKey('rk-later'),
            onPressed: () =>
                ref.read(recoveryBannerHiddenProvider.notifier).hide(),
            child: Text(l.frLater),
          ),
          FilledButton(
            key: const ValueKey('rk-check'),
            onPressed: () => context.go('/more/settings/verify-recovery-key'),
            child: Text(l.rkCheck),
          ),
        ],
      );
  }
}
