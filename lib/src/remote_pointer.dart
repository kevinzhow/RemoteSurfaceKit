import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

import 'bindings.dart';
import 'session_settings.dart';

/// Where the picture sits inside the view, and how local coordinates map onto
/// remote pixels.
///
/// The remote desktop is drawn at [origin] scaled by [scale]; every hit test and
/// every pointer packet goes through the same numbers, so a click cannot land
/// somewhere other than where the user aimed.
class RemoteViewport {
  const RemoteViewport({
    required this.box,
    required this.remote,
    required this.zoom,
    required this.pan,
    this.pixelRatio,
  });

  final Size box;
  final Size remote;

  /// 1.0 shows the whole desktop; larger magnifies part of it.
  final double zoom;

  /// User panning, in local pixels, already clamped by [clampPan].
  final Offset pan;

  /// Align an actual-pixel view to the display grid, including its input map.
  final double? pixelRatio;

  /// The scale at which the whole desktop just fits the view.
  double get fitScale => remote.isEmpty
      ? 1
      : math.min(box.width / remote.width, box.height / remote.height);

  double get scale => fitScale * zoom;

  Size get drawn => Size(remote.width * scale, remote.height * scale);

  /// Whether the picture is larger than the view, so a finger has somewhere to
  /// pan it to. A window shown whole has not.
  bool get pannable =>
      drawn.width > box.width + 0.5 || drawn.height > box.height + 0.5;

  Offset get origin {
    final offset = Offset(
      (box.width - drawn.width) / 2 + pan.dx,
      (box.height - drawn.height) / 2 + pan.dy,
    );
    final ratio = pixelRatio;
    if (ratio == null) return offset;
    return Offset(
      (offset.dx * ratio).round() / ratio,
      (offset.dy * ratio).round() / ratio,
    );
  }

  /// Local position of a remote pixel.
  Offset toLocal(Offset remotePoint) => origin + remotePoint * scale;

  /// Remote pixel under a local position, or null when it is outside the
  /// picture. Passing clamp keeps a drag that wandered into the letterbox on the
  /// nearest edge instead of dropping the event, which would otherwise leave a
  /// button held down on the server.
  Offset? toRemote(Offset local, {bool clamp = false}) {
    if (remote.isEmpty || scale <= 0) return null;
    final p = (local - origin) / scale;
    if (!clamp &&
        (p.dx < 0 ||
            p.dy < 0 ||
            p.dx >= remote.width ||
            p.dy >= remote.height)) {
      return null;
    }
    return clampToRemote(p);
  }

  Offset clampToRemote(Offset p) => Offset(
    p.dx.clamp(0.0, math.max(0.0, remote.width - 1)),
    p.dy.clamp(0.0, math.max(0.0, remote.height - 1)),
  );

  /// Keeps the picture from being dragged off screen. An axis that already fits
  /// stays centred; an axis larger than the view may move until its edge reaches
  /// the corresponding edge of the view.
  Offset clampPan(Offset value) {
    double axis(double v, double drawnExtent, double boxExtent) {
      final slack = math.max(0.0, (drawnExtent - boxExtent) / 2);
      return v.clamp(-slack, slack);
    }

    return Offset(
      axis(value.dx, drawn.width, box.width),
      axis(value.dy, drawn.height, box.height),
    );
  }

  RemoteViewport copyWith({double? zoom, Offset? pan}) => RemoteViewport(
    box: box,
    remote: remote,
    zoom: zoom ?? this.zoom,
    pan: pan ?? this.pan,
    pixelRatio: pixelRatio,
  );

  /// Magnifies around a local point so the remote pixel under it stays put,
  /// which is how a trackpad pinch feels.
  RemoteViewport zoomAround(Offset localFocus, double newZoom) {
    final focus = toRemote(localFocus, clamp: true);
    var next = copyWith(
      zoom: newZoom.clamp(
        TouchpadGesturePolicy.minZoom,
        TouchpadGesturePolicy.maxZoom,
      ),
    );
    next = next.copyWith(pan: next.clampPan(next.pan));
    if (focus == null) return next;
    final after = next.toLocal(focus);
    return next.copyWith(pan: next.clampPan(next.pan + (localFocus - after)));
  }

