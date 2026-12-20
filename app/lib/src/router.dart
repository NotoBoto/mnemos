import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'about/about_screen.dart';
import 'about/licenses.dart';
import 'account/relogin_screen.dart';
import 'lock/app_lock_screen.dart';
import 'app_shortcuts.dart';
import 'core/core_providers.dart';
import 'core/profiles.dart';
import 'diag/report_screen.dart';
import 'first_run/first_run_providers.dart';
import 'first_run/first_run_screen.dart';
import 'providers.dart';
import 'security/security_screens.dart';
import 'security/storage_unlock_screen.dart';
import 'sections/sections.dart';
import 'settings/settings_actions.dart';
import 'shell/destinations.dart';
import 'shell/shell.dart';
import 'security/recovery_key_state.dart';

/// Search fields of open screens, for Ctrl+F (last registered wins).
final class SearchFocusRegistry {
  final List<FocusNode> _nodes = [];
  void add(FocusNode n) => _nodes.add(n);
  void remove(FocusNode n) => _nodes.remove(n);

  /// The newest search field the user can see: not under another page of
  /// its navigator and not in a hidden branch of the shell (those stay
  /// mounted, offstage, with tickers off).
  FocusNode? get current {
    for (final n in _nodes.reversed) {
      final ctx = n.context;
      if (ctx == null || !ctx.mounted) continue;
      if (!TickerMode.getValuesNotifier(ctx).value.enabled) continue;
      if (ModalRoute.isCurrentOf(ctx) == false) continue;
      return n;
    }
    return null;
  }
}

final searchFocusProvider = Provider<SearchFocusRegistry>(
  (ref) => SearchFocusRegistry(),
);

