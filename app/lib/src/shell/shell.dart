import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../account/account_state.dart';
import '../account/channel_notice.dart';
import '../account/relogin_screen.dart';
import '../core/core_providers.dart';
import '../core/profiles.dart' show ProfileRecord;
import '../diag/diag_providers.dart';
import '../security/key_changes.dart';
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
import '../system_ui.dart';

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
    // The recovery key put off with «Позже» (requirements 4.1).
    final dot = recoveryKeyDotLabel(context, ref);
    // One for both layouts: it remembers whose screens [shell] holds, and
    // those live through a change of layout (check of PR 140, N1).
    final areaKey = GlobalObjectKey(shell.key!);
    if (!wide) {
      return Scaffold(
        body: AccountBannerArea(key: areaKey, child: shell),
        bottomNavigationBar: NavigationBar(
          selectedIndex: shell.currentIndex,
          onDestinationSelected: _go,
          destinations: [
            for (final s in Section.values)
              NavigationDestination(
                icon: MarkDot(
                  label: s == Section.more ? dot : null,
                  child: Icon(s.icon),
                ),
                selectedIcon: MarkDot(
                  label: s == Section.more ? dot : null,
                  child: Icon(s.selectedIcon),
                ),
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
            settingsDot: dot,
            currentIndex: shell.currentIndex,
            onSection: _go,
            desktop: desktop,
          ),
          const VerticalDivider(width: 1),
          Expanded(
            child: AccountBannerArea(
              key: areaKey,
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
class AccountBannerArea extends ConsumerStatefulWidget {
  const AccountBannerArea({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<AccountBannerArea> createState() => _AccountBannerAreaState();
}

class _AccountBannerAreaState extends ConsumerState<AccountBannerArea> {
  /// The profile whose screens are in the tree; null: of none.
  String? _shown;

  /// The current profile when the interface was last drawn, open or not.
  String? _current;

  @override
  Widget build(BuildContext context) {
    final locks = ref.watch(profileLocksProvider);
    // Around every state, so that the child keeps its place in the tree.
    return ListenableBuilder(
      // Read again: the value kept meanwhile is disposed already.
      listenable: Listenable.merge([
        if (!locks.isLoading && !locks.hasError) locks.value,
      ]),
      builder: (context, _) => _gate(context, locks),
    );
  }

  Widget _gate(BuildContext context, AsyncValue<ProfileLocks> state) {
    final before = _shown;
    _shown = null;
    const wait = _ProfileWait(key: ValueKey('profile-locks-wait'));
    final startup = ref.watch(startupProvider);
    final list = ref.watch(profilesProvider).value;
    // A strict profile: its password first (requirements 8.5).
    if (startup.error case final ProfileLocked locked) {
      // Switched away from: the error stays until the next one is open, its
      // screen does not (review of PR 159).
      if (locked.profile.id != list?.defaultId) return wait;
      // The first screen that stays (review A of PR 112, В1).
      SplashRelease.ready();
      return ProfileUnlockScreen(
        key: ValueKey('unlock-${locked.profile.id}'),
        profile: locked.profile,
      );
    }
    // A profile with its own lock: its PIN or password first (8.5). Shut
    // while the locks are read or cannot be (never open by failure), and
    // while a switch is under way (review): that also drops the screens of
    // the profile being left, with a storage password already entered there.
    // The open session decides: it is there a little before the start-up
    // path ends, and also when that path fails after it (review A of PR
    // 140, B1).
    final open = ref.watch(keyChangesProvider) != null;
    var id = open ? list?.defaultId : startup.value;
    // Switched, but the next profile did not open: nothing is open, the
    // value is of the one before. Its banner says why, as at a start.
    if (startup.hasError && !startup.isLoading && id != list?.defaultId) {
      id = null;
    }
    final record = id == null ? null : list?.byId(id);
    // The current profile was removed: a switch as well.
    if (id != null && record == null && startup.isLoading) return wait;
    if (record != null) {
      final locks = state.value;
      final switching = list?.defaultId != id;
      // Also while «Повторить» reads again; or this profile's own lock was
      // not read (added after the others were).
      if (state.hasError ||
          (locks != null && !switching && !locks.known(id!))) {
        SplashRelease.ready();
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
      if (locks == null || state.isLoading || switching) {
        return wait;
      }
      SplashRelease.ready();
      if (locks.locked(record.id)) {
        return ProfilePinScreen(
          key: ValueKey('pin-${record.id}'),
          profile: record,
          locks: locks,
        );
      }
      // Switched with no frame drawn meanwhile: one without the screens of
      // the profile left, so that they are dropped all the same.
      if (before != null && before != record.id) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) setState(() {});
        });
        return wait;
      }
      // Back to the profile opened last, after a switch that failed: it is
      // closed and opens again (review of PR 159). Its screens in the tree
      // ([before]): no switch, they stay.
      if (before == null && !open && startup.isLoading) return wait;
      _shown = _current = record.id;
      return _content(context, startup);
    }
    // Switched before the start-up path ever gave a value: the profile left
    // was still opening, or its opening failed (review A of PR 159).
    if (startup.isLoading && _current != null && _current != list?.defaultId) {
      return wait;
    }
    _current = list?.defaultId;
    _shown = before;
    // Still opening (it may take long, a network wait): the interface
    // stays, but the splash is let go only once it is known which screen
    // comes, so that no empty frame shows between (the user's check of
    // 19.12.2026).
    if (!startup.isLoading || startup.hasValue || startup.hasError) {
      SplashRelease.ready();
    }
    return _content(context, startup);
  }

  Widget _content(BuildContext context, AsyncValue<String?> startup) =>
      BannerHost(
        banners: shellBanners(context, ref, startup),
        child: widget.child,
      );
}

/// In place of the screens while the profile is switched: empty at first,
/// «Открываем профиль…» once it takes longer than [delay] (requirements
/// 3.6). A quick switch shows no flash of an indicator.
class _ProfileWait extends StatefulWidget {
  const _ProfileWait({super.key});

  static const delay = Duration(milliseconds: 500);

  @override
  State<_ProfileWait> createState() => _ProfileWaitState();
}

class _ProfileWaitState extends State<_ProfileWait> {
  bool _long = false;
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(_ProfileWait.delay, () => setState(() => _long = true));
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: !_long
        ? null
        : Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const CircularProgressIndicator(),
                const SizedBox(height: 16),
                LiveRegion(
                  text: MnemosL10n.of(context).pfOpening,
                  child: Text(
                    MnemosL10n.of(context).pfOpening,
                    textAlign: TextAlign.center,
                  ),
                ),
              ],
            ),
          ),
  );
}

/// The banners of the app, in their order (requirements 8.1): the profile
/// that could not be opened; storage passwords and copies of `keys.bin`;
/// the channel; the account; the storage without a password or the
/// recovery key. Each screen shows them under its title ([BannerSlot]).
List<BannerEntry> shellBanners(
  BuildContext context,
  WidgetRef ref,
  AsyncValue<String?> startup,
) => [
  ..._stateBanners(context, ref, startup),
  // Requirements 8.6: the last run ended with an error. Last: it is the
  // least urgent, and it blocks nothing.
  if (ref.watch(crashOfferProvider))
    BannerEntry(
      BannerTopic.crashReport,
      CrashOfferBanner(
        key: const ValueKey('crash-offer'),
        onLater: () => ref.read(crashOfferProvider.notifier).dismiss(),
        onView: () {
          ref.read(crashOfferProvider.notifier).dismiss();
          GoRouter.of(context).go('/more/report');
        },
      ),
    ),
];

List<BannerEntry> _stateBanners(
  BuildContext context,
  WidgetRef ref,
  AsyncValue<String?> startup,
) {
  final l = MnemosL10n.of(context);
  final profiles = ref.watch(profilesProvider).value;
  // Named when the device has several profiles (review of 3d).
  String? nameOf(String id) => profiles != null && profiles.profiles.length > 1
      ? profiles.byId(id)?.name
      : null;
  if (startup.hasError && !startup.isLoading) {
    final lost = startup.error is SessionLost;
    final lostId = lost ? profiles?.defaultProfile?.id : null;
    // The MK is gone: no «введите пароль» promise — a storage without a
    // password cannot be opened at all (CRYPTO_SPEC.md 10, honest text).
    final keyGone = startup.error is ProfileKeyMissing;
    return [
      BannerEntry(
        BannerTopic.startup,
        SeverityBanner(
          key: const ValueKey('startup-error'),
          severity: Severity.error,
          text: lost
              ? l.frSessionLost
              : keyGone
              ? l.keyMissingNoPassword(profiles?.defaultProfile?.name ?? '')
              : l.frOpenFailed,
          actions: [
            TextButton(
              onPressed: () => ref.invalidate(startupProvider),
              child: Text(l.frRetry),
            ),
            // Requirements 8.4: the same profile logs in again.
            if (lostId != null)
              FilledButton(
                key: const ValueKey('startup-relogin'),
                onPressed: () => openRelogin(context, lostId),
                child: Text(l.accLoginAgain),
              ),
          ],
        ),
      ),
    ];
  }
  final notices = ref.watch(accountNoticesProvider);
  final keysNotices = ref.watch(keysNoticesProvider);
  // Each profile that waits for its storage password (B4; review of PR
  // 68, 8): said first, its sync stands still until then.
  final channelNotices = ref.watch(channelNoticesProvider);
  final channelChecked = ref.watch(channelCheckedProvider);
  final sessions = ref.watch(sessionsProvider).value;
  final banners = [
    for (final MapEntry(key: id, value: notice) in keysNotices.entries)
      BannerEntry(
        BannerTopic.keys,
        KeysNoticeBanner(
          key: ValueKey('keys-notice-$id'),
          notice: notice,
          profileName: nameOf(id),
          onEnter: () => openStorageUnlock(context, id),
        ),
      ),
    // CRYPTO-4.4-a (review of PR 68, second check, М2).
    for (final MapEntry(key: id, value: kind)
        in ref.watch(keysCopyStuckProvider).entries)
      BannerEntry(
        BannerTopic.keys,
        KeysNoticeBanner.copyStuck(
          key: ValueKey('keys-copy-stuck-$id'),
          copyStuck: kind,
          profileName: nameOf(id),
        ),
      ),
    // SYNC-13-b, SYNC-13-d: writes stopped until the channel is fixed.
    for (final MapEntry(key: id, value: notice) in channelNotices.entries)
      BannerEntry(
        BannerTopic.channel,
        ChannelNoticeBanner(
          key: ValueKey('channel-notice-$id'),
          notice: notice,
          profileName: nameOf(id),
        ),
      ),
    // SYNC-13-e: the channel was public: change the main key.
    for (final r in profiles?.profiles ?? const <ProfileRecord>[])
      if (publicAdviceShown(
        r,
        checked: channelChecked.contains(r.id),
        now: channelNotices[r.id],
        time: ref.watch(clockProvider)(),
        keyVersion: sessions?[r.id]?.profile.engine.keyVersion,
      ))
        BannerEntry(
          BannerTopic.publicAdvice,
          PublicAdviceBanner(
            key: ValueKey('channel-was-public-${r.id}'),
            profileName: nameOf(r.id),
            onLater: () => ref
                .read(profilesProvider.notifier)
                .updateRecord(
                  r.id,
                  (r) => r.copyWith(
                    publicLaterAt:
                        ref.read(clockProvider)().millisecondsSinceEpoch ~/
                        1000,
                  ),
                ),
            onRotate: () => openRotateKey(context, ref, r.id),
          ),
        ),
  ];
  if (notices.isNotEmpty) {
    final MapEntry(key: profileId, value: n) = notices.entries.first;
    final hours = restrictionRecheckOf(ref.watch(settingsStoreProvider))
        .inHours;
    banners.add(
      BannerEntry(
        BannerTopic.account,
        AccountBanner(
          kind: n.kind,
          profileName: nameOf(profileId),
          onDetails: () => showAccountNotice(
            context,
            kind: n.kind,
            recheckHours: hours,
            appealLink: n.appealLink,
            onOpenLink: ref.read(linkOpenerProvider),
            onRelogin: n.kind == AccountNoticeKind.sessionEnded
                ? () => openRelogin(context, profileId)
                : null,
          ),
        ),
      ),
    );
  }
  // The recovery key not saved or not checked (requirements 8.4): under
  // the account banner, over everything else.
  if (recoveryKeyBanner(context, ref) case (final topic, final banner)) {
    banners.add(BannerEntry(topic, banner));
  }
  return banners;
}

/// PC and tablet navigation: sections, quick access, then transfers
/// indicator and settings at the bottom (requirements 8.3).
class SidePanel extends StatelessWidget {
  const SidePanel({
    super.key,
    required this.currentIndex,
    required this.onSection,
    required this.desktop,
    this.settingsDot,
  });

  /// What a screen reader says of the dot at «Настройки», or null.
  final String? settingsDot;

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
      String? dot,
    }) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      child: ListTile(
        key: key,
        dense: true,
        selected: selected,
        selectedTileColor: theme.colorScheme.secondaryContainer,
        selectedColor: theme.colorScheme.onSecondaryContainer,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        leading: MarkDot(label: dot, child: Icon(icon)),
        title: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        onTap: onTap,
      ),
    );
    // Wider with a larger font, so that the labels are not cut in the
    // middle of a word (the user's check of 19.12.2026, landscape).
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    return Material(
      color: theme.colorScheme.surfaceContainerLow,
      child: SizedBox(
        width: width * scale.clamp(1.0, 1.5),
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
                dot: settingsDot,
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