  /// The on-screen part of the picture, in local view coordinates, and the same
  /// region as a 0–1 rectangle of the remote framebuffer. Native video must
  /// sample this crop: a zoomed SurfaceView is clipped to the window, and
  /// stretching the whole texture into that clip is what breaks the aspect.
  ({Rect dest, Rect source})? get visibleVideo {
    if (remote.isEmpty || drawn.isEmpty) return null;
    final picture = origin & drawn;
    final dest = picture.intersect(Offset.zero & box);
    if (dest.isEmpty) return null;
    return (
      dest: dest,
      source: Rect.fromLTWH(
        (dest.left - origin.dx) / drawn.width,
        (dest.top - origin.dy) / drawn.height,
        dest.width / drawn.width,
        dest.height / drawn.height,
      ),
    );
  }

  /// Pans just enough that [remoteCursor] stays [TouchpadGesturePolicy.edgeMargin]
  /// inside the view. A picture that already fits does not move.
  Offset panFollowingCursor(Offset remoteCursor) {
    if (!pannable) return pan;
    const margin = TouchpadGesturePolicy.edgeMargin;
    final local = toLocal(remoteCursor);
    var next = pan;
    if (local.dx < margin) next += Offset(margin - local.dx, 0);
    if (local.dx > box.width - margin) {
      next += Offset(box.width - margin - local.dx, 0);
    }
    if (local.dy < margin) next += Offset(0, margin - local.dy);
    if (local.dy > box.height - margin) {
      next += Offset(0, box.height - margin - local.dy);
    }
    return clampPan(next);
  }
}

/// Shared timings and gains for the phone/tablet trackpad. Every mobile
/// surface uses [TouchGestureTranslator]; Hosts convert the wheel packets
/// through `InputWheelPolicy`.
abstract final class TouchpadGesturePolicy {
  static const longPress = Duration(milliseconds: 500);
  static const dragArm = Duration(milliseconds: 300);
  static const minZoom = 1.0;
  static const maxZoom = 8.0;
  static const trackpadGain = 1.6;
  static const edgeMargin = 48.0;

  /// Spread must change by this much, and more than the centroid moves, before
  /// a two-finger motion is a pinch. Otherwise it is a pan/scroll.
  static const pinchSlop = 16.0;
  static const pinchDominance = 1.15;

  /// Two-finger travel in local pixels, as remote pixels of content scroll.
  static double scrollPixels(double localDelta, double scale) =>
      scale <= 0 ? localDelta : localDelta / scale;
}

/// The three RDP mouse buttons, keyed by Flutter's button masks.
const kRemoteButtons = <int, int>{
  kPrimaryMouseButton: PointerFlags.button1,
  kSecondaryMouseButton: PointerFlags.button2,
  kMiddleMouseButton: PointerFlags.button3,
};

/// Hosts interpret a magnitude of 120 or more as a mouse notch. Precision
/// trackpad travel stays below that threshold, including fast gestures.
abstract final class DesktopTrackpadPolicy {
  static const maximumPixelStep = 119;
}

/// Encodes a wheel movement. RDP carries the distance in the low nine bits of
/// the same field as the wheel flags, sign included.
int wheelPacket(double delta, int flag) {
  final magnitude = delta.abs().clamp(1.0, 255.0).round();
  return flag | ((delta < 0 ? -magnitude : magnitude) & 0x1FF);
}

/// Sink for the pointer state a gesture wants to produce. Implemented by the
/// view so the gesture code can be tested without a session.
abstract class RemotePointerSink {
  /// Moves the remote cursor to [position] in remote pixels.
  void moveTo(Offset position);

  /// Presses or releases one of [kRemoteButtons]' values.
  void setButton(int flag, bool down);

  /// Sends one wheel packet built by [wheelPacket].
  void wheel(int packet);

  /// Replaces the viewport, for zoom and pan.
  void setView({double? zoom, Offset? pan});
}

