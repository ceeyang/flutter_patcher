import 'dart:async';

/// How long the bootstrap's observer of uncaught Dart errors stays on after
/// a patched start.
///
/// `FlutterPatcher.init` owns the window when the application calls it: it
/// closes at the first frame plus `verifyAfter` of foreground time. An
/// application that never calls `init` has [fallback] from the end of the
/// bootstrap.
class BootErrorWindow {
  BootErrorWindow({this.fallback = const Duration(seconds: 5)});

  final Duration fallback;

  void Function()? _stop;
  Timer? _timer;
  bool _owned = false;

  /// The observer is on; [stop] turns it off.
  void observing(void Function() stop) => _stop = stop;

  /// `FlutterPatcher.init` closes the window itself, with [close].
  void own() {
    _owned = true;
    _timer?.cancel();
    _timer = null;
  }

  /// The bootstrap is done: without an owner, [fallback] remains.
  void bootstrapped() {
    if (_owned || _stop == null) return;
    _timer = Timer(fallback, close);
  }

  void close() {
    _timer?.cancel();
    _timer = null;
    _stop?.call();
    _stop = null;
  }
}

/// The root isolate's window.
final BootErrorWindow bootErrorWindow = BootErrorWindow();
