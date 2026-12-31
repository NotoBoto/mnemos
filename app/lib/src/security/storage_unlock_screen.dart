// The storage password after the keys changed elsewhere (stage 3 review,
// B4): CRYPTO-4.5-b (the master key was changed on another device; sync
// stops until the new password) and CRYPTO-4.3-f («Ключи хранилища
// изменены не этим приложением»; the profile sends nothing until the
// current password). The banner above the sections opens this screen; the
// password (or the recovery key) goes to `Profile.unlock`, and the key ring
// is stored by `KeysChanged` (CRYPTO-10-a). Built from existing parts: no
// mockup yet (notes for the designer in the session notes).

import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../core/core_providers.dart';
import '../core/sessions.dart';
import '../lock/app_lock.dart';
import '../lock/lock_providers.dart';
import '../lock/lock_screen.dart' show pauseText;
import '../lock/secret_screen.dart';

/// Profiles that wait for their storage password, by id.
class KeysNotices extends Notifier<Map<String, KeysNotice>> {
  @override
  Map<String, KeysNotice> build() => const {};

  void set(String profile, KeysNotice? notice) {
    if (state[profile] == notice) return;
    final next = {...state};
    if (notice == null) {
      next.remove(profile);
    } else {
      next[profile] = notice;
    }
    state = next;
  }

  void clear(String profile) => set(profile, null);
}

final keysNoticesProvider =
    NotifierProvider<KeysNotices, Map<String, KeysNotice>>(KeysNotices.new);

/// CRYPTO-4.4-a (review of PR 68, second check, М2): profiles whose new
/// `keys.bin` cannot be confirmed ([Profile.keysCopyStuck]), by id.
class KeysCopyStuckNotices extends Notifier<Map<String, KeysCopyKind>> {
  @override
  Map<String, KeysCopyKind> build() => const {};

  void set(String profile, KeysCopyKind? kind) {
    if (state[profile] == kind) return;
    final next = {...state};
    if (kind == null) {
      next.remove(profile);
    } else {
      next[profile] = kind;
    }
    state = next;
  }
}

final keysCopyStuckProvider =
    NotifierProvider<KeysCopyStuckNotices, Map<String, KeysCopyKind>>(
      KeysCopyStuckNotices.new,
    );

/// What the screen needs from the profile; tests give a fake.
abstract interface class KeysUnlock {
  /// Throws [WrongPasswordException] / [WrongRecoveryKeyException]; other
  /// errors (no network, the file not found) are not a wrong try.
  Future<void> withPassword(Uint8List password);
  Future<void> withWords(List<String> words);
}

final class ProfileKeysUnlock implements KeysUnlock {
  ProfileKeysUnlock(this.profile, this.crypto);
  final Profile profile;
  final CryptoPrimitives crypto;

  @override
  Future<void> withPassword(Uint8List password) async {
    try {
      await _unlock(() => profile.unlock(password: password));
    } finally {
      password.fillRange(0, password.length, 0);
    }
  }

  /// [Profile.unlock] syncs after the keys are accepted: a failure of that
  /// sync is not a failed try (review of PR 68, 5). The secret was right
  /// only if the profile waited for it before and no longer does (the
  /// second review: a profile that did not wait gains nothing from an
  /// error — it is no success and resets no PIN tries).
  Future<void> _unlock(Future<void> Function() unlock) async {
    final waited = profile.needsPassword || profile.keysHeld;
    try {
      await unlock();
    } on WrongPasswordException {
      rethrow;
    } on WrongRecoveryKeyException {
      rethrow;
    } on Object {
      if (!waited || profile.needsPassword || profile.keysHeld) rethrow;
    }
  }

  @override
  Future<void> withWords(List<String> words) async {
    final RecoveryKey rk;
    try {
      rk = RecoveryKey.fromWords(crypto, words);
    } on Object {
      throw const WrongRecoveryKeyException();
    } finally {
      words.fillRange(0, words.length, '');
    }
    try {
      await _unlock(() => profile.unlock(recoveryKey: rk));
    } finally {
      rk.dispose();
    }
  }
}

