import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../account/account_state.dart';
import '../account/channel_notice.dart';
import '../core/core_providers.dart';
import '../core/profiles.dart' show ProfileRecord;
import '../security/recovery_key_state.dart';
import '../core/profile_keys.dart' show ProfileKeyMissing;
import '../core/profile_opener.dart';
import '../first_run/first_run_providers.dart';
import '../lock/profile_lock.dart';
import '../lock/profile_lock_ui.dart';
import '../lock/strict_mode_ui.dart';
import '../providers.dart';
import '../security/storage_unlock_screen.dart';
import '../transfer_settings.dart';
import 'destinations.dart';
import 'drop.dart';

/// Narrower than this: bottom tabs (phone); otherwise a side panel
/// (requirements 8.2, 8.3).
const double compactWidth = 600;

/// The shell around the five section branches.
class AppShell extends ConsumerWidget {
  const AppShell({super.key, required this.shell});

  final StatefulNavigationShell shell;

  void _go(int index) =>
      shell.goBranch(index, initialLocation: index == shell.currentIndex);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = MnemosL10n.of(context);
    final wide = MediaQuery.sizeOf(context).width >= compactWidth;
    if (!wide) {
      return Scaffold(
        body: AccountBannerArea(child: shell),
        bottomNavigationBar: NavigationBar(
          selectedIndex: shell.currentIndex,
          onDestinationSelected: _go,
          destinations: [
            for (final s in Section.values)
              NavigationDestination(
                icon: Icon(s.icon),
                selectedIcon: Icon(s.selectedIcon),
                label: s.label(l),
              ),
          ],
        ),
      );
    }
    final desktop = ref.watch(platformProvider).isDesktop;
    return Scaffold(
      body: Row(
        children: [
          SidePanel(
            currentIndex: shell.currentIndex,
            onSection: _go,
            desktop: desktop,
          ),
          const VerticalDivider(width: 1),
          Expanded(
            child: AccountBannerArea(
              child: DropZone(spec: DropTargetSpec.none, child: shell),
            ),
          ),
        ],
      ),
    );
  }
}

/// [child] with the banner of an account problem above it, if a profile
/// has one (SYNC-13-c; requirements 3.9). «Подробнее» opens the full
/// message: what happened, what works, what to do.
class AccountBannerArea extends ConsumerWidget {
  const AccountBannerArea({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final startup = ref.watch(startupProvider);
    // A strict profile: its password first (requirements 8.5).
    if (startup.error case final ProfileLocked locked) {
      return ProfileUnlockScreen(
        key: ValueKey('unlock-${locked.profile.id}'),
        profile: locked.profile,
      );
    }
    // A profile with its own lock: its PIN or password first (8.5). Shut
    // while the locks are read or cannot be (never open by failure), and
    // while a switch is under way (review).
    final id = startup.value;
    final list = ref.watch(profilesProvider).value;
    final record = id == null ? null : list?.byId(id);
    if (record != null) {
      final state = ref.watch(profileLocksProvider);
      if (state.hasError && !state.isLoading) {
        final l = MnemosL10n.of(context);
        return Scaffold(
          key: const ValueKey('profile-locks-error'),
          body: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(l.frOpenFailed),
                TextButton(
                  onPressed: () => ref.invalidate(profileLocksProvider),
                  child: Text(l.frRetry),
                ),
              ],
            ),
          ),
        );
      }
      if (state.isLoading || list?.defaultId != id) {
        return const Scaffold(key: ValueKey('profile-locks-wait'));
      }
      final locks = state.requireValue;
      return ListenableBuilder(
        listenable: locks,
        builder: (context, _) => locks.locked(record.id)
            ? ProfilePinScreen(
                key: ValueKey('pin-${record.id}'),
                profile: record,
                locks: locks,
              )
            : _content(context, ref, startup),
      );
    }
    return _content(context, ref, startup);
  }

  Widget _content(
    BuildContext context,
    WidgetRef ref,
    AsyncValue<String?> startup,
  ) {
    final notices = ref.watch(accountNoticesProvider);
    if (startup.hasError && !startup.isLoading) {
      final l = MnemosL10n.of(context);
      final lost = startup.error is SessionLost;
      // The MK is gone: no «введите пароль» promise — a storage without a
      // password cannot be opened at all (CRYPTO_SPEC.md 10, honest text).
      final keyGone = startup.error is ProfileKeyMissing;
      final list = ref.watch(profilesProvider).value;
      return Column(
        children: [
          MaterialBanner(
            key: const ValueKey('startup-error'),
            content: Text(
              lost
                  ? l.frSessionLost
                  : keyGone
                  ? l.keyMissingNoPassword(list?.defaultProfile?.name ?? '')
                  : l.frOpenFailed,
            ),
            actions: [
              TextButton(
                onPressed: () => ref.invalidate(startupProvider),
                child: Text(l.frRetry),
              ),
            ],
          ),
          Expanded(child: child),
        ],
      );
    }
    final keysNotices = ref.watch(keysNoticesProvider);
    // The recovery key not saved or not checked (requirements 8.4): under
    // the account banner, over everything else.
    final rk = recoveryKeyBanner(context, ref);
    final rkArea = rk == null
        ? null
        : Padding(padding: const EdgeInsets.fromLTRB(12, 8, 12, 0), child: rk);
    // Named when the device has several profiles (review of 3d).
    final profiles = ref.watch(profilesProvider).value;
    String? nameOf(String id) =>
        profiles != null && profiles.profiles.length > 1
        ? profiles.byId(id)?.name
        : null;
    // Each profile that waits for its storage password (B4; review of PR
    // 68, 8): said first, its sync stands still until then.
    final channelNotices = ref.watch(channelNoticesProvider);
    final channelChecked = ref.watch(channelCheckedProvider);
    final sessions = ref.watch(sessionsProvider).value;
    final keysBanners = [
      for (final MapEntry(key: id, value: notice) in keysNotices.entries)
        KeysNoticeBanner(
          key: ValueKey('keys-notice-$id'),
          notice: notice,
          profileName: nameOf(id),
          onEnter: () => openStorageUnlock(context, id),
        ),
      // CRYPTO-4.4-a (review of PR 68, second check, М2).
      for (final MapEntry(key: id, value: kind)
          in ref.watch(keysCopyStuckProvider).entries)
        KeysNoticeBanner.copyStuck(
          key: ValueKey('keys-copy-stuck-$id'),
          copyStuck: kind,
          profileName: nameOf(id),
        ),
      // SYNC-13-b, SYNC-13-d: writes stopped until the channel is fixed.
      for (final MapEntry(key: id, value: notice) in channelNotices.entries)
        ChannelNoticeBanner(
          key: ValueKey('channel-notice-$id'),
          notice: notice,
          profileName: nameOf(id),
        ),
      // SYNC-13-e: the channel was public: change the main key.
      for (final r in profiles?.profiles ?? const <ProfileRecord>[])
        if (publicAdviceShown(
          r,
          checked: channelChecked.contains(r.id),
          now: channelNotices[r.id],
          keyVersion: sessions?[r.id]?.profile.engine.keyVersion,
        ))
          PublicAdviceBanner(
            key: ValueKey('channel-was-public-${r.id}'),
            profileName: nameOf(r.id),
            onClose: () => ref
                .read(profilesProvider.notifier)
                .updateRecord(
                  r.id,
                  (r) => r.copyWith(publicNoticeClosed: true),
                ),
          ),
    ];
    if (notices.isEmpty) {
      if (keysBanners.isEmpty && rkArea == null) return child;
      return Column(
        children: [
          ...keysBanners,
          ?rkArea,
          Expanded(child: child),
        ],
      );
    }
    final MapEntry(key: profileId, value: n) = notices.entries.first;
    final name = nameOf(profileId);
    final hours = restrictionRecheckOf(ref.watch(settingsStoreProvider))
        .inHours;
    return Column(
      children: [
        ...keysBanners,
        AccountBanner(
          kind: n.kind,
          profileName: name,
          onDetails: () => showAccountNotice(
            context,
            kind: n.kind,
            recheckHours: hours,
            appealLink: n.appealLink,
            onOpenLink: ref.read(linkOpenerProvider),
          ),
        ),
        ?rkArea,
        Expanded(child: child),
      ],
    );
  }
}

