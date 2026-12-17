// The banners of an unprotected storage (requirements 4.1, owner's
// decisions of 17.12.2026; CRYPTO-4.1-f, CRYPTO-4.2-e): red «Файлы можно
// потерять · Защитить» while the storage has no password, then yellow
// «Сохраните ключ… · Сохранить · Позже» while its recovery key was never
// shown. Both follow the flags of the accepted keys.bin (CRYPTO-4.3-g).
// No mockups yet: built from SeverityBanner (docs/design/DEVIATIONS.md).
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../core/core_providers.dart';
import 'key_changes.dart';

/// «Позже» on the yellow banner: hidden on this device until the app
/// starts again (the reminder of section 4 brings it back later). The red
/// one has no «Позже» (owner's decision: it stays while the risk does).
final class RecoveryBannerHidden extends Notifier<bool> {
  @override
  bool build() => false;

  void hide() => state = true;
}

final recoveryBannerHiddenProvider =
    NotifierProvider<RecoveryBannerHidden, bool>(RecoveryBannerHidden.new);

/// The default profile has no storage password: the features that need
/// one send to «Защитить» first (requirements 4.1).
final storageUnprotectedProvider = Provider<bool>(
  (ref) => ref.watch(keyChangesProvider)?.passwordUnset ?? false,
);

/// The details of the red banner: what can be lost and why.
Future<void> showUnprotectedDetails(BuildContext context) {
  final l = MnemosL10n.of(context);
  return showDialog<void>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(l.pwUnsetDetailsTitle),
      content: Text(l.pwUnsetDetails),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c), child: Text(l.cancel)),
        FilledButton(
          onPressed: () {
            Navigator.pop(c);
            context.go('/more/settings/protect');
          },
          child: Text(l.protectAction),
        ),
      ],
    ),
  );
}

/// The banner over the main screen, or null when there is nothing to warn
/// of. Named when the device has several profiles.
Widget? recoveryKeyBanner(BuildContext context, WidgetRef ref) {
  final keys = ref.watch(keyChangesProvider);
  if (keys == null) return null;
  final list = ref.watch(profilesProvider).value;
  final id = list?.defaultId;
  final r = id == null ? null : list!.byId(id);
  final l = MnemosL10n.of(context);
  final name = (list?.profiles.length ?? 0) > 1 ? r?.name : null;
  if (keys.passwordUnset) {
    return SeverityBanner(
      key: const ValueKey('pw-unset'),
      // Red although «риск» is amber (requirements 4.1: the owner's
      // decision, «плашка обязательно должна содержать информацию о
      // рисках»).
      severity: Severity.error,
      text: name == null ? l.pwUnsetBanner : l.pwUnsetBannerNamed(name),
      actions: [
        TextButton(
          key: const ValueKey('pw-details'),
          onPressed: () => showUnprotectedDetails(context),
          child: Text(l.accDetails),
        ),
        FilledButton(
          key: const ValueKey('pw-protect'),
          onPressed: () => context.go('/more/settings/protect'),
          child: Text(l.protectAction),
        ),
      ],
    );
  }
  if (!keys.recoveryKeyUnseen || ref.watch(recoveryBannerHiddenProvider)) {
    return null;
  }
  return SeverityBanner(
    key: const ValueKey('rk-unseen'),
    severity: Severity.risk,
    text: name == null ? l.rkUnseenBanner : l.rkUnseenBannerNamed(name),
    actions: [
      TextButton(
        key: const ValueKey('rk-later'),
        onPressed: () => ref.read(recoveryBannerHiddenProvider.notifier).hide(),
        child: Text(l.frLater),
      ),
      FilledButton(
        key: const ValueKey('rk-save'),
        onPressed: () => context.go('/more/settings/new-recovery-key'),
        child: Text(l.rkSaveShort),
      ),
    ],
  );
}
