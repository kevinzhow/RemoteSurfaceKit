import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

/// What the client did, in the order it did it, kept whether or not anyone is
/// watching.
///
/// `status` answers what is true now, which is the wrong question for anything
/// that appears and goes away again between two polls: a window that is
/// retired and recreated, a desk that falls back to its empty state for three
/// frames, a picture that is detached and attached again. Reading those off a
/// screen recording is guesswork about what the pixels meant; this is the
/// client saying what it did, with the frame it did it in.
///
/// The buffer is always recording. An entry is a small map and the ring holds
/// [capacity] of them, so the cost of a lifecycle event is one allocation and
/// one list write — affordable in the places that matter, which are the ones
/// on the frame path. `trace` over the agent socket reads it back; `watch`
/// receives the same entries live.
abstract final class AgentTrace {
  /// Roughly a minute of ordinary lifecycle traffic, and enough to hold a
  /// burst of window churn without the interesting end falling out first.
  static const capacity = 2048;

  /// Optional live listener invoked for every recorded event. Host apps (such
  /// as RemoteSurface's agent socket) attach here without coupling the kit to
  /// their control server.
  static void Function(Map<String, Object?> event)? onEvent;

  static final List<Map<String, Object?>> _events = [];
  static int _next = 1;

  /// Sequence number the next entry will carry, so a caller can ask for
  /// "everything after this" without a clock.
  static int get nextSequence => _next;

  /// Records one thing that happened. [type] is dotted and coarse —
  /// `window.added`, `desk.compose`, `picture.detach` — and [data] is
  /// whatever identifies it.
  static void log(String type, [Map<String, Object?> data = const {}]) {
    // Instrumentation may not be what breaks a session. A recording that
    // cannot be made is one lost entry; an exception here would travel up
    // through whatever was being recorded.
    try {
      _log(type, data);
    } catch (error) {
      debugPrint('[trace] cannot record $type: $error');
    }
  }

  static void _log(String type, Map<String, Object?> data) {
    // The frame this happened in is what makes two entries comparable: a
    // removal and a re-add inside one frame is a rebuild, and across two
    // frames it is a flash the eye can see. `currentSystemFrameTimeStamp`
    // rather than `currentFrameTimeStamp`: that one is null outside a frame
    // and its getter throws there, and half of what is worth recording
    // happens in a timer or a microtask.
    final binding = SchedulerBinding.instance;
    final event = <String, Object?>{
      'seq': _next++,
      'at': DateTime.now().microsecondsSinceEpoch,
      'frame': binding.currentSystemFrameTimeStamp.inMicroseconds,
      'phase': binding.schedulerPhase.name,
      'type': type,
      ...data,
    };
    _events.add(event);
    if (_events.length > capacity) {
      _events.removeRange(0, _events.length - capacity);
    }
    onEvent?.call(event);
  }

  /// Entries at or after [since], newest last. [types] keeps only entries
  /// whose type starts with one of the given prefixes, so `window` takes
  /// `window.added` and `window.removed` both.
  static List<Map<String, Object?>> read({
    int since = 0,
    int? limit,
    List<String> types = const [],
  }) {
    var found = [
      for (final event in _events)
        if ((event['seq']! as int) >= since &&
            (types.isEmpty ||
                types.any((t) => (event['type']! as String).startsWith(t))))
          event,
    ];
    if (limit != null && found.length > limit) {
      found = found.sublist(found.length - limit);
    }
    return found;
  }

  static void clear() => _events.clear();

  /// Records [type] only when [state] differs from what was last recorded
  /// under [key]. For the lifecycle facts that are polled rather than
  /// signalled, where every frame would otherwise produce an entry.
  static void logChange(String key, String type, Map<String, Object?> state) {
    final mark = state.toString();
    if (_marks[key] == mark) return;
    _marks[key] = mark;
    log(type, state);
  }

  static final _marks = <String, String>{};
}