/// PC and tablet navigation: sections, quick access, then transfers
/// indicator and settings at the bottom (requirements 8.3).
class SidePanel extends StatelessWidget {
  const SidePanel({
    super.key,
    required this.currentIndex,
    required this.onSection,
    required this.desktop,
  });

  final int currentIndex;
  final void Function(int) onSection;
  final bool desktop;

  static const double width = 232;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final theme = Theme.of(context);
    final location = GoRouterState.of(context).uri.path;
    final quick = [
      Extra.favorites,
      Extra.recent,
      if (desktop) Extra.pcBackup else Extra.deviceBackup,
      Extra.hidden,
      Extra.trash,
    ];
    Widget item({
      required IconData icon,
      required String label,
      required bool selected,
      required VoidCallback onTap,
      Key? key,
    }) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      child: ListTile(
        key: key,
        dense: true,
        selected: selected,
        selectedTileColor: theme.colorScheme.secondaryContainer,
        selectedColor: theme.colorScheme.onSecondaryContainer,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        leading: Icon(icon),
        title: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        onTap: onTap,
      ),
    );
    return Material(
      color: theme.colorScheme.surfaceContainerLow,
      child: SizedBox(
        width: width,
        child: SafeArea(
          child: Column(
            children: [
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(24, 4, 16, 12),
                      child: Text(
                        'Mnemos',
                        style: theme.textTheme.titleLarge?.copyWith(
                          color: theme.colorScheme.primary,
                        ),
                      ),
                    ),
                    for (final s in Section.values.take(4))
                      item(
                        key: ValueKey('side-${s.name}'),
                        icon: currentIndex == s.index ? s.selectedIcon : s.icon,
                        label: s.label(l),
                        selected:
                            currentIndex == s.index &&
                            !location.startsWith('/more'),
                        onTap: () => onSection(s.index),
                      ),
                    const Divider(indent: 16, endIndent: 16, height: 24),
                    for (final e in quick)
                      item(
                        key: ValueKey('side-${e.id}'),
                        icon: e.icon,
                        label: e.label(l),
                        selected: location == e.path,
                        onTap: () => context.go(e.path),
                      ),
                  ],
                ),
              ),
              const Divider(height: 1),
              const _TransfersIndicator(),
              item(
                key: const ValueKey('side-settings'),
                icon: Icons.settings_outlined,
                label: l.navSettings,
                selected: location.startsWith('/more/settings'),
                onTap: () => context.go('/more/settings'),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }
}

/// Mini transfers indicator (real progress — stage 4a).
class _TransfersIndicator extends StatelessWidget {
  const _TransfersIndicator();

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final s = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 10, 16, 6),
      child: Row(
        children: [
          Icon(Icons.cloud_done_outlined, size: 18, color: s.onSurfaceVariant),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              l.emptyTransfers,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: s.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }
}