/// Sink for direct touchscreen contacts without gesture translation or local
/// cursor updates.
abstract class DirectTouchSink {
  /// Whether the remote session accepts multi-touch contacts over MS-RDPEI.
  bool get canTouch => false;

  /// Sends one MS-RDPEI contact event at [position] in remote pixels.
  void sendTouch(int pointerId, TouchAction action, Offset position) {}

  /// Moves the active contact to [position] in remote pixels.
  void moveTo(Offset position);

  /// Presses or releases one of [kRemoteButtons]' values at [position] in
  /// remote pixels.
  void setButton(Offset position, int flag, bool down);
}

sealed class _DirectTouchState {
  const _DirectTouchState();
}

final class _DirectTouchIdle extends _DirectTouchState {
  const _DirectTouchIdle();
}

final class _DirectTouchPointer extends _DirectTouchState {
  _DirectTouchPointer(this.pointer, this.lastRemote);

  final int pointer;
  Offset lastRemote;
}

final class _DirectTouchRdpei extends _DirectTouchState {
  _DirectTouchRdpei(this.contacts);

  final Map<int, Offset> contacts;
}

/// Dispatches direct touchscreen contacts straight to the remote input channel
/// with zero slop deadzone and no local gesture emulation.
///
/// Uses MS-RDPEI multi-touch (up to [maxContacts] simultaneous contacts) when
/// [DirectTouchSink.canTouch] is true, and falls back to primary-contact
/// pointer emulation otherwise.
class DirectTouchDispatcher {
  DirectTouchDispatcher({required this.sink});

  static const maxContacts = 10;

  final DirectTouchSink sink;

  _DirectTouchState _state = const _DirectTouchIdle();

  bool get active => _state is! _DirectTouchIdle;
  bool get usingTouchChannel => _state is _DirectTouchRdpei;
  int get activeContactCount => switch (_state) {
    _DirectTouchIdle() => 0,
    _DirectTouchPointer() => 1,
    _DirectTouchRdpei(:final contacts) => contacts.length,
  };

  void down(PointerDownEvent event, RemoteViewport view) {
    final p = view.toRemote(event.localPosition);
    if (p == null) return;
    switch (_state) {
      case _DirectTouchIdle():
        if (sink.canTouch) {
          _state = _DirectTouchRdpei({event.pointer: p});
          sink.sendTouch(event.pointer, TouchAction.down, p);
        } else {
          _startPointer(event.pointer, p);
        }
      case _DirectTouchPointer():
        return;
      case _DirectTouchRdpei(:final contacts):
        if (!sink.canTouch) {
          abandon();
          _startPointer(event.pointer, p);
          return;
        }
        if (contacts.containsKey(event.pointer) ||
            contacts.length >= maxContacts) {
          return;
        }
        contacts[event.pointer] = p;
        sink.sendTouch(event.pointer, TouchAction.down, p);
    }
  }

  void move(PointerMoveEvent event, RemoteViewport view) {
    switch (_state) {
      case _DirectTouchIdle():
        return;
      case final _DirectTouchPointer state:
        if (event.pointer != state.pointer) return;
        final p = view.toRemote(event.localPosition, clamp: true);
        if (p == null) return;
        state.lastRemote = p;
        sink.moveTo(p);
      case _DirectTouchRdpei(:final contacts):
        if (!contacts.containsKey(event.pointer)) return;
        if (!sink.canTouch) {
          abandon();
          return;
        }
        final p = view.toRemote(event.localPosition, clamp: true);
        if (p == null) return;
        contacts[event.pointer] = p;
        sink.sendTouch(event.pointer, TouchAction.move, p);
    }
  }

  void up(PointerUpEvent event, RemoteViewport view) =>
      _end(event.pointer, event.localPosition, view, rdpeiAction: TouchAction.up);

  void cancel(PointerCancelEvent event, RemoteViewport view) => _end(
    event.pointer,
    event.localPosition,
    view,
    rdpeiAction: TouchAction.cancel,
  );

