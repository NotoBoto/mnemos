import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../widgets/banners.dart';

import '../../l10n/gen/mnemos_localizations.dart';

/// What happened to the Telegram account (MNEMOS_REQUIREMENTS.md 3.9;
/// the core's `AccountStatus` without "ok"). The UI package does not know
/// the core; the app maps one to the other.
enum AccountNoticeKind { spam, frozen, gone, sessionEnded }

/// The official bot that tells the restriction status and takes appeals.
const spamBotLink = 'https://t.me/SpamBot';

/// The texts of one notice: what happened, what still works, what to do.
final class AccountNoticeText {
  const AccountNoticeText(this.title, this.what, this.works, this.todo);
  final String title;
  final String what;
  final String works;
  final String todo;

  factory AccountNoticeText.of(
    MnemosL10n l,
    AccountNoticeKind kind, {
    int recheckHours = 6,
  }) => switch (kind) {
    AccountNoticeKind.spam => AccountNoticeText(
      l.accSpamTitle,
      l.accSpamWhat,
      l.accSpamWorks(l.nHours(recheckHours)),
      l.accSpamTodo,
    ),
    AccountNoticeKind.frozen => AccountNoticeText(
      l.accFrozenTitle,
      l.accFrozenWhat,
      l.accFrozenWorks,
      l.accFrozenTodo,
    ),
    AccountNoticeKind.gone => AccountNoticeText(
      l.accGoneTitle,
      l.accGoneWhat,
      l.accGoneWorks,
      l.accGoneTodo,
    ),
    AccountNoticeKind.sessionEnded => AccountNoticeText(
      l.accSessionTitle,
      l.accSessionWhat,
      l.accSessionWorks,
      l.accSessionTodo,
    ),
  };
}

/// Opens [url] outside the app (browser or Telegram); false when it could
/// not. The app passes `url_launcher` (owner's decision 15.12.2026).
typedef LinkOpener = Future<bool> Function(String url);

/// The full message about an account problem (requirements 3.9): what
/// happened, what still works, what to do, with the link to open and to
/// copy (＠SpamBot, or the appeal link Telegram gave with a freeze). The
/// badge in «Здоровье хранилища» comes with stage 5.
class AccountNotice extends StatelessWidget {
  const AccountNotice({
    super.key,
    required this.kind,
    this.recheckHours = 6,
    this.appealLink,
    this.onOpenLink,
    this.onRelogin,
  });

  final AccountNoticeKind kind;
  final int recheckHours;

  /// [AccountNoticeKind.sessionEnded]: «Войти снова» right here
  /// (requirements 8.4; the user's live run of 18.12.2026).
  final VoidCallback? onRelogin;

  /// From Telegram with a freeze; null: the ＠SpamBot link is offered.
  final String? appealLink;

  /// Null: only «copy» is offered.
  final LinkOpener? onOpenLink;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final theme = Theme.of(context);
    final t = AccountNoticeText.of(l, kind, recheckHours: recheckHours);
    final link = switch (kind) {
      AccountNoticeKind.frozen => appealLink ?? spamBotLink,
      AccountNoticeKind.spam => spamBotLink,
      _ => null,
    };
    final appeal = kind == AccountNoticeKind.frozen && appealLink != null;
    Widget section(String label, String text) => Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Semantics(
            header: true,
            child: Text(label, style: theme.textTheme.titleSmall),
          ),
          const SizedBox(height: 4),
          Text(text, style: theme.textTheme.bodyMedium),
        ],
      ),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          header: true,
          child: Text(t.title, style: theme.textTheme.titleLarge),
        ),
        const SizedBox(height: 8),
        Text(t.what, style: theme.textTheme.bodyMedium),
        section(l.accWorksLabel, t.works),
        section(l.accTodoLabel, t.todo),
        if (kind == AccountNoticeKind.sessionEnded && onRelogin != null) ...[
          const SizedBox(height: 16),
          FilledButton.icon(
            key: const ValueKey('account-relogin'),
            icon: const Icon(Icons.login),
            label: Text(l.accLoginAgain),
            onPressed: onRelogin,
          ),
        ],
        if (link != null) ...[
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (onOpenLink case final open?)
                FilledButton.icon(
                  key: const ValueKey('account-open-link'),
                  icon: const Icon(Icons.open_in_new),
                  label: Text(appeal ? l.accOpenAppeal : l.accOpenSpamBot),
                  onPressed: () async {
                    var opened = false;
                    try {
                      opened = await open(link);
                    } on Object {
                      opened = false;
                    }
                    if (opened) return;
                    await Clipboard.setData(ClipboardData(text: link));
                    if (!context.mounted) return;
                    ScaffoldMessenger.maybeOf(context)?.replaceSnackBar(
                      SnackBar(content: Text(l.accOpenFailed)),
                    );
                  },
                ),
              OutlinedButton.icon(
                key: const ValueKey('account-copy-link'),
                icon: const Icon(Icons.copy),
                label: Text(appeal ? l.accCopyAppeal : l.accCopySpamBot),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: link));
                  if (!context.mounted) return;
                  ScaffoldMessenger.maybeOf(context)
                      ?.replaceSnackBar(SnackBar(content: Text(l.accCopied)));
                },
              ),
            ],
          ),
        ],
      ],
    );
  }
}

/// A one-line banner above the sections; [onDetails] opens [AccountNotice].
class AccountBanner extends StatelessWidget {
  const AccountBanner({
    super.key,
    required this.kind,
    required this.onDetails,
    this.profileName,
  });

  final AccountNoticeKind kind;
  final VoidCallback onDetails;

  /// Named when there is more than one profile (review of 3d).
  final String? profileName;

  @override
  Widget build(BuildContext context) {
    final l = MnemosL10n.of(context);
    final s = Theme.of(context).colorScheme;
    final t = AccountNoticeText.of(l, kind);
    // Announced when it appears (screen readers, 8.7).
    return Semantics(
      liveRegion: true,
      // Rounded and inset like the other banners, under the screen title
      // (requirements 8.1, the user's check of 19.12.2026).
      child: Material(
        color: s.errorContainer,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
          child: Row(
            children: [
              Icon(Icons.report_outlined, color: s.onErrorContainer),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  profileName == null
                      ? t.title
                      : l.accBannerOfProfile(profileName!, t.title),
                  style: TextStyle(color: s.onErrorContainer),
                ),
              ),
              TextButton(
                key: const ValueKey('account-details'),
                style: TextButton.styleFrom(
                  foregroundColor: s.onErrorContainer,
                ),
                onPressed: onDetails,
                child: Text(l.accDetails),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Opens [AccountNotice] in a dialog.
Future<void> showAccountNotice(
  BuildContext context, {
  required AccountNoticeKind kind,
  int recheckHours = 6,
  String? appealLink,
  LinkOpener? onOpenLink,
  VoidCallback? onRelogin,
}) => showDialog<void>(
  context: context,
  builder: (context) => AlertDialog(
    content: SingleChildScrollView(
      child: AccountNotice(
        kind: kind,
        recheckHours: recheckHours,
        appealLink: appealLink,
        onOpenLink: onOpenLink,
        // The dialog closes, then the login opens.
        onRelogin: onRelogin == null
            ? null
            : () {
                Navigator.of(context).pop();
                onRelogin();
              },
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: Text(MaterialLocalizations.of(context).closeButtonLabel),
      ),
    ],
  ),
);