/// The open profile [id], or null.
final keysUnlockProvider = Provider.family<KeysUnlock?, String>((ref, id) {
  final sessions = ref.watch(sessionsProvider).value;
  final crypto = ref.watch(cryptoProvider).value;
  final open = sessions?[id];
  if (open == null || crypto == null) return null;
  return ProfileKeysUnlock(open.profile, crypto);
});

/// The banner above the sections while a profile waits for its password,
/// or (CRYPTO-4.4-a, М2; [copyStuck]) while the new `keys.bin` of its own
/// change cannot be confirmed: then a warning without an action.
class KeysNoticeBanner extends StatelessWidget {
  const KeysNoticeBanner({
    super.key,
    required KeysNotice this.notice,
    required VoidCallback this.onEnter,
    this.profileName,
  }) : copyStuck = null;

  const KeysNoticeBanner.copyStuck({
    super.key,
    required KeysCopyKind this.copyStuck,
    this.profileName,
  }) : notice = null,
       onEnter = null;

  final KeysNotice? notice;
  final VoidCallback? onEnter;
  final KeysCopyKind? copyStuck;

  /// Said when the device has several profiles.
  final String? profileName;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final stuck = copyStuck;
    if (stuck != null) {
      final text = switch (stuck) {
        KeysCopyKind.password => l.keysBannerCopyStuck,
        KeysCopyKind.recoveryKey => l.keysBannerCopyStuckKey,
        KeysCopyKind.firstPassword => l.keysBannerCopyStuckFirst,
      };
      return SeverityBanner(
        key: const ValueKey('keys-copy-stuck'),
        severity: Severity.risk,
        text: profileName == null ? text : '$profileName: $text',
      );
    }
    final text = switch (notice!) {
      KeysNotice.passwordNeeded => l.keysBannerNeed,
      KeysNotice.keysNotAccepted => l.keysBannerHeld,
    };
    // A key change elsewhere is a wait for the user; keys changed outside
    // the app are a warning (CRYPTO-4.3-f).
    return SeverityBanner(
      key: const ValueKey('keys-notice'),
      severity: notice == KeysNotice.keysNotAccepted
          ? Severity.risk
          : Severity.waiting,
      text: profileName == null ? text : '$profileName: $text',
      actions: [
        TextButton(
          key: const ValueKey('keys-notice-enter'),
          onPressed: onEnter,
          child: Text(l.keysBannerAction),
        ),
      ],
    );
  }
}

/// Opens the screen for [profile].
void openStorageUnlock(BuildContext context, String profile) =>
    context.push('/more/settings/storage-unlock/$profile');

class StorageUnlockScreen extends ConsumerStatefulWidget {
  const StorageUnlockScreen({super.key, required this.profile});
  final String profile;

  @override
  ConsumerState<StorageUnlockScreen> createState() =>
      _StorageUnlockScreenState();
}

class _StorageUnlockScreenState extends ConsumerState<StorageUnlockScreen> {
  final _field = TextEditingController();
  bool _usesKey = false;
  bool _busy = false;
  bool _done = false;
  String? _error;

  @override
  void dispose() {
    _field.clear();
    _field.dispose();
    super.dispose();
  }

