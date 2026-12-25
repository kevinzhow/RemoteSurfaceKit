import 'dart:ui' as ui;
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'agent/trace.dart';
import 'bindings.dart';
import 'keymap.dart';
import 'remote_pointer.dart';
import 'remote_cursor.dart';
import 'session_surface.dart';
import 'graphics/frame.dart';
import 'session_settings.dart';

/// Draws the remote framebuffer and forwards input.
///
/// Two input sources arrive here and are kept apart deliberately. A mouse, a
/// stylus or a laptop trackpad already has buttons, a wheel and a position, so
/// it maps straight onto the remote pointer; this is also how an external mouse
/// plugged into an Android device is handled, with no gesture layer in between.
/// A finger has none of those, so it goes through [TouchGestureTranslator].
class SessionView extends StatefulWidget {
  const SessionView({
    super.key,
    required this.controller,
    required this.pointerMode,
    this.commandAsSuper = true,
    this.autofocus = true,
    this.canRequestFocus = true,
    this.zoomable = true,
    this.showCursor,
    this.onZoomChanged,
  });

  final SessionSurface controller;
  final PointerMode pointerMode;

  /// False sends the Meta keys as Ctrl; see [SessionSettings.commandAsSuper].
  final bool commandAsSuper;
  final bool autofocus;
  final bool canRequestFocus;

  /// Whether a pinch magnifies this picture. True for a desktop, which is a
  /// viewport the user pans and magnifies. False where the picture is a window
  /// laid out at a size of its own, since nothing there could follow the zoom.
  final bool zoomable;

  /// Whether to mount and drive [RemoteCursorOverlay]. When null, the cursor is
  /// hidden in [PointerMode.directTouch] and shown in all other pointer modes.
  final bool? showCursor;

  bool get effectiveShowCursor =>
      showCursor ?? pointerMode != PointerMode.directTouch;

  final ValueChanged<double>? onZoomChanged;

  @override
  State<SessionView> createState() => SessionViewState();
}