  void _end(
    int pointer,
    Offset localPosition,
    RemoteViewport view, {
    required TouchAction rdpeiAction,
  }) {
    switch (_state) {
      case _DirectTouchIdle():
        return;
      case final _DirectTouchPointer state:
        if (pointer != state.pointer) return;
        final p = view.toRemote(localPosition, clamp: true) ?? state.lastRemote;
        _state = const _DirectTouchIdle();
        sink.moveTo(p);
        sink.setButton(p, PointerFlags.button1, false);
      case _DirectTouchRdpei(:final contacts):
        final prev = contacts.remove(pointer);
        if (prev == null) return;
        final p = view.toRemote(localPosition, clamp: true) ?? prev;
        if (sink.canTouch) {
          if (contacts.isEmpty) _state = const _DirectTouchIdle();
          sink.sendTouch(pointer, rdpeiAction, p);
        } else {
          final remaining = _drainContacts(contacts);
          sink.sendTouch(pointer, TouchAction.cancel, p);
          for (final entry in remaining) {
            sink.sendTouch(entry.key, TouchAction.cancel, entry.value);
          }
        }
    }
  }

  void abandon({DirectTouchSink? sink}) {
    final target = sink ?? this.sink;
    switch (_state) {
      case _DirectTouchIdle():
        return;
      case _DirectTouchPointer(:final lastRemote):
        _state = const _DirectTouchIdle();
        target.setButton(lastRemote, PointerFlags.button1, false);
      case _DirectTouchRdpei(:final contacts):
        final entries = _drainContacts(contacts);
        for (final entry in entries) {
          target.sendTouch(entry.key, TouchAction.cancel, entry.value);
        }
    }
  }

  void _startPointer(int pointer, Offset position) {
    _state = _DirectTouchPointer(pointer, position);
    sink.moveTo(position);
    sink.setButton(position, PointerFlags.button1, true);
  }

  List<MapEntry<int, Offset>> _drainContacts(Map<int, Offset> contacts) {
    final ids = contacts.keys.toList()..sort();
    final entries = [for (final id in ids) MapEntry(id, contacts[id]!)];
    contacts.clear();
    _state = const _DirectTouchIdle();
    return entries;
  }
}

/// Translates finger input into remote pointer events.
///
/// InteractiveViewer is the wrong owner: it applies scale and pan together,
/// pans the local child instead of scrolling the remote, and has no mapping
/// from finger count to buttons. Two-finger motion uses the same spread and
/// centroid a [ScaleGestureRecognizer] would, then this policy locks the
/// gesture to pinch or pan.
///
/// A finger is not a mouse: it has no buttons, no hover, and it hides what it is
/// pointing at. [PointerMode.touch] and [PointerMode.trackpad] translate
/// touches into pointer gestures here; [PointerMode.directTouch] bypasses this
/// translator via [DirectTouchDispatcher].
/// Gestures shared by both translated modes are a two-finger drag to scroll
/// and, where the picture is a viewport the user can magnify, pinch to zoom;
/// the modes differ in what one finger does.
///
/// The buttons a finger cannot press come from how many fingers tapped: one
/// is a click, two is a double-click, three the middle button, and a press
/// held past [TouchpadGesturePolicy.longPress] is the right button.
class TouchGestureTranslator {
  TouchGestureTranslator({required this.sink});

  final RemotePointerSink sink;

  /// Long enough not to fire during a flick, short enough to feel like a press.
  static const longPress = TouchpadGesturePolicy.longPress;

  /// A second tap within this window starts a drag rather than clicking twice.
  static const dragArm = TouchpadGesturePolicy.dragArm;

  /// Trackpad travel per finger travel. Above 1 so a thumb can cross a 1080p
  /// desktop without a second stroke.
  static const trackpadGain = TouchpadGesturePolicy.trackpadGain;

  final _touches = <int, _Touch>{};
  PointerMode _mode = PointerMode.trackpad;
  RemoteViewport? _view;

  /// The remote cursor, which in trackpad mode is the only thing that knows
  /// where the pointer is.
  Offset _cursor = Offset.zero;

  // One-finger state.
  bool _moved = false;
  bool _dragging = false;

