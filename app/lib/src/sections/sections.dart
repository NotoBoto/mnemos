import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../core/profile_switcher.dart';

import '../shell/destinations.dart';
import '../security/recovery_key_state.dart';

/// Empty state of a section: icon and one line.
class EmptyState extends StatelessWidget {
  const EmptyState({super.key, required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    // Scrolls when it does not fit (font 200% under a banner, 8.7).
    return LayoutBuilder(
      builder: (context, box) => SingleChildScrollView(
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: box.maxHeight),
          child: Center(child: _content(context, s)),
        ),
      ),
    );
  }

  Widget _content(BuildContext context, ColorScheme s) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 64, color: s.primary.withValues(alpha: 0.6)),
            const SizedBox(height: 16),
            Text(
              text,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyLarge
                  ?.copyWith(color: s.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

/// [TabBarView] with its controller given. Left to find it by itself, it
/// jumps to its page whenever the section is hidden or shown (the scope
/// follows [TickerMode]); a swipe still settling then calls setState during
/// build (the user's check of 31.12.2026).
class _TabPages extends StatelessWidget {
  const _TabPages({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => TabBarView(
    controller: DefaultTabController.of(context),
    children: children,
  );
}

/// «Фото»: tabs Лента · Альбомы · Места · Воспоминания (stage 5).
class PhotosScreen extends StatelessWidget {
  const PhotosScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final tabs = [
      l.photosFeed,
      l.photosAlbums,
      l.photosPlaces,
      l.photosMemories,
    ];
    return DefaultTabController(
      length: tabs.length,
      child: Scaffold(
        appBar: AppBar(
          title: Text(l.navPhotos),
          actions: const [ProfileAvatar()],
          bottom: TabBar(
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            // Narrower than the default 16: the four tabs fit a phone at
            // 110% font (live phone check); larger fonts scroll.
            labelPadding: const EdgeInsets.symmetric(horizontal: 12),
            tabs: [for (final t in tabs) Tab(text: t)],
          ),
        ),
        body: BannerSlot(
          child: _TabPages(
            children: [
              EmptyState(
                icon: Icons.photo_library_outlined,
                text: l.emptyPhotos,
              ),
              for (var i = 1; i < tabs.length; i++)
                EmptyState(icon: Icons.photo_outlined, text: l.emptyScreen),
            ],
          ),
        ),
      ),
    );
  }
}

/// «Файлы»: the explorer (stage 4a).
class FilesScreen extends StatelessWidget {
  const FilesScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(l.navFiles), actions: const [ProfileAvatar()]),
      body: BannerSlot(
        child: EmptyState(icon: Icons.folder_outlined, text: l.emptyFiles),
      ),
    );
  }
}

/// «Загрузки»: queue and progress (stage 4a).
class TransfersScreen extends StatelessWidget {
  const TransfersScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(l.navTransfers),
        actions: const [ProfileAvatar()],
      ),
      body: BannerSlot(
        child: EmptyState(icon: Icons.swap_vert, text: l.emptyTransfers),
      ),
    );
  }
}

/// «Общие»: «Я поделился» and «Доступные мне» (stage 6).
class SharedScreen extends StatelessWidget {
  const SharedScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: Text(l.navShared),
          actions: const [ProfileAvatar()],
          bottom: TabBar(
            tabs: [
              Tab(text: l.sharedByMe),
              Tab(text: l.sharedWithMe),
            ],
          ),
        ),
        body: BannerSlot(
          child: _TabPages(
            children: [
              EmptyState(icon: Icons.share_outlined, text: l.emptyShared),
              EmptyState(icon: Icons.people_outline, text: l.emptyShared),
            ],
          ),
        ),
      ),
    );
  }
}

/// «Ещё» (requirements 8.2).
class MoreScreen extends ConsumerWidget {
  const MoreScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = MnemosL10n.of(context);
    final dot = recoveryKeyDotLabel(context, ref);
    Widget tile(IconData icon, String label, String path) => ListTile(
      key: ValueKey('more-$path'),
      leading: MarkDot(
        label: path == '/more/settings' ? dot : null,
        child: Icon(icon),
      ),
      title: Text(label),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => context.go(path),
    );
    return Scaffold(
      appBar: AppBar(title: Text(l.navMore), actions: const [ProfileAvatar()]),
      body: BannerSlot(
        child: ListView(
          padding: const EdgeInsets.only(bottom: toastClearance),
          children: [
            for (final e in [
              Extra.deviceBackup,
              Extra.freeSpace,
              Extra.hidden,
              Extra.trash,
              Extra.export,
            ])
              tile(e.icon, e.label(l), e.path),
            const Divider(),
            tile(Icons.settings_outlined, l.navSettings, '/more/settings'),
            tile(Icons.info_outline, l.navAbout, '/more/about'),
          ],
        ),
      ),
    );
  }
}

/// A screen of a later stage.
class ExtraScreen extends StatelessWidget {
  const ExtraScreen({super.key, required this.extra});

  final Extra extra;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(extra.label(l)),
        actions: const [ProfileAvatar()],
      ),
      body: BannerSlot(
        child: EmptyState(icon: extra.icon, text: l.emptyScreen),
      ),
    );
  }
}
