import 'dart:ui' show FlutterView;

import 'package:flutter/foundation.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/widgets.dart';

enum _Kind { region, field, toast }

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
  }) : _kind = _Kind.region;

  /// The error [text] of the text field [child]. Flutter marks it as a live
  /// region only where the system takes no announcements (Android) and leaves
  /// the rest to the app. No mark here: it would fall on what is around the
  /// field, its whole dialog.
  const LiveRegion.field({super.key, required this.text, required this.child})
    : live = true,
      countdown = false,
      _kind = _Kind.field;

  /// The content of a toast: Flutter marks the toast itself.
  const LiveRegion.toast({super.key, required this.text, required this.child})
    : live = true,
      countdown = false,
      _kind = _Kind.toast;

  /// What to announce; null or empty: nothing now.
  final String? text;

  /// Whether it is said at all; otherwise only [child].
  final bool live;

  /// [text] counts the time down: announced once, not every second.
  final bool countdown;

  final _Kind _kind;
  final Widget child;

  @override
  State<LiveRegion> createState() => _LiveRegionState();
}

class _LiveRegionState extends State<LiveRegion> {
  String? _said;

  /// The first text of the countdown now shown; the later ones are silent.
  String? _counted;
  bool get _silent => widget.countdown && widget.text != _counted;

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
    // Not from a hidden section, nor from behind the app lock.
    if (!TickerMode.valuesOf(context).enabled) return;
    _counted = widget.countdown ? _counted ?? widget.text : null;
    final announced = widget._kind == _Kind.field
        ? MediaQuery.supportsAnnounceOf(context)
        : defaultTargetPlatform == TargetPlatform.windows;
    if (!announced) return;
    final text = widget.live ? widget.text : null;
    if (text == _said || _silent) return;
    _said = text;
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
  Widget build(BuildContext context) => widget._kind == _Kind.region
      ? Semantics(liveRegion: widget.live && !_silent, child: widget.child)
      : widget.child;
}