  /// Direct touch means the finger is the cursor. Where the picture has
  /// nowhere to pan, a drag is therefore the remote's own button held down
  /// from the point the finger landed, which is what an application's title
  /// bar needs before it will ask to be moved.
  bool _pressDrag = false;
  bool _panning = false;
  DateTime? _lastTapAt;
  Offset? _lastTapAt2;
  DateTime? _downAt;
  bool _longPressFired = false;

  /// The most fingers this gesture ever had down at once. The button a tap
  /// produces follows it, so lifting the last of three fingers cannot be
  /// mistaken for a one-finger tap.
  int _peak = 0;

  /// Whether a pinch magnifies the picture. A desktop is a viewport and can be
  /// magnified; a floating application window is a window, so pinching one
  /// would enlarge its picture inside a frame that cannot follow, and the
  /// magnified picture would then pan under a finger meant to press it.
  bool _zoomable = true;

  // Two-finger state. Pinch and pan are exclusive: a trackpad does not
  // magnify and scroll from the same motion.
  bool _multi = false;
  _TwoFinger _twoFinger = _TwoFinger.undecided;
  double _pinchStart = 0;
  double _zoomStart = 1;
  RemoteViewport? _pinchView;
  Offset _scrollOrigin = Offset.zero;
  Offset _scrollAnchor = Offset.zero;
  double _scrollRemainderY = 0;
  double _scrollRemainderX = 0;

  Offset get cursor => _cursor;

  void update({
    required RemoteViewport view,
    required PointerMode mode,
    Offset? cursor,
    bool zoomable = true,
  }) {
    _view = view;
    _mode = mode;
    _zoomable = zoomable;
    if (cursor != null) _cursor = cursor;
  }

  /// True while a gesture owns the pointers, so the view should not also treat
  /// them as a mouse.
  bool get active => _touches.isNotEmpty;

  void down(PointerDownEvent event) {
    final view = _view;
    if (view == null || _mode == PointerMode.directTouch) return;
    _touches[event.pointer] = _Touch(event.localPosition);
    _peak = math.max(_peak, _touches.length);

    if (_touches.length == 1) {
      _moved = false;
      _longPressFired = false;
      _panning = false;
      _downAt = DateTime.now();

      // A tap that arrives right after the last one, at the same place, means
      // "pick this up", so the following movement drags instead of clicking.
      final last = _lastTapAt;
      final where = _lastTapAt2;
      _dragging =
          last != null &&
          where != null &&
          DateTime.now().difference(last) < dragArm &&
          (event.localPosition - where).distance < kTouchSlop * 3;

      if (_mode == PointerMode.touch) {
        final p = view.toRemote(event.localPosition);
        if (p != null) {
          _cursor = p;
          sink.moveTo(p);
        }
      }
      if (_dragging) sink.setButton(PointerFlags.button1, true);
    } else if (_touches.length == 2) {
      // A second finger cancels whatever one finger had started.
      _cancelOneFinger();
      _multi = true;
      final points = _touches.values.toList();
      _pinchStart = (points[0].current - points[1].current).distance;
      _zoomStart = view.zoom;
      _pinchView = view;
      _twoFinger = _TwoFinger.undecided;
      _scrollOrigin = _centroid();
      _scrollAnchor = _scrollOrigin;
      _scrollRemainderX = _scrollRemainderY = 0;
    } else {
      // A third finger is its own gesture, so the pinch and the scroll it was
      // in the middle of both end here rather than following two of the three.
      _multi = false;
      _pinchStart = 0;
      _twoFinger = _TwoFinger.undecided;
    }
  }

