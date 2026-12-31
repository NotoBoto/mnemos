import 'dart:ui' show FlutterView;

import 'package:flutter/foundation.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/widgets.dart';

/// [child], said by a screen reader when it appears and when [text]
/// changes (requirements 8.7).
///
/// Flutter for Windows drops [SemanticsFlags.isLiveRegion]: its bridge never
/// tells the system of a live region, new or changed (recorded window events,
/// 31.12.2026, Flutter 3.50.3). There [text] is announced instead; only
/// there, so that TalkBack does not say it twice.
class LiveRegion extends StatefulWidget {
  const LiveRegion({
    super.key,
    required this.text,
    this.live = true,
    this.countdown = false,
    required this.child,
  });

  /// What to announce; null or empty: nothing now.
  final String? text;

  /// Whether it is said at all; otherwise only [child].
  final bool live;

  /// [text] counts the time down: announced once, not every second.
  final bool countdown;
  final Widget child;

  @override
  State<LiveRegion> createState() => _LiveRegionState();
}

class _LiveRegionState extends State<LiveRegion> {
  String? _said;
  bool _counting = false;

  /// Texts of this frame, by window. Sent as one: the Windows engine keeps
  /// only the last announcement, the second would replace the first.
  static final _pending = <FlutterView, Set<String>>{};

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _announce();
  }

  @override
  void didUpdateWidget(LiveRegion oldWidget) {
    super.didUpdateWidget(oldWidget);
    _announce();
  }

  void _announce() {
    if (defaultTargetPlatform != TargetPlatform.windows) return;
    // Not from a hidden section, nor from behind the app lock.
    if (!TickerMode.valuesOf(context).enabled) return;
    final text = widget.live ? widget.text : null;
    if (text == _said || (widget.countdown && _counting)) return;
    _said = text;
    _counting = widget.countdown;
    if (text == null || text.isEmpty) return;
    final direction = Directionality.of(context);
    if (_pending.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final all = Map.of(_pending);
        _pending.clear();
        for (final MapEntry(key: view, value: texts) in all.entries) {
          SemanticsService.sendAnnouncement(view, texts.join('\n'), direction);
        }
      });
    }
    (_pending[View.of(context)] ??= {}).add(text);
  }

  @override
  Widget build(BuildContext context) =>
      Semantics(liveRegion: widget.live, child: widget.child);
}
