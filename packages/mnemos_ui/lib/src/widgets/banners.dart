// Banners of the app under a screen's title, and toasts that replace each
// other (requirements 8.1, «Плашки», «Всплывающие сообщения»; the user's
// check of 19.12.2026).

import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import '../../l10n/gen/mnemos_localizations.dart';
import 'live_region.dart';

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
              child: _BannerScroll(banners: shown),
            ),
          ),
          Expanded(child: child),
        ],
      ),
    );
  }
}

/// The banners, one under another. While there is more below, the lower
/// edge fades out under a button that scrolls to the next one (requirements
/// 8.1, the user's decision of 31.12.2026).
class _BannerScroll extends StatefulWidget {
  const _BannerScroll({required this.banners});

  final List<Widget> banners;

  @override
  State<_BannerScroll> createState() => _BannerScrollState();
}

class _BannerScrollState extends State<_BannerScroll> {
  static const double _top = 8;
  static const double _fade = 56;

  final _scroll = ScrollController();
  final _column = GlobalKey();
  final _banners = FocusNode(canRequestFocus: false, skipTraversal: true);
  final _arrow = FocusNode();
  bool _more = false;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_focusMoved);
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_focusMoved);
    _banners.dispose();
    _arrow.dispose();
    _scroll.dispose();
    super.dispose();
  }

  bool _measured(ScrollMetrics m) {
    final more = m.extentAfter > 1;
    if (more != _more) {
      if (!more && _arrow.hasFocus) _focusLast();
      setState(() => _more = more);
    }
    return false;
  }

  /// The top of [node] in the area.
  double _topOf(FocusNode node) => (context.findRenderObject()! as RenderBox)
      .globalToLocal(node.rect.topLeft)
      .dy;

  /// Tab brings a control to the very edge, under the fade: scrolled on
  /// until it is clear.
  void _focusMoved() {
    final node = FocusManager.instance.primaryFocus;
    if (!mounted || !_more || node == null || !_banners.hasFocus) return;
    final p = _scroll.position;
    final top = _topOf(node);
    final hidden = top + node.rect.height - (p.viewportDimension - _fade);
    // On a very low area its top stays in view rather than its bottom.
    final by = math.min(hidden, top);
    if (by > 0) p.jumpTo(math.min(p.pixels + by, p.maxScrollExtent));
  }

  /// The arrow goes with the focus on it: to the last banner's first
  /// control in view, or Tab would start again from the first banner.
  void _focusLast() {
    final all = _banners.traversalDescendants;
    if (all.isEmpty) return;
    final flex = _column.currentContext!.findRenderObject()! as RenderFlex;
    final last = (flex.lastChild!.parentData! as FlexParentData).offset.dy;
    final from = math.max(0, last + _top - _scroll.position.pixels);
    all
        .firstWhere((n) => _topOf(n) >= from, orElse: () => all.last)
        .requestFocus();
  }

  void _next() {
    final p = _scroll.position;
    // A banner higher than the area is read in steps, none of it skipped:
    // what was under the fade is at the top next.
    var to =
        p.pixels +
        math.max(p.viewportDimension - _fade, p.viewportDimension / 3);
    (_column.currentContext!.findRenderObject()! as RenderFlex).visitChildren((
      c,
    ) {
      final y = (c.parentData! as FlexParentData).offset.dy;
      if (y > 0 && y + _top > p.pixels + 1) to = math.min(to, y + _top);
    });
    to = math.min(to, p.maxScrollExtent);
    if (MediaQuery.disableAnimationsOf(context)) {
      p.jumpTo(to);
    } else {
      p.animateTo(
        to,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final background = Theme.of(context).scaffoldBackgroundColor;
    return Stack(
      fit: StackFit.passthrough,
      children: [
        NotificationListener<ScrollMetricsNotification>(
          onNotification: (n) => _measured(n.metrics),
          child: NotificationListener<ScrollUpdateNotification>(
            onNotification: (n) => _measured(n.metrics),
            child: SingleChildScrollView(
              controller: _scroll,
              padding: const EdgeInsets.fromLTRB(12, _top, 12, 0),
              child: Focus(
                focusNode: _banners,
                child: Column(
                  key: _column,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (i, b) in widget.banners.indexed)
                      Padding(
                        padding: EdgeInsets.only(top: i == 0 ? 0 : 8),
                        child: b,
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (_more) ...[
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: _fade,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [background.withValues(alpha: 0), background],
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Center(
              child: IconButton.filled(
                key: const ValueKey('banners-next'),
                focusNode: _arrow,
                tooltip: MnemosL10n.of(context).bannersNext,
                onPressed: _next,
                icon: const Icon(Icons.arrow_downward),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// Room under the last item of a list, so that a toast does not hide it:
/// the list scrolls it up above the toast (requirements 8.1).
const double toastClearance = 80;

extension ReplaceSnackBar on ScaffoldMessengerState {
  /// Shows [bar] at once in place of the one shown and of those waiting:
  /// a new toast replaces the old, never queues (requirements 8.1). Said on
  /// Windows too ([LiveRegion]). Of [bar] only the key, the content, the
  /// action and the duration are used.
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason> replaceSnackBar(
    SnackBar bar,
  ) {
    clearSnackBars();
    removeCurrentSnackBar();
    final content = bar.content;
    return showSnackBar(
      SnackBar(
        key: bar.key,
        content: LiveRegion.toast(
          text: content is Text ? content.data : null,
          child: content,
        ),
        action: bar.action,
        duration: bar.duration,
      ),
    );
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