  void move(PointerMoveEvent event) {
    if (_mode == PointerMode.directTouch) return;
    final view = _view;
    final touch = _touches[event.pointer];
    if (view == null || touch == null) return;
    final previous = touch.current;
    touch.current = event.localPosition;
    if ((touch.current - touch.start).distance > kTouchSlop) _moved = true;

    if (_touches.length >= 2) {
      if (_multi) _updateMulti(view);
      return;
    }
    // A trackpad moves from the first sample. The drag threshold decides taps
    // versus drags, not whether small pointer movements exist.
    if (!_moved && _mode != PointerMode.trackpad) return;

    switch (_mode) {
      case PointerMode.trackpad:
        // Relative motion, scaled from local pixels into remote pixels so the
        // gain does not change with the zoom level.
        final delta = (touch.current - previous) * trackpadGain / view.scale;
        _cursor = view.clampToRemote(_cursor + delta);
        sink.moveTo(_cursor);
        _followCursor(view);
      case PointerMode.touch:
        if (!_dragging && !_pressDrag && _moved && !view.pannable) {
          final start = view.toRemote(touch.start, clamp: true);
          if (start != null) {
            _cursor = start;
            sink.moveTo(start);
            sink.setButton(PointerFlags.button1, true);
            _pressDrag = true;
          }
        }
        if (_dragging || _pressDrag) {
          final p = view.toRemote(touch.current, clamp: true);
          if (p != null) {
            _cursor = p;
            sink.moveTo(p);
          }
        } else {
          // Not dragging anything remote, so the finger moves the picture. This
          // is the only way to reach the parts of a magnified desktop that a
          // direct-touch mapping puts off screen.
          _panning = true;
          sink.setView(
            pan: view.clampPan(view.pan + (touch.current - previous)),
          );
        }
      case PointerMode.directTouch:
        return;
    }
  }

  void up(PointerUpEvent event) {
    final view = _view;
    final touch = _touches.remove(event.pointer);
    if (view == null || touch == null || _mode == PointerMode.directTouch) {
      return;
    }
    if (_touches.isNotEmpty) return;

    // Lifting the last finger of a pinch, a scroll or a three-finger tap is
    // not a one-finger tap, so which button it produces follows how many
    // fingers the gesture ever had down rather than the state of the last one.
    final quick =
        DateTime.now().difference(touch.downAt) < longPress && !_moved;
    if (_peak >= 3) {
      if (quick) _click(PointerFlags.button3);
    } else if (_peak == 2) {
      if (quick) {
        _click(PointerFlags.button1);
        _click(PointerFlags.button1);
      }
    } else if (_dragging || _pressDrag) {
      sink.setButton(PointerFlags.button1, false);
    } else if (!_moved && !_longPressFired && !_panning) {
      _click(PointerFlags.button1);
      _lastTapAt = DateTime.now();
      _lastTapAt2 = touch.start;
    }
    _multi = false;
    _reset();
  }

  /// Drops every finger and anything held for them. Used when something else
  /// takes the pointer, such as the desk carrying out a window move; the
  /// touches that follow start clean.
  void abandon({void Function(int flag)? releaseButton}) {
    _touches.clear();
    _cancelOneFinger(releaseButton: releaseButton);
    _multi = false;
    _reset();
  }

  void cancel(PointerCancelEvent event) {
    _touches.remove(event.pointer);
    if (_touches.isEmpty) {
      _cancelOneFinger();
      _multi = false;
      _reset();
    }
  }

  /// Called on a timer by the view; a press that has not moved becomes a right
  /// click, which is the only way a finger can produce one in touch mode.
  void longPressElapsed() {
    if (_mode == PointerMode.directTouch ||
        _touches.length != 1 ||
        _moved ||
        _dragging ||
        _longPressFired) {
      return;
    }
    _longPressFired = true;
    _click(PointerFlags.button2);
  }

  bool get awaitingLongPress =>
      _touches.length == 1 && !_moved && !_dragging && !_longPressFired;

  DateTime? get pressedAt => _downAt;