class SessionViewState extends State<SessionView>
    with WidgetsBindingObserver
    implements RemotePointerSink {
  final _focus = FocusNode(debugLabel: 'remote surface');
  final _pressedKeys = <PhysicalKeyboardKey, int>{};
  static const _nativeKeyboard = MethodChannel('remote_surface/texture');
  int? _viewId;

  void _setRawKeyboard(bool focused) {
    if (defaultTargetPlatform != TargetPlatform.windows) return;
    // Composition belongs to the remote desktop while this picture owns the
    // keyboard. Local fields regain their original IME context on focus loss.
    unawaited(
      _nativeKeyboard
          .invokeMethod<void>('setRawKeyboard', {
            'focused': focused,
            'viewId': _viewId,
          })
          .catchError((Object error) {
            if (error is! MissingPluginException &&
                error is! PlatformException) {
              throw error;
            }
          }),
    );
  }

  late final _touch = TouchGestureTranslator(sink: this);
  late final _directTouch = DirectTouchDispatcher(
    sink: _DirectTouchPointerSink(() => widget.controller),
  );
  Timer? _longPress;

  int _buttons = 0;
  int? _mousePointer;
  int? _trackpadPointer;
  Offset? _trackpadPosition;
  Offset _trackpadRemainder = Offset.zero;
  bool _trackpadPinching = false;
  int _trackpadPackets = 0;
  Offset _cursor = Offset.zero;
  bool _cursorPlaced = false;
  double _zoom = 1;
  bool _actualPixels = false;
  Offset _pan = Offset.zero;
  int _layoutEpoch = 0;
  RemoteViewport _view = const RemoteViewport(
    box: Size.zero,
    remote: Size.zero,
    zoom: 1,
    pan: Offset.zero,
  );

  double get zoom => _zoom;

  /// The view the picture is laid out in, for agent status after rotation.
  Size get box => _view.box;

  /// Local pixels per remote pixel as currently drawn. Multiply by the device
  /// pixel ratio for the share of the desktop's real size on screen.
  double get scale => _view.scale;

  Map<String, Object?> get trackpadStatus => {
    'active': _trackpadPointer != null,
    'wheelPackets': _trackpadPackets,
  };

  /// Exercises the desktop trackpad's Flutter event path on a running client.
  /// Coordinates are local to this viewport, as the platform's events are.
  void agentTrackpad({
    required Offset position,
    required Offset delta,
    double scale = 1,
    double rotation = 0,
  }) {
    final box = context.findRenderObject()! as RenderBox;
    final global = box.localToGlobal(position);
    const pointer = 0x525350;
    GestureBinding.instance.handlePointerEvent(
      PointerPanZoomStartEvent(
        pointer: pointer,
        position: global,
        viewId: _viewId ?? 0,
      ),
    );
    GestureBinding.instance.handlePointerEvent(
      PointerPanZoomUpdateEvent(
        pointer: pointer,
        position: global,
        pan: delta,
        panDelta: delta,
        scale: scale,
        rotation: rotation,
        viewId: _viewId ?? 0,
      ),
    );
    GestureBinding.instance.handlePointerEvent(
      PointerPanZoomEndEvent(
        pointer: pointer,
        position: global,
        viewId: _viewId ?? 0,
      ),
    );
  }

  /// Exercises a finger's Flutter event path on a running client, the way
  /// [agentTrackpad] does a trackpad's: a phone has no other pointer, and no
  /// simulator or emulator tool sends a pinch. One stroke per finger, in this
  /// viewport's local coordinates. Every finger goes down at its first point
  /// together, they move in step over [duration], rest for [hold] and lift
  /// together. A stroke of one point is a tap, or with [hold] a long press.
  ///
  /// The gesture translator times presses against the wall clock, so this
  /// takes the time the gesture does.
  Future<void> agentTouch({
    required List<List<Offset>> fingers,
    Duration duration = const Duration(milliseconds: 160),
    Duration hold = Duration.zero,
  }) async {
    if (fingers.isEmpty || fingers.any((stroke) => stroke.isEmpty)) {
      throw ArgumentError('every finger needs at least one point');
    }
    // What was asked for, before the per-finger `input.touchDown` entries the
    // events below produce: a gesture another recogniser takes away shows as
    // this entry with no button after it.
    AgentTrace.log('input.touch', {
      'fingers': fingers.length,
      'points': [for (final stroke in fingers) stroke.length],
      'durationMs': duration.inMilliseconds,
      'holdMs': hold.inMilliseconds,
      'pointerMode': widget.pointerMode.name,
    });
    final box = context.findRenderObject()! as RenderBox;
    final view = _viewId ?? 0;
    // Identifiers no platform touch has, beside the trackpad's.
    const first = 0x525400;
    final steps = fingers.map((stroke) => stroke.length).reduce(math.max);
    Offset at(int finger, int step) {
      final stroke = fingers[finger];
      return box.localToGlobal(stroke[math.min(step, stroke.length - 1)]);
    }

    final clock = Stopwatch()..start();
    void send(PointerEvent event) =>
        GestureBinding.instance.handlePointerEvent(event);
    for (var finger = 0; finger < fingers.length; finger++) {
      send(
        PointerDownEvent(
          timeStamp: clock.elapsed,
          pointer: first + finger,
          device: first + finger,
          kind: PointerDeviceKind.touch,
          position: at(finger, 0),
          viewId: view,
        ),
      );
    }
    var step = 0;
    try {
      final pause = steps > 1 ? duration ~/ (steps - 1) : duration;
      for (step = 1; step < steps; step++) {
        await Future<void>.delayed(pause);
        for (var finger = 0; finger < fingers.length; finger++) {
          final position = at(finger, step);
          send(
            PointerMoveEvent(
              timeStamp: clock.elapsed,
              pointer: first + finger,
              device: first + finger,
              kind: PointerDeviceKind.touch,
              position: position,
              delta: position - at(finger, step - 1),
              viewId: view,
            ),
          );
        }
      }
      await Future<void>.delayed(steps > 1 ? hold : duration + hold);
    } finally {
      // Whatever happened in between, no finger stays down.
      for (var finger = 0; finger < fingers.length; finger++) {
        send(
          PointerUpEvent(
            timeStamp: clock.elapsed,
            pointer: first + finger,
            device: first + finger,
            kind: PointerDeviceKind.touch,
            position: at(finger, math.min(step, steps - 1)),
            viewId: view,
          ),
        );
      }
    }
  }

  /// Renders just the same pointer plane used over native video, so an agent
  /// can compare input feedback without reading back the whole desktop.
  Future<ui.Image> cursorFrame() async {
    final cursor = widget.controller.cursor;
    if (cursor == null || _view.box.isEmpty) {
      throw StateError('no independent cursor viewport');
    }
    final recorder = ui.PictureRecorder();
    RemoteCursorPainter(cursor, _view).paint(Canvas(recorder), _view.box);
    final picture = recorder.endRecording();
    try {
      return await picture.toImage(
        _view.box.width.ceil(),
        _view.box.height.ceil(),
      );
    } finally {
      picture.dispose();
    }
  }

  /// Shows one remote pixel per device pixel, which on a desktop is the sharp
  /// picture a monitor of the same size would give, letterboxed or panned.
  void showActualPixels(double devicePixelRatio) {
    final fit = _view.fitScale;
    if (fit <= 0) return;
    setState(() {
      _actualPixels = true;
      _zoom = 1 / (devicePixelRatio * fit);
      _pan = Offset.zero;
    });
    widget.onZoomChanged?.call(_zoom);
  }

  /// Trackpad mode moves the cursor from wherever it already is, so it needs a
  /// sensible starting point. The middle of the desktop is reachable in every
  /// direction; the origin would strand it in a corner.
  void _placeCursor() {
    if (widget.controller.cursor?.position case final position?) {
      _cursor = position;
      _cursorPlaced = true;
      return;
    }
    if (_cursorPlaced || _view.remote.isEmpty) return;
    _cursorPlaced = true;
    _cursor = Offset(_view.remote.width / 2, _view.remote.height / 2);
  }

  void _onControllerChanged() {
    if (_directTouch.usingTouchChannel && !widget.controller.canTouch) {
      _directTouch.abandon();
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.controller.addListener(_onControllerChanged);
  }

  @override
  void didUpdateWidget(SessionView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      _directTouch.abandon(
        sink: _DirectTouchPointerSink(() => oldWidget.controller),
      );
      widget.controller.addListener(_onControllerChanged);
      _touch.abandon(
        releaseButton: (flag) => oldWidget.controller.sendPointerWithoutCursor(
          _cursor.dx.floor(),
          _cursor.dy.floor(),
          flag,
        ),
      );
      _longPress?.cancel();
      for (final code in _pressedKeys.values) {
        oldWidget.controller.sendScancode(code, false);
      }
      _pressedKeys.clear();
      if (_buttons != 0) {
        for (final entry in kRemoteButtons.entries) {
          if (_buttons & entry.key != 0) {
            oldWidget.controller.sendPointerWithoutCursor(
              _cursor.dx.floor(),
              _cursor.dy.floor(),
              entry.value,
            );
          }
        }
        _buttons = 0;
      }
      _mousePointer = null;
      _trackpadPointer = null;
      _trackpadPosition = null;
      _trackpadRemainder = Offset.zero;
      _trackpadPinching = false;
      _cursorPlaced = false;
    } else if (oldWidget.pointerMode != widget.pointerMode) {
      _directTouch.abandon();
      _touch.abandon();
      _longPress?.cancel();
      if (oldWidget.pointerMode == PointerMode.directTouch) {
        _cursorPlaced = false;
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _viewId = View.of(context).viewId;
  }

  @override
  void didChangeMetrics() {
    // Rotation changes the box and the native surface. Rebuild so pan is
    // reclamped and the video hole reports the new dest/crop in this frame.
    _layoutEpoch++;
    widget.controller.invalidateVideoRect();
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Going to the background with a button or a modifier held would leave the
    // server stuck with it pressed, since it never sees the release.
    if (state != AppLifecycleState.resumed) releaseInput();
    _setRawKeyboard(state == AppLifecycleState.resumed && _focus.hasFocus);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    _setRawKeyboard(false);
    _longPress?.cancel();
    releaseInput();
    WidgetsBinding.instance.removeObserver(this);
    _focus.dispose();
    super.dispose();
  }

  /// Lets the surrounding page hand keyboard focus back after a control took it.
  void takeFocus() => _focus.requestFocus();

  void resetZoom() {
    setState(() {
      _actualPixels = false;
      _zoom = 1;
      _pan = Offset.zero;
    });
    widget.onZoomChanged?.call(_zoom);
  }

  // ---------------------------------------------------------------- the sink

  void _sendPointer(int x, int y, int flags) {
    if (widget.effectiveShowCursor) {
      widget.controller.sendPointer(x, y, flags);
    } else {
      widget.controller.sendPointerWithoutCursor(x, y, flags);
    }
  }

  @override
  void moveTo(Offset position) {
    _cursor = position;
    _sendPointer(position.dx.floor(), position.dy.floor(), PointerFlags.move);
  }

  @override
  void setButton(int flag, bool down) {
    AgentTrace.log('input.button', {
      'x': _cursor.dx.floor(),
      'y': _cursor.dy.floor(),
      'flag': flag,
      'down': down,
    });
    _sendPointer(
      _cursor.dx.floor(),
      _cursor.dy.floor(),
      flag | (down ? PointerFlags.down : 0),
    );
  }

  @override
  void wheel(int packet) {
    _sendPointer(_cursor.dx.floor(), _cursor.dy.floor(), packet);
  }

  @override
  void setView({double? zoom, Offset? pan}) {
    if (zoom == null && pan == null) return;
    setState(() {
      if (zoom != null) {
        _actualPixels = false;
        _zoom = zoom;
      }
      if (pan != null) _pan = pan;
    });
    if (zoom != null) widget.onZoomChanged?.call(zoom);
  }

  // ------------------------------------------------------------- mouse input

  void _updateButtons(int buttons) {
    for (final entry in kRemoteButtons.entries) {
      if ((_buttons ^ buttons) & entry.key == 0) continue;
      setButton(entry.value, buttons & entry.key != 0);
    }
    _buttons = buttons;
  }

  void _mouseMove(PointerEvent event) {
    if (_mousePointer != null && event.pointer != _mousePointer) return;
    final p = _view.toRemote(event.localPosition, clamp: _mousePointer != null);
    if (p == null) {
      widget.controller.cursor?.leave();
      return;
    }
    // KRDP reads DOWN | MOVE as a press and ignores the coordinates, so the
    // position and the button transition have to travel as separate packets.
    moveTo(p);
    if (_mousePointer != null) _updateButtons(event.buttons);
    final pan = _view.panFollowingCursor(p);
    if (pan != _view.pan) setView(pan: pan);
  }

  void _scroll(PointerScrollEvent event) {
    final p = _view.toRemote(event.localPosition);
    if (p == null) return;
    moveTo(p);
    if (event.scrollDelta.dy != 0) {
      wheel(wheelPacket(-event.scrollDelta.dy, PointerFlags.wheel));
    }
    if (event.scrollDelta.dx != 0) {
      wheel(wheelPacket(event.scrollDelta.dx, PointerFlags.horizontalWheel));
    }
  }

  void _trackpadStart(PointerPanZoomStartEvent event) {
    _trackpadPointer = event.pointer;
    _trackpadPosition = _view.toRemote(event.localPosition);
    _trackpadRemainder = Offset.zero;
    _trackpadPinching = false;
    AgentTrace.log('input.trackpad', {
      'phase': 'start',
      'admitted': _trackpadPosition != null,
    });
  }

  void _trackpadUpdate(PointerPanZoomUpdateEvent event) {
    if (event.pointer != _trackpadPointer) return;
    final position = _trackpadPosition;
    if (position == null) return;
    // A native pinch/rotation can carry incidental pan. Once recognised it
    // cannot also scroll the remote desktop during this gesture.
    _trackpadPinching |= event.scale != 1 || event.rotation != 0;
    if (_trackpadPinching) {
      _trackpadRemainder = Offset.zero;
      return;
    }
    _trackpadRemainder += event.panDelta;
    final horizontal = _trackpadRemainder.dx.truncate();
    final vertical = _trackpadRemainder.dy.truncate();
    _trackpadRemainder -= Offset(horizontal.toDouble(), vertical.toDouble());
    if (horizontal == 0 && vertical == 0) return;
    moveTo(position);
    void send(int distance, int flag) {
      while (distance != 0) {
        final packet = distance.clamp(
          -DesktopTrackpadPolicy.maximumPixelStep,
          DesktopTrackpadPolicy.maximumPixelStep,
        );
        wheel(wheelPacket(packet.toDouble(), flag));
        _trackpadPackets++;
        distance -= packet;
      }
    }

    // Pan is content motion, opposite to PointerScrollEvent's offset.
    send(vertical, PointerFlags.wheel);
    send(-horizontal, PointerFlags.horizontalWheel);
  }

  void _trackpadEnd(PointerPanZoomEndEvent event) {
    if (event.pointer != _trackpadPointer) return;
    AgentTrace.log('input.trackpad', {
      'phase': 'end',
      'pinch': _trackpadPinching,
      'wheelPackets': _trackpadPackets,
    });
    _trackpadPointer = null;
    _trackpadPosition = null;
    _trackpadRemainder = Offset.zero;
  }

  void _releaseMouse() {
    _updateButtons(0);
    _mousePointer = null;
  }

  /// Releases everything the server currently believes is held, and forgets
  /// the fingers that were holding it, so whatever takes over starts clean.
  void releaseInput() {
    for (final code in _pressedKeys.values) {
      widget.controller.sendScancode(code, false);
    }
    _pressedKeys.clear();
    _directTouch.abandon();
    _touch.abandon();
    _releaseMouse();
    _trackpadPointer = null;
    _trackpadPosition = null;
    _trackpadRemainder = Offset.zero;
  }

  // ---------------------------------------------------------- keyboard input

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    var code = scancodeFor(event.physicalKey);
    if (code == null) {
      // Windows Unicode packets (touch keyboards and accessibility input)
      // carry text without a USB key position. Their key-up has no character,
      // so publish a complete pair now rather than leaving a remote key held.
      final logical = event.logicalKey.keyId;
      final text =
          event.character ??
          (logical >= 32 && logical <= 0x10ffff
              ? String.fromCharCode(logical)
              : null);
      if (event is! KeyUpEvent &&
          text != null &&
          text.isNotEmpty &&
          text.runes.every((rune) => rune >= 32 && rune != 127)) {
        for (final unit in text.codeUnits) {
          widget.controller.sendUnicode(unit, true);
          widget.controller.sendUnicode(unit, false);
        }
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (!widget.commandAsSuper) {
      code = switch (code) {
        Scancodes.metaLeft => Scancodes.controlLeft,
        Scancodes.metaRight => Scancodes.controlRight,
        _ => code,
      };
    }
    if (event is KeyUpEvent) {
      if (_pressedKeys.remove(event.physicalKey) != null) {
        widget.controller.sendScancode(code, false);
      }
    } else {
      _pressedKeys[event.physicalKey] = code;
      widget.controller.sendScancode(code, true);
    }
    return KeyEventResult.handled;
  }

  // ------------------------------------------------------------------ events

  void _onPointerDown(PointerDownEvent event) {
    _focus.requestFocus();
    if (widget.canRequestFocus) _setRawKeyboard(true);
    if (event.kind == PointerDeviceKind.touch &&
        widget.pointerMode == PointerMode.directTouch) {
      if (widget.effectiveShowCursor) {
        widget.controller.cursor?.leave();
      }
      AgentTrace.log('input.touchDown', {
        'pointer': event.pointer,
        'x': event.localPosition.dx.round(),
        'y': event.localPosition.dy.round(),
        'remote': _view.toRemote(event.localPosition) != null,
      });
      _directTouch.down(event, _view);
      return;
    }
    _placeCursor();
    if (event.kind == PointerDeviceKind.touch) {
      // A touch that reaches here and never becomes a button below has been
      // taken away from this Listener by a recogniser that won the arena --
      // the desk's own window drag is the one that can -- and that is
      // indistinguishable from a click the remote ignored unless the client
      // says which happened.
      AgentTrace.log('input.touchDown', {
        'pointer': event.pointer,
        'x': event.localPosition.dx.round(),
        'y': event.localPosition.dy.round(),
        'remote': _view.toRemote(event.localPosition) != null,
      });
      _touch.update(
        view: _view,
        mode: widget.pointerMode,
        cursor: _cursor,
        zoomable: widget.zoomable,
      );
      _touch.down(event);
      _armLongPress();
      return;
    }
    if (_mousePointer != null) return;
    final p = _view.toRemote(event.localPosition);
    if (p == null) return;
    _mousePointer = event.pointer;
    moveTo(p);
    _updateButtons(event.buttons);
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (event.kind == PointerDeviceKind.touch) {
      if (widget.pointerMode == PointerMode.directTouch) {
        _directTouch.move(event, _view);
        return;
      }
      _touch.update(
        view: _view,
        mode: widget.pointerMode,
        zoomable: widget.zoomable,
      );
      _touch.move(event);
      return;
    }
    _mouseMove(event);
  }

  void _onPointerUp(PointerUpEvent event) {
    if (event.kind == PointerDeviceKind.touch) {
      AgentTrace.log('input.touchUp', {'pointer': event.pointer});
      if (widget.pointerMode == PointerMode.directTouch) {
        _directTouch.up(event, _view);
        return;
      }
      _touch.update(
        view: _view,
        mode: widget.pointerMode,
        zoomable: widget.zoomable,
      );
      _touch.up(event);
      _longPress?.cancel();
      if (widget.pointerMode == PointerMode.touch && !_touch.active) {
        widget.controller.cursor?.leave();
      }
      return;
    }
    if (event.pointer != _mousePointer) return;
    _mouseMove(event);
    _releaseMouse();
  }

  void _onPointerCancel(PointerCancelEvent event) {
    if (event.kind == PointerDeviceKind.touch) {
      AgentTrace.log('input.touchCancel', {'pointer': event.pointer});
      if (widget.pointerMode == PointerMode.directTouch) {
        _directTouch.cancel(event, _view);
        return;
      }
      _touch.cancel(event);
      _longPress?.cancel();
      if (widget.pointerMode == PointerMode.touch && !_touch.active) {
        widget.controller.cursor?.leave();
      }
      return;
    }
    if (event.pointer == _mousePointer) _releaseMouse();
  }

  void _armLongPress() {
    _longPress?.cancel();
    _longPress = Timer(TouchGestureTranslator.longPress, () {
      _touch.update(
        view: _view,
        mode: widget.pointerMode,
        zoomable: widget.zoomable,
      );
      _touch.longPressElapsed();
    });
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final remote = widget.controller.remoteSize ?? Size.zero;
        return LayoutBuilder(
          builder: (context, constraints) {
            final pixelRatio = MediaQuery.devicePixelRatioOf(context);
            var view = RemoteViewport(
              box: Size(constraints.maxWidth, constraints.maxHeight),
              remote: remote,
              zoom: _zoom,
              pan: _pan,
              pixelRatio: _actualPixels ? pixelRatio : null,
            );
            if (_actualPixels && view.fitScale > 0) {
              // Fit changes when the window, server resolution, or monitor DPR
              // changes. Actual pixels must remain 1:1 through all three.
              final zoom = 1 / (pixelRatio * view.fitScale);
              if (_zoom != zoom) {
                _zoom = zoom;
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted && _actualPixels && _zoom == zoom) {
                    widget.onZoomChanged?.call(zoom);
                  }
                });
              }
              view = view.copyWith(zoom: zoom);
            }
            // Rotation and a server resize change the box; a pan that was
            // legal in portrait can throw the picture off a landscape screen.
            _pan = view.clampPan(_pan);
            view = view.copyWith(pan: _pan);
            _view = view;
            return Focus(
              focusNode: _focus,
              autofocus: widget.autofocus,
              canRequestFocus: widget.canRequestFocus,
              onKeyEvent: _onKey,
              onFocusChange: (focused) {
                _setRawKeyboard(focused);
                if (!focused) releaseInput();
              },
              child: Listener(
                behavior: HitTestBehavior.opaque,
                onPointerDown: _onPointerDown,
                onPointerMove: _onPointerMove,
                onPointerHover: (e) {
                  // Only a real pointing device hovers; this is what makes an
                  // external mouse on Android track without a button held.
                  if (e.kind != PointerDeviceKind.touch) _mouseMove(e);
                },
                onPointerUp: _onPointerUp,
                onPointerCancel: _onPointerCancel,
                onPointerPanZoomStart: _trackpadStart,
                onPointerPanZoomUpdate: _trackpadUpdate,
                onPointerPanZoomEnd: _trackpadEnd,
                onPointerSignal: (e) {
                  if (e is PointerScrollEvent) _scroll(e);
                },
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    _RemotePicture(
                      controller: widget.controller,
                      view: _view,
                      layoutEpoch: _layoutEpoch,
                    ),
                    if (widget.effectiveShowCursor)
                      if (widget.controller.cursor case final cursor?)
                        RemoteCursorOverlay(cursor: cursor, view: _view),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
}

/// Positions the picture exactly where [RemoteViewport] says it is, so drawing
/// and hit testing cannot disagree.
class _RemotePicture extends StatelessWidget {
  const _RemotePicture({
    required this.controller,
    required this.view,
    this.layoutEpoch = 0,
  });

  final SessionSurface controller;
  final RemoteViewport view;
  final int layoutEpoch;

  @override
  Widget build(BuildContext context) {
    final id = controller.textureId;
    final image = controller.image;
    final direct = controller.directVideo;
    final frame = controller.graphicsFrame;
    if (view.remote.isEmpty ||
        (id == null && image == null && frame == null && !direct)) {
      if (direct) controller.reportVideoRect(null);
      return const SizedBox.expand();
    }
    final origin = view.origin;
    final drawn = view.drawn;
    // What this picture was actually fitted into, at the point the decision is
    // made. A window drawn at the wrong size looks the same in a screenshot
    // whichever of box, remote or scale is wrong, and the desk and a floated
    // window take different boxes to the same code.
    AgentTrace.logChange('picture.${identityHashCode(controller)}', 'window', {
      'picture': 'fit',
      'surface': identityHashCode(controller),
      'box': '${view.box.width.round()}x${view.box.height.round()}',
      'remote': '${view.remote.width.round()}x${view.remote.height.round()}',
      'drawn': '${drawn.width.round()}x${drawn.height.round()}',
      'origin':
          '${origin.dx.toStringAsFixed(2)},${origin.dy.toStringAsFixed(2)}',
      'scale': view.scale.toStringAsFixed(4),
      'zoom': view.zoom.toStringAsFixed(4),
      // What the engine thinks this view is. A picture fitted correctly into
      // a box the engine then rasterises at a different ratio is magnified by
      // exactly that ratio and cropped, which looks like a fitting mistake
      // and is not one.
      'dpr': MediaQuery.devicePixelRatioOf(context).toStringAsFixed(3),
      'viewDpr': View.of(context).devicePixelRatio.toStringAsFixed(3),
      'physical':
          '${View.of(context).physicalSize.width.round()}x'
          '${View.of(context).physicalSize.height.round()}',
      'kind': frame != null
          ? 'frame'
          : direct
          ? 'direct'
          : id != null
          ? 'texture'
          : 'image',
    });
    return ClipRect(
      child: Stack(
        children: [
          Positioned(
            left: origin.dx,
            top: origin.dy,
            width: drawn.width,
            height: drawn.height,
            child: frame != null
                ? CustomPaint(painter: GraphicsFramePainter(frame))
                : direct
                // The platform shows the picture below the window; clear a
                // hole here and tell it the visible dest plus the matching
                // framebuffer crop, so a zoomed layer is not stretched.
                ? _VideoHole(
                    controller: controller,
                    view: view,
                    layoutEpoch: layoutEpoch,
                  )
                : id != null
                // The compositor scales the texture; no pixels through Dart.
                ? Texture(textureId: id, filterQuality: FilterQuality.medium)
                : RawImage(
                    image: image,
                    fit: BoxFit.fill,
                    filterQuality: FilterQuality.medium,
                  ),
          ),
        ],
      ),
    );
  }
}

/// Clears its rectangle so a platform surface below the window shows through,
/// and reports the visible dest plus framebuffer crop after every layout.
class _VideoHole extends StatefulWidget {
  const _VideoHole({
    required this.controller,
    required this.view,
    required this.layoutEpoch,
  });

  final SessionSurface controller;
  final RemoteViewport view;
  final int layoutEpoch;

  @override
  State<_VideoHole> createState() => _VideoHoleState();
}

class _VideoHoleState extends State<_VideoHole> {
  ui.Rect? _reportedDest;
  ui.Rect? _reportedSource;
  double? _reportedPixelRatio;

  @override
  void didUpdateWidget(_VideoHole oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.view.box != widget.view.box ||
        oldWidget.view.zoom != widget.view.zoom ||
        oldWidget.view.pan != widget.view.pan ||
        oldWidget.view.remote != widget.view.remote ||
        oldWidget.layoutEpoch != widget.layoutEpoch) {
      _reportedDest = null;
    }
  }

  void _report() {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final visible = widget.view.visibleVideo;
    final pixelRatio = View.of(context).devicePixelRatio;
    if (visible == null) {
      if (_reportedDest == null) return;
      _reportedDest = null;
      _reportedSource = null;
      _reportedPixelRatio = null;
      widget.controller.reportVideoRect(null);
      return;
    }
    final local = visible.dest.shift(-widget.view.origin);
    final dest = box.localToGlobal(local.topLeft) & local.size;
    if (dest == _reportedDest &&
        visible.source == _reportedSource &&
        pixelRatio == _reportedPixelRatio) {
      return;
    }
    _reportedDest = dest;
    _reportedSource = visible.source;
    _reportedPixelRatio = pixelRatio;
    widget.controller.reportVideoRect(
      dest,
      source: visible.source,
      pixelRatio: pixelRatio,
    );
  }

  @override
  void dispose() {
    widget.controller.reportVideoRect(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _report();
    });
    return const CustomPaint(
      painter: _ClearPainter(),
      child: SizedBox.expand(),
    );
  }
}

class _ClearPainter extends CustomPainter {
  const _ClearPainter();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..blendMode = BlendMode.clear);
  }

  @override
  bool shouldRepaint(_ClearPainter oldDelegate) => false;
}

class _DirectTouchPointerSink implements DirectTouchSink {
  _DirectTouchPointerSink(this._controller);

  final SessionSurface Function() _controller;

  @override
  bool get canTouch => _controller().canTouch;

  @override
  void sendTouch(int pointerId, TouchAction action, Offset position) {
    final x = position.dx.floor();
    final y = position.dy.floor();
    AgentTrace.log('input.touchContact', {
      'pointer': pointerId,
      'action': action.name,
      'x': x,
      'y': y,
    });
    _controller().sendTouch(
      pointerId: pointerId,
      action: action,
      x: x,
      y: y,
    );
  }

  @override
  void moveTo(Offset position) {
    _controller().sendPointerWithoutCursor(
      position.dx.floor(),
      position.dy.floor(),
      PointerFlags.move,
    );
  }

  @override
  void setButton(Offset position, int flag, bool down) {
    final x = position.dx.floor();
    final y = position.dy.floor();
    AgentTrace.log('input.button', {
      'x': x,
      'y': y,
      'flag': flag,
      'down': down,
    });
    _controller().sendPointerWithoutCursor(
      x,
      y,
      flag | (down ? PointerFlags.down : 0),
    );
  }
}
