import 'package:flutter_patcher/src/bootstrap/error_window.dart';
import 'package:flutter_test/flutter_test.dart';

const _fallback = Duration(milliseconds: 40);
Future<void> _pastFallback() => Future<void>.delayed(_fallback * 3);

void main() {
  test('without init the observer stops after the fallback', () async {
    var stopped = 0;
    final window = BootErrorWindow(fallback: _fallback)
      ..observing(() => stopped++)
      ..bootstrapped();
    expect(stopped, 0);
    await _pastFallback();
    expect(stopped, 1);
    window.close();
    expect(stopped, 1);
  });

  test('init owns the window: it closes when init says so', () async {
    var stopped = 0;
    final window = BootErrorWindow(fallback: _fallback)
      ..observing(() => stopped++)
      // The application's main calls init while the bootstrap runs it.
      ..own()
      ..bootstrapped();
    await _pastFallback();
    expect(stopped, 0, reason: 'a longer verifyAfter keeps observing');
    window.close();
    expect(stopped, 1);
  });

  test('init after the bootstrap cancels the fallback', () async {
    var stopped = 0;
    BootErrorWindow(fallback: _fallback)
      ..observing(() => stopped++)
      ..bootstrapped()
      ..own();
    await _pastFallback();
    expect(stopped, 0);
  });

  test('an unpatched start has nothing to stop', () async {
    final window = BootErrorWindow(fallback: _fallback)..bootstrapped();
    await _pastFallback();
    window.close();
  });
}
