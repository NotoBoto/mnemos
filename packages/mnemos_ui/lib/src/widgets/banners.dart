// Banners of the app under a screen's title, and toasts that replace each
// other (requirements 8.1, «Плашки», «Всплывающие сообщения»; the user's
// check of 19.12.2026).

import 'package:material_ui/material_ui.dart';

/// What a banner is about: a screen its button leads to hides it
/// ([BannerSlot.except]).
enum BannerTopic {
  /// The profile could not be opened (the Telegram session ended, …).
  startup,

  /// The storage password or the copy of `keys.bin` (CRYPTO-4.3-f, 4.4-a).
  keys,

  /// The channel stops writes (SYNC-13-b, SYNC-13-d).
  channel,

  /// The channel was public: change the main key (SYNC-13-e).
  publicAdvice,

  /// A restricted account (SYNC-13-c).
  account,

  /// A storage without a password: «Файлы можно потерять» (4.1).
  protect,

  /// The recovery key is not saved (4.1).
  recoveryKey,

  /// The last run ended with an error: the report is offered (8.6).
  crashReport,
}

/// One banner of [BannerHost].
@immutable
final class BannerEntry {
  const BannerEntry(this.topic, this.banner);
  final BannerTopic topic;
  final Widget banner;
}

/// The banners of the app, given to every screen below; each screen shows
/// them with [BannerSlot] under its title.
class BannerHost extends InheritedWidget {
  const BannerHost({super.key, required this.banners, required super.child});

  final List<BannerEntry> banners;

  static List<BannerEntry> of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<BannerHost>()?.banners ??
      const [];

  @override
  bool updateShouldNotify(BannerHost oldWidget) =>
      !identical(banners, oldWidget.banners);
}

/// The body of a screen with the banners of [BannerHost] above it: under
/// the app bar, so that the bar keeps them off the status bar; clear of
/// the side insets (landscape, a cut-out). The banners of [except] are
/// not shown: the screen is where their button leads.
class BannerSlot extends StatelessWidget {
  const BannerSlot({super.key, required this.child, this.except = const {}});

  final Widget child;
  final Set<BannerTopic> except;

  /// The banners take at most this part of the height; more scroll (font
  /// at 200 %, landscape).
  static const double maxShare = 0.5;

  @override
  Widget build(BuildContext context) {
    final shown = [
      for (final e in BannerHost.of(context))
        if (!except.contains(e.topic)) e.banner,
    ];
    if (shown.isEmpty) return child;
    return LayoutBuilder(
      builder: (context, box) => Column(
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: box.maxHeight * maxShare),
            child: SafeArea(
              top: false,
              bottom: false,
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (i, b) in shown.indexed)
                      Padding(
                        padding: EdgeInsets.only(top: i == 0 ? 0 : 8),
                        child: b,
                      ),
                  ],
                ),
              ),
            ),
          ),
          Expanded(child: child),
        ],
      ),
    );
  }
}

/// Room under the last item of a list, so that a toast does not hide it:
/// the list scrolls it up above the toast (requirements 8.1).
const double toastClearance = 80;

extension ReplaceSnackBar on ScaffoldMessengerState {
  /// Shows [bar] at once in place of the one shown and of those waiting:
  /// a new toast replaces the old, never queues (requirements 8.1).
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason> replaceSnackBar(
    SnackBar bar,
  ) {
    clearSnackBars();
    removeCurrentSnackBar();
    return showSnackBar(bar);
  }
}

/// [child] with a small dot when [label] is given: something there waits
/// for the user; [label] is what a screen reader says of it.
class MarkDot extends StatelessWidget {
  const MarkDot({super.key, required this.child, this.label});

  final Widget child;
  final String? label;

  @override
  Widget build(BuildContext context) {
    final label = this.label;
    if (label == null) return child;
    return Semantics(
      label: label,
      child: Badge(key: const ValueKey('mark-dot'), smallSize: 8, child: child),
    );
  }
}
