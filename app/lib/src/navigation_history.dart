// Back and forward through the app's history, like in a browser
// (requirements 8.3; owner's decision 15.12.2026): the side mouse buttons
// XButton1 and XButton2 on a PC. go_router has no "forward", so the app
// keeps its own list of places.

import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:go_router/go_router.dart';

/// The places the user went to, in order. Listens to the router: every
/// new location is recorded; going back or forward is not recorded again;
/// a new location after «back» drops «forward».
final class NavigationHistory extends ChangeNotifier {
  NavigationHistory(
    this.router, {
    PopupTracker? popups,
    this.apart = const {'/welcome'},
  }) : popups = popups ?? PopupTracker() {
    _current = _location;
    router.routerDelegate.addListener(_onChange);
  }

  /// Older places beyond this are forgotten.
  static const int limit = 100;

  final GoRouter router;

  /// Places outside the history: entering or leaving one forgets it all.
  /// The first-run wizard: «back» after it must not start it again, and
  /// nothing before it is a place to return to (review of 3b PR 3).
  final Set<String> apart;

  final List<String> _back = [];
  final List<String> _forward = [];
  String? _current;

  /// The location a [back] or [forward] asked for, until the router gets
  /// there or the frame ends (a redirect may land elsewhere, or nowhere new:
  /// neither is a new place).
  String? _expected;

  /// Counts dialogs and other popups of the root navigator: a side button
  /// closes the popup instead of navigating under it (review of 3b PR 1).
  final PopupTracker popups;

  bool get canGoBack => _back.isNotEmpty;
  bool get canGoForward => _forward.isNotEmpty;

  String? get _location {
    final config = router.routerDelegate.currentConfiguration;
    return config.isEmpty ? null : config.uri.toString();
  }

  void _onChange() {
    final loc = _location;
    if (loc == null) return;
    if (_expected != null) {
      // Where back/forward was going (or a redirect of it): not new.
      _expected = null;
      _current = loc;
      notifyListeners();
      return;
    }
    if (loc == _current) return;
    final previous = _current;
    if (apart.contains(loc) || (previous != null && apart.contains(previous))) {
      _back.clear();
      _forward.clear();
      _current = loc;
      notifyListeners();
      return;
    }
    if (previous != null) {
      _back.add(previous);
      if (_back.length > limit) _back.removeAt(0);
    }
    _forward.clear();
    _current = loc;
    notifyListeners();
  }

  /// Goes to the previous place; false when there is none.
  bool back() {
    if (_back.isEmpty) return false;
    final target = _back.removeLast();
    final here = _current;
    if (here != null) _forward.add(here);
    _goTo(target);
    return true;
  }

  /// Goes to the place [back] left; false when there is none.
  bool forward() {
    if (_forward.isEmpty) return false;
    final target = _forward.removeLast();
    final here = _current;
    if (here != null) _back.add(here);
    _goTo(target);
    return true;
  }

  void _goTo(String location) {
    // The target is current at once: a second click before the router
    // arrives goes one step further, not to the same place again.
    _current = location;
    _expected = location;
    router.go(location);
    SchedulerBinding.instance
      ..addPostFrameCallback((_) => _expected = null)
      ..ensureVisualUpdate();
    notifyListeners();
  }

  /// Side button «back»: closes an open popup first.
  void mouseBack() {
    if (popups.closeTop()) return;
    back();
  }

  /// Side button «forward»: ignored while a popup is open.
  void mouseForward() {
    if (popups.open) return;
    forward();
  }

  @override
  void dispose() {
    router.routerDelegate.removeListener(_onChange);
    super.dispose();
  }
}

/// Turns the side mouse buttons into [NavigationHistory.back] and
/// [NavigationHistory.forward] while [enabled]. Other buttons and touches
/// pass through untouched.
class MouseBackForward extends StatelessWidget {
  const MouseBackForward({
    super.key,
    required this.history,
    required this.enabled,
    required this.child,
  });

  final NavigationHistory history;
  final bool enabled;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!enabled) return child;
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (e) {
        if (e.kind != PointerDeviceKind.mouse) return;
        if (e.buttons & kBackMouseButton != 0) {
          history.mouseBack();
        } else if (e.buttons & kForwardMouseButton != 0) {
          history.mouseForward();
        }
      },
      child: child,
    );
  }
}

/// Popups (dialogs, menus, sheets) of the navigator it observes.
final class PopupTracker extends NavigatorObserver {
  final List<Route<dynamic>> _popups = [];

  bool get open => _popups.isNotEmpty;

  /// Closes the newest popup like the system «back»; false if none.
  bool closeTop() {
    if (_popups.isEmpty) return false;
    final r = _popups.last;
    r.navigator?.maybePop();
    return true;
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PopupRoute) _popups.add(route);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _popups.remove(route);

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _popups.remove(route);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (oldRoute != null) _popups.remove(oldRoute);
    if (newRoute is PopupRoute) _popups.add(newRoute);
  }
}
