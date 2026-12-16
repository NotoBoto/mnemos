// The profile switcher (requirements 3.6; design review: the avatar on the
// right of the section headers): the current profile's letter; the sheet
// lists the profiles, switches with one tap and adds one through the
// first-run wizard. Until stage 7 only the current profile is open
// (startupProvider closes the others).
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../first_run/first_run_providers.dart';
import 'core_providers.dart';
import 'profiles.dart';

/// The first letter of [name], upper case; «?» for an empty one.
String profileLetter(String name) {
  final t = name.trim();
  if (t.isEmpty) return '?';
  return String.fromCharCode(t.runes.first).toUpperCase();
}

/// In the section headers: nothing without profiles (builds without
/// Telegram keys, the first run).
class ProfileAvatar extends ConsumerWidget {
  const ProfileAvatar({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final list = ref.watch(profilesProvider).value;
    final current = list?.defaultProfile;
    if (list == null || current == null) return const SizedBox.shrink();
    final l = MnemosL10n.of(context);
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsetsDirectional.only(end: 8),
      child: IconButton(
        key: const ValueKey('profile-avatar'),
        tooltip: l.pfAvatar(current.name),
        onPressed: () => showProfilesSheet(context),
        icon: CircleAvatar(
          radius: 16,
          backgroundColor: scheme.primaryContainer,
          foregroundColor: scheme.onPrimaryContainer,
          child: Text(profileLetter(current.name)),
        ),
      ),
    );
  }
}

Future<void> showProfilesSheet(BuildContext context) =>
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => const ProfilesSheet(),
    );

class ProfilesSheet extends ConsumerWidget {
  const ProfilesSheet({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = MnemosL10n.of(context);
    final list = ref.watch(profilesProvider).value ?? ProfileList.empty;
    final current = list.defaultProfile;
    final canAdd = ref.watch(telegramBuildProvider) != null;
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: Text(
              l.pfTitle,
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          for (final p in list.profiles)
            ListTile(
              key: ValueKey('profile-${p.id}'),
              leading: CircleAvatar(child: Text(profileLetter(p.name))),
              title: Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: p.id == current?.id ? Text(l.pfCurrent) : null,
              selected: p.id == current?.id,
              trailing: p.id == current?.id ? const Icon(Icons.check) : null,
              onTap: () async {
                Navigator.pop(context);
                if (p.id != current?.id) {
                  await ref.read(profilesProvider.notifier).setDefault(p.id);
                }
              },
            ),
          if (list.profiles.length > 1)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 4, 24, 8),
              child: Text(
                l.pfOneOpen,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          if (canAdd) ...[
            const Divider(),
            ListTile(
              key: const ValueKey('profile-add'),
              leading: const Icon(Icons.person_add_alt),
              title: Text(l.pfAdd),
              subtitle: Text(l.pfAddHint),
              onTap: () {
                Navigator.pop(context);
                context.go('/welcome');
              },
            ),
          ],
          const SizedBox(height: 8),
        ],
      ),
    );
  }
}