  Future<void> _enter(KeysUnlock keys) async {
    final l = MnemosL10n.of(context);
    // The password as typed (never trimmed: a space may be part of it);
    // the words split as the recovery key is entered elsewhere.
    final text = _field.text;
    if (text.trim().isEmpty || _busy) return;
    final usesKey = _usesKey;
    // The words are checked before the try (as everywhere a key is typed):
    // a typo, a word missing or a Cyrillic twin is not a wrong try and
    // never leads to the wipe (stage 3 review of PR 68, 2). The field is
    // kept so the word can be fixed.
    List<String>? words;
    if (usesKey) {
      final crypto = await ref.read(cryptoProvider.future);
      if (!mounted) return;
      final w = normalizeRecoveryWords(text);
      final problem = checkRecoveryWords(crypto, w);
      if (problem != null) {
        w.fillRange(0, w.length, '');
        setState(
          () => _error = switch (problem) {
            RecoveryWordCount(:final count) => l.frWordsCount(count),
            RecoveryUnknownWord(:final number, :final word) => l.frWordUnknown(
              number,
              word,
            ),
            RecoveryChecksum() => l.frWordsChecksum,
          },
        );
        return;
      }
      words = w;
    }
    _field.clear();
    setState(() {
      _busy = true;
      _error = null;
    });
    String? error;
    var done = false;
    try {
      final lock = await ref.read(appLockProvider.future);
      // Counted like a wrong PIN, as every storage password typed into an
      // open app (requirements 8.5): no free guessing.
      final r = await lock.checkStorageSecret(() async {
        try {
          if (words != null) {
            await keys.withWords(words);
          } else {
            // CRYPTO-4.1-a: NFKC, then UTF-8.
            await keys.withPassword(passwordBytes(text));
          }
          return true;
        } on WrongPasswordException {
          return false;
        } on WrongRecoveryKeyException {
          return false;
        }
      });
      switch (r) {
        case Unlocked():
          done = true;
        case WrongSecret():
          error = l.secGateWrong;
        case WaitBeforeTry(:final remaining):
          error = l.lkWait(pauseText(l, remaining));
        case DataWiped():
          error = l.lkWiped;
      }
    } on StateError {
      error = l.keysUnlockNotFound;
    } on Object {
      error = l.secGateUnavailable;
    }
    if (done) ref.read(keysNoticesProvider.notifier).clear(widget.profile);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _done = done;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final keys = ref.watch(keysUnlockProvider(widget.profile));
    final notice = ref.watch(keysNoticesProvider)[widget.profile];
    return Scaffold(
      appBar: AppBar(title: Text(l.keysUnlockTitle)),
      body: BannerSlot(
        except: const {BannerTopic.keys},
        child: keys == null
            ? Center(child: Text(l.secNoProfile))
            : ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  if (_done)
                    SeverityBanner(
                      key: const ValueKey('keys-unlock-done'),
                      severity: Severity.info,
                      text: l.keysUnlockDone,
                    )
                  else ...[
                    Text(
                      notice == KeysNotice.keysNotAccepted
                          ? l.keysUnlockHeldText
                          : l.keysUnlockNeedText,
                    ),
                    const SizedBox(height: 16),
                    _input(l, keys),
                  ],
                ],
              ),
      ),
    );
  }

  Widget _input(MnemosL10n l, KeysUnlock keys) {
    final field = LiveRegion.field(
      text: _error,
      child: TextField(
        key: const ValueKey('keys-unlock-field'),
        controller: _field,
        obscureText: !_usesKey,
        enabled: !_busy,
        enableSuggestions: false,
        autocorrect: false,
        keyboardType: _usesKey ? TextInputType.visiblePassword : null,
        minLines: 1,
        maxLines: _usesKey ? 4 : 1,
        autofillHints: _usesKey ? null : const [AutofillHints.password],
        decoration: InputDecoration(
          labelText: _usesKey ? l.secGateKey : l.lkStoragePassword,
          border: const OutlineInputBorder(),
          errorText: _error,
          errorMaxLines: 3,
        ),
        onSubmitted: (_) => _enter(keys),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // The password and the key typed here are out of captures (8.5).
        SecretScreen(child: field),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton(
            key: const ValueKey('keys-unlock-mode'),
            onPressed: _busy
                ? null
                : () => setState(() {
                    _usesKey = !_usesKey;
                    _field.clear();
                    _error = null;
                  }),
            child: Text(_usesKey ? l.secGateUsePassword : l.secGateUseKey),
          ),
        ),
        const SizedBox(height: 8),
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: FilledButton(
            key: const ValueKey('keys-unlock-enter'),
            onPressed: _busy ? null : () => _enter(keys),
            child: Text(_busy ? l.lkChecking : l.secGateCheck),
          ),
        ),
      ],
    );
  }
}