/// Routes (`ARCHITECTURE.md`, section 10): five branches; settings, the
/// theme picker and «О программе» are pages over «Ещё» in its branch, so
/// the navigation stays visible and Back returns to «Ещё».
GoRouter buildRouter(Ref ref, {String? initialLocation}) {
  final store = ref.read(settingsStoreProvider);
  final start = Section.byId(store.value('start_section'));
  Page<void> page(GoRouterState s, Widget child) =>
      MaterialPage<void>(key: s.pageKey, child: child);
  // First run: while this device has no profile (and the build can log
  // in), every place leads to the wizard (docs/ARCHITECTURE.md 10).
  final noProfiles = ValueNotifier<bool>(false);
  void gate(AsyncValue<ProfileList>? _, AsyncValue<ProfileList> next) {
    noProfiles.value =
        ref.read(telegramBuildProvider) != null &&
        next.value?.profiles.isEmpty == true;
  }

  ref
    ..listen(profilesProvider, gate, fireImmediately: true)
    ..onDispose(noProfiles.dispose);
  return GoRouter(
    initialLocation: initialLocation ?? start.path,
    observers: [ref.read(popupTrackerProvider)],
    refreshListenable: noProfiles,
    redirect: (context, s) {
      final inWizard = s.matchedLocation == '/welcome';
      if (noProfiles.value && !inWizard) return '/welcome';
      return null;
    },
    routes: [
      GoRoute(
        path: '/welcome',
        pageBuilder: (c, s) => page(s, const FirstRunScreen()),
      ),
      StatefulShellRoute.indexedStack(
        builder: (context, state, shell) => AppShell(shell: shell),
        branches: [
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: Section.photos.path,
                pageBuilder: (c, s) => page(s, const PhotosScreen()),
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: Section.files.path,
                pageBuilder: (c, s) => page(s, const FilesScreen()),
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: Section.transfers.path,
                pageBuilder: (c, s) => page(s, const TransfersScreen()),
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: Section.shared.path,
                pageBuilder: (c, s) => page(s, const SharedScreen()),
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: Section.more.path,
                pageBuilder: (c, s) => page(s, const MoreScreen()),
                // Settings and «О программе» are pages over «Ещё»: Back (also
                // Android's predictive one) and the app bar arrow return
                // there (live phone: Back closed the app).
                routes: [
                  GoRoute(
                    path: 'settings',
                    pageBuilder: (c, s) => page(s, const _SettingsHome()),
                    routes: [
                      GoRoute(
                        path: 'theme',
                        pageBuilder: (c, s) =>
                            page(s, ThemePickerScreen(store: store)),
                      ),
                      GoRoute(
                        path: 'hotkeys',
                        pageBuilder: (c, s) => page(s, const _Hotkeys()),
                      ),
                      GoRoute(
                        path: 'app-lock',
                        pageBuilder: (c, s) => page(
                          s,
                          ProtectFirst(
                            title: MnemosL10n.of(c).sAppLock,
                            child: const AppLockScreen(),
                          ),
                        ),
                      ),
                      GoRoute(
                        path: 'protect',
                        pageBuilder: (c, s) => page(s, const ProtectScreen()),
                      ),
                      GoRoute(
                        path: 'change-password',
                        pageBuilder: (c, s) =>
                            page(s, const ChangePasswordScreen()),
                      ),
                      GoRoute(
                        path: 'new-recovery-key',
                        pageBuilder: (c, s) =>
                            page(s, const NewRecoveryKeyScreen()),
                      ),
                      GoRoute(
                        path: 'verify-recovery-key',
                        pageBuilder: (c, s) =>
                            page(s, const VerifyRecoveryKeyScreen()),
                      ),
                      GoRoute(
                        path: 'rotate-key',
                        pageBuilder: (c, s) => page(
                          s,
                          ProtectFirst(
                            title: MnemosL10n.of(c).sRotateMainKey,
                            except: const {BannerTopic.publicAdvice},
                            child: const RotateKeyScreen(),
                          ),
                        ),
                      ),
                      GoRoute(
                        path: 'storage-unlock/:profile',
                        pageBuilder: (c, s) => page(
                          s,
                          StorageUnlockScreen(
                            profile: s.pathParameters['profile']!,
                          ),
                        ),
                      ),
                      // Requirements 8.4, «Сеанс завершён после входа».
                      GoRoute(
                        path: 'relogin/:profile',
                        pageBuilder: (c, s) => page(
                          s,
                          ReloginScreen(profile: s.pathParameters['profile']!),
                        ),
                      ),
                      GoRoute(
                        path: 'rotation',
                        pageBuilder: (c, s) =>
                            page(s, const RotationProgressScreen()),
                      ),
                      GoRoute(
                        path: ':category',
                        pageBuilder: (c, s) {
                          final cat = SettingCategory.byId(
                            s.pathParameters['category']!,
                          );
                          return page(
                            s,
                            cat == null
                                ? const _SettingsHome()
                                : SettingsCategoryScreen(
                                    store: store,
                                    category: cat,
                                    header: [
                                      if (cat == SettingCategory.security)
                                        const WipeBlockedNotice(),
                                    ],
                                    onEditor: (ctx, d) =>
                                        openSettingEditor(ctx, d, store),
                                  ),
                          );
                        },
                      ),
                    ],
                  ),
                  GoRoute(
                    path: 'about',
                    pageBuilder: (c, s) => page(s, const AboutScreen()),
                    routes: [
                      GoRoute(
                        path: 'licenses',
                        pageBuilder: (c, s) => page(s, const LicensesScreen()),
                        routes: [
                          GoRoute(
                            path: ':name',
                            pageBuilder: (c, s) => page(
                              s,
                              LicenseTextScreen(
                                name: s.pathParameters['name']!,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  GoRoute(
                    path: 'report',
                    pageBuilder: (c, s) => page(s, const ReportScreen()),
                  ),
                  GoRoute(
                    path: ':extra',
                    pageBuilder: (c, s) {
                      final e = Extra.byId(s.pathParameters['extra']!);
                      return page(
                        s,
                        e == null ? const MoreScreen() : ExtraScreen(extra: e),
                      );
                    },
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    ],
  );
}

class _SettingsHome extends ConsumerStatefulWidget {
  const _SettingsHome();

  @override
  ConsumerState<_SettingsHome> createState() => _SettingsHomeState();
}

class _SettingsHomeState extends ConsumerState<_SettingsHome> {
  final _key = GlobalKey<SettingsHomeScreenState>();
  FocusNode? _registered;
  late final SearchFocusRegistry _registry = ref.read(searchFocusProvider);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final n = _key.currentState?.searchFocus;
      if (n != null && mounted) {
        _registered = n;
        _registry.add(n);
      }
    });
  }

  @override
  void dispose() {
    final n = _registered;
    if (n != null) _registry.remove(n);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final store = ref.watch(settingsStoreProvider);
    final dot = recoveryKeyDotLabel(context, ref);
    return SettingsHomeScreen(
      key: _key,
      store: store,
      marked: {SettingCategory.security: ?dot},
      onOpenCategory: (ctx, c) => ctx.go('/more/settings/${c.id}'),
      onEditor: (ctx, d) => openSettingEditor(ctx, d, store),
      actions: [
        IconButton(
          key: const ValueKey('settings-about'),
          tooltip: MnemosL10n.of(context).navAbout,
          icon: const Icon(Icons.info_outline),
          onPressed: () => context.go('/more/about'),
        ),
      ],
    );
  }
}

class _Hotkeys extends ConsumerWidget {
  const _Hotkeys();

  @override
  Widget build(BuildContext context, WidgetRef ref) => HotkeysScreen(
    rows: hotkeyRows(MnemosL10n.of(context), ref.watch(platformProvider)),
  );
}
