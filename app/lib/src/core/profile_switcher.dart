// The profile switcher (requirements 3.6; design review: the avatar on the
// right of the section headers): the current profile's letter; the sheet
// lists the profiles, switches with one tap and adds one through the
// first-run wizard. Until stage 7 only the current profile is open
// (startupProvider closes the others).
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_core/mnemos_core.dart' show Profile;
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
          child: ExcludeSemantics(child: Text(profileLetter(current.name))),
        ),
      ),
    );
  }
}

/// Before switching away from [from]: work going on in it is said first,
/// it stops and goes on when the user comes back (review of 4d-1). False:
/// the user stays.
Future<bool> confirmLeave(
  BuildContext context,
  WidgetRef ref,
  ProfileRecord? from,
) async {
  final open = from == null
      ? null
      : ref.read(sessionsProvider).value?[from.id]?.profile;
  if (open == null || !profileBusy(open)) return true;
  final l = MnemosL10n.of(context);
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(l.pfBusyTitle),
      content: Text(l.pfBusyText(from!.name)),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(c, false),
          child: Text(l.cancel),
        ),
        FilledButton(
          key: const ValueKey('profile-switch-anyway'),
          onPressed: () => Navigator.pop(c, true),
          child: Text(l.pfSwitch),
        ),
      ],
    ),
  );
  return ok == true;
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

  /// Switches to [to]; work going on in [from] is said first: it stops and
  /// goes on when the user comes back (review of 4d-1).
  Future<void> _switch(
    BuildContext context,
    WidgetRef ref,
    ProfileRecord to,
    ProfileRecord? from,
  ) async {
    final navigator = Navigator.of(context);
    if (to.id == from?.id) {
      navigator.pop();
      return;
    }
    if (!await confirmLeave(context, ref, from)) return;
    if (navigator.mounted) navigator.pop();
    await ref.read(profilesProvider.notifier).setDefault(to.id);
  }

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
              leading: CircleAvatar(
                child: ExcludeSemantics(child: Text(profileLetter(p.name))),
              ),
              title: Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: p.id == current?.id ? Text(l.pfCurrent) : null,
              selected: p.id == current?.id,
              trailing: p.id == current?.id ? const Icon(Icons.check) : null,
              onTap: () => _switch(context, ref, p, current),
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

/// Work that a switch would stop: something running, or a main key change
/// not re-encrypted yet.
bool profileBusy(Profile p) {
  if (!p.isIdle || p.rotationPending) return true;
  // Not `reencrypted`: never true when the progress is not known here
  // (CRYPTO-4.5-g).
  return p.rotationStatus().remaining > 0;
}
