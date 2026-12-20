/// How smooth a stream of pictures was, and how long the picture after a
/// touch took to arrive.
///
/// An average frame rate hides exactly what a person notices. Sixty pictures a
/// second with two of them arriving late reads as a stutter, and it reports as
/// sixty. So what is kept here is the gap between one picture and the next --
/// its middle, its tail, and how often a gap was long enough that a frame was
/// missed -- and, separately, how long after an input the next picture for
/// that window arrived.
///
/// Both are measured on the client, because the client is the only place that
/// knows when a picture actually reached the screen. Neither costs anything to
/// keep: one subtraction per picture and a bounded list.
library;

/// The gaps between the pictures of one window, and the answer to a touch.
class PresentCadence {
  PresentCadence({this.expectedMilliseconds = 1000 / 60, this.remembered = 600});

  /// The gap a picture is expected to arrive within. A gap half a frame
  /// beyond it is one that missed its turn on the screen.
  final double expectedMilliseconds;

  /// How many gaps to keep. Ten seconds at sixty a second; the oldest go.
  final int remembered;

  final _gaps = <double>[];
  final _answers = <double>[];
  int _presented = 0, _late = 0, _batched = 0;
  double? _lastPresent;
  double? _inputAt;

  /// A picture reached the screen. `at` is any monotonic clock in
  /// milliseconds; the client's own is fine as long as it is the same one.
  ///
  /// `pictures` is how many arrived since the last call. More than one means
  /// this client saw them in a batch -- a path where the pixels are consumed
  /// natively and Dart only polls a counter -- and the gaps between them are
  /// not something it can know. Those are counted and no gap is recorded, so
  /// a poll interval is never reported as if it were the screen.
  void present(double at, {int pictures = 1}) {
    if (pictures <= 0) return;
    _presented += pictures;
    if (pictures > 1) {
      _batched += pictures;
      _lastPresent = at;
      _inputAt = null;
      return;
    }
    final previous = _lastPresent;
    _lastPresent = at;
    if (previous != null && at > previous) {
      final gap = at - previous;
      _gaps.add(gap);
      if (_gaps.length > remembered) _gaps.removeAt(0);
      // Half a frame late is a frame that missed its turn: at sixty a second
      // a twenty-five millisecond gap has already skipped a vertical blank.
      // Counting gaps rather than dividing by an average is what makes a
      // stutter visible at all.
      if (gap >= expectedMilliseconds * 1.5) _late++;
    }
    final input = _inputAt;
    if (input != null && at >= input) {
      _inputAt = null;
      _answers.add(at - input);
      if (_answers.length > remembered) _answers.removeAt(0);
    }
  }

  /// Something was sent to this window. The next picture answers it; a second
  /// input before that picture is not a second question.
  void input(double at) => _inputAt ??= at;

  /// Everything measured so far, or nothing when no picture has arrived.
  Map<String, Object?> get status => {
    'presented': _presented,
    'late': _late,
    // Pictures this client only saw in a batch. While this is not zero the
    // gaps below describe the ones it saw one at a time and nothing else.
    'batched': _batched,
    'expectedMs': _round(expectedMilliseconds),
    if (_gaps.isNotEmpty) ...{
      'gapP50Ms': _round(_percentile(_gaps, 0.50)),
      'gapP95Ms': _round(_percentile(_gaps, 0.95)),
      'gapMaxMs': _round(_gaps.reduce((a, b) => a > b ? a : b)),
      'fps': _round(1000 / _percentile(_gaps, 0.50)),
    },
    if (_answers.isNotEmpty) ...{
      'answers': _answers.length,
      'answerP50Ms': _round(_percentile(_answers, 0.50)),
      'answerP95Ms': _round(_percentile(_answers, 0.95)),
      'answerMaxMs': _round(_answers.reduce((a, b) => a > b ? a : b)),
    },
  };

  /// Starts a fresh measurement. A run states what it measured, not what the
  /// session happened to have done before it.
  void reset() {
    _gaps.clear();
    _answers.clear();
    _presented = 0;
    _late = 0;
    _batched = 0;
    _lastPresent = null;
    _inputAt = null;
  }

  static double _percentile(List<double> values, double fraction) {
    final sorted = [...values]..sort();
    final at = ((sorted.length - 1) * fraction).round();
    return sorted[at];
  }

  static double _round(double value) => (value * 10).roundToDouble() / 10;
}