  void _updateMulti(RemoteViewport view) {
    final points = _touches.values.toList();
    if (points.length < 2) return;
    final spread = (points[0].current - points[1].current).distance;
    final centroid = _centroid();
    _classifyTwoFinger(spread: spread, centroid: centroid);

    if (_twoFinger == _TwoFinger.pinch && _pinchStart > 0 && _zoomable) {
      final zoom = (_zoomStart * spread / _pinchStart).clamp(
        TouchpadGesturePolicy.minZoom,
        TouchpadGesturePolicy.maxZoom,
      );
      final origin = _pinchView ?? view;
      final next = origin.zoomAround(centroid, zoom);
      sink.setView(zoom: next.zoom, pan: next.pan);
      return;
    }
    if (_twoFinger != _TwoFinger.pan) return;

    // Scroll follows the centroid, in remote pixels, so a slow drag still
    // moves the remote document by the same amount the fingers moved.
    final delta = centroid - _scrollAnchor;
    _scrollAnchor = centroid;
    _scrollRemainderY += TouchpadGesturePolicy.scrollPixels(
      delta.dy,
      view.scale,
    );
    _scrollRemainderX += TouchpadGesturePolicy.scrollPixels(
      delta.dx,
      view.scale,
    );
    _flushScroll(vertical: true);
    _flushScroll(vertical: false);
  }

  void _classifyTwoFinger({required double spread, required Offset centroid}) {
    if (_twoFinger != _TwoFinger.undecided) return;
    final dSpread = (_pinchStart > 0 ? (spread - _pinchStart).abs() : 0.0);
    final dPan = (centroid - _scrollOrigin).distance;
    final pinch =
        _zoomable &&
        dSpread >= TouchpadGesturePolicy.pinchSlop &&
        dSpread >= dPan * TouchpadGesturePolicy.pinchDominance;
    if (pinch) {
      _twoFinger = _TwoFinger.pinch;
      return;
    }
    // A window cannot pinch, so a pixel of travel is already a scroll. A
    // desktop waits for slop so a pinch's first samples are not a wheel.
    final pan = !_zoomable ? dPan >= 1 : dPan >= kTouchSlop;
    if (!pan) return;
    _twoFinger = _TwoFinger.pan;
    final caught = centroid - _scrollOrigin;
    final scale = (_view ?? _pinchView)?.scale ?? 1;
    _scrollRemainderY += TouchpadGesturePolicy.scrollPixels(caught.dy, scale);
    _scrollRemainderX += TouchpadGesturePolicy.scrollPixels(caught.dx, scale);
    _scrollAnchor = centroid;
  }

  void _flushScroll({required bool vertical}) {
    var remainder = vertical ? _scrollRemainderY : _scrollRemainderX;
    while (remainder.abs() >= 1) {
      final magnitude = remainder.abs().floor().clamp(1, 255);
      final step = remainder.sign * magnitude;
      remainder -= step;
      sink.wheel(
        wheelPacket(
          vertical ? step : -step,
          vertical ? PointerFlags.wheel : PointerFlags.horizontalWheel,
        ),
      );
    }
    if (vertical) {
      _scrollRemainderY = remainder;
    } else {
      _scrollRemainderX = remainder;
    }
  }

  /// Keeps the trackpad cursor inside the visible part of a magnified desktop.
  void _followCursor(RemoteViewport view) {
    final pan = view.panFollowingCursor(_cursor);
    if (pan != view.pan) sink.setView(pan: pan);
  }

  void _click(int flag) {
    sink.moveTo(_cursor);
    sink.setButton(flag, true);
    sink.setButton(flag, false);
  }

  void _cancelOneFinger({void Function(int flag)? releaseButton}) {
    if (_dragging || _pressDrag) {
      if (releaseButton != null) {
        releaseButton(PointerFlags.button1);
      } else {
        sink.setButton(PointerFlags.button1, false);
      }
    }
    _dragging = false;
    _pressDrag = false;
    _panning = false;
  }

  Offset _centroid() {
    var sum = Offset.zero;
    for (final t in _touches.values) {
      sum += t.current;
    }
    return sum / _touches.length.toDouble();
  }

  void _reset() {
    _dragging = false;
    _pressDrag = false;
    _panning = false;
    _moved = false;
    _longPressFired = false;
    _downAt = null;
    _peak = 0;
    _pinchStart = 0;
    _pinchView = null;
    _twoFinger = _TwoFinger.undecided;
  }
}

enum _TwoFinger { undecided, pinch, pan }

class _Touch {
  _Touch(this.start) : current = start, downAt = DateTime.now();
  final Offset start;
  Offset current;
  final DateTime downAt;
}
