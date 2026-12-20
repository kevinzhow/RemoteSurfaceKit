/// Counts published frames even when metadata polling skips intermediate ones.
/// The caller supplies monotonic time, including while the frame stays unchanged.
class FrameRateCounter {
  int? _lastSerial;
  Duration? _windowStart;
  int _frames = 0;
  int fps = 0;

  int sample(int serial, Duration elapsed) {
    if (_lastSerial == null || serial < _lastSerial!) {
      _lastSerial = serial;
      _windowStart = elapsed;
      _frames = 0;
      return fps = 0;
    }
    _frames += serial - _lastSerial!;
    _lastSerial = serial;
    final micros = (elapsed - _windowStart!).inMicroseconds;
    if (micros >= Duration.microsecondsPerSecond) {
      fps = (_frames * Duration.microsecondsPerSecond / micros).round();
      _frames = 0;
      _windowStart = elapsed;
    }
    return fps;
  }

  void reset() {
    _lastSerial = null;
    _windowStart = null;
    _frames = 0;
    fps = 0;
  }
}
