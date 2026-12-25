import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_surface_kit/remote_surface_kit.dart';

typedef _PointerPacket = ({int x, int y, int flags, bool withCursor});

class _FakeSessionSurface extends SessionSurface {
  _FakeSessionSurface() : _cursor = RemoteCursor();

  final RemoteCursor _cursor;
  final List<_PointerPacket> packets = [];

  @override
  int? get textureId => null;

  @override
  ui.Image? get image => null;

  @override
  Size? get remoteSize => const Size(1600, 900);

  @override
  RemoteCursor? get cursor => _cursor;

  @override
  void sendPointer(int x, int y, int flags) {
    _cursor.move(Offset(x.toDouble(), y.toDouble()));
    packets.add((x: x, y: y, flags: flags, withCursor: true));
  }

  @override
  void sendPointerWithoutCursor(int x, int y, int flags) {
    packets.add((x: x, y: y, flags: flags, withCursor: false));
  }

  @override
  void sendScancode(int scancode, bool down) {}

  @override
  void sendUnicode(int codeUnit, bool down) {}

  @override
  void dispose() {
    _cursor.dispose();
    super.dispose();
  }
}

/// Minimal external subclass that only implements the original [SessionSurface]
/// contract without overriding [sendPointerWithoutCursor].
class _LegacySessionSurface extends SessionSurface {
  final List<({int x, int y, int flags})> packets = [];

  @override
  int? get textureId => null;

  @override
  ui.Image? get image => null;

  @override
  Size? get remoteSize => const Size(1600, 900);

  @override
  void sendPointer(int x, int y, int flags) {
    packets.add((x: x, y: y, flags: flags));
  }

  @override
  void sendScancode(int scancode, bool down) {}

  @override
  void sendUnicode(int codeUnit, bool down) {}
}

class _StubBindings implements RdpBindings {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingDirectTouchSink implements DirectTouchSink {
  final List<({String op, Offset position, int? flag, bool? down})> events = [];

  @override
  void moveTo(Offset position) {
    events.add((op: 'move', position: position, flag: null, down: null));
  }

  @override
  void setButton(Offset position, int flag, bool down) {
    events.add((op: 'button', position: position, flag: flag, down: down));
  }
}

class _RecordingPointerSink implements RemotePointerSink {
  final List<String> events = [];

  @override
  void moveTo(Offset position) => events.add('move:$position');

  @override
  void setButton(int flag, bool down) => events.add('button:$flag:$down');

  @override
  void wheel(int packet) => events.add('wheel:$packet');

  @override
  void setView({double? zoom, Offset? pan}) => events.add('view:$zoom:$pan');
}

Widget _wrapSessionView({
  required SessionSurface controller,
  required PointerMode pointerMode,
  bool zoomable = false,
  bool? showCursor,
  GlobalKey<SessionViewState>? viewKey,
}) {
  return Directionality(
    textDirection: TextDirection.ltr,
    child: Align(
      alignment: Alignment.topLeft,
      child: SizedBox(
        width: 800,
        height: 450,
        child: SessionView(
          key: viewKey,
          controller: controller,
          pointerMode: pointerMode,
          zoomable: zoomable,
          showCursor: showCursor,
        ),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    AgentTrace.onEvent = null;
    AgentTrace.clear();
  });

  group('DirectTouchDispatcher unit tests', () {
    const view = RemoteViewport(
      box: Size(800, 600),
      remote: Size(1600, 900),
      zoom: 1,
      pan: Offset.zero,
    );

    test('letterbox tap is ignored and does not press remote edges', () {
      final sink = _RecordingDirectTouchSink();
      final dispatcher = DirectTouchDispatcher(sink: sink);

      // Picture is drawn at y in [75, 525); y = 20 is in the top letterbox.
      dispatcher.down(
        const PointerDownEvent(
          pointer: 1,
          kind: PointerDeviceKind.touch,
          position: Offset(100, 20),
        ),
        view,
      );

      expect(dispatcher.active, isFalse);
      expect(sink.events, isEmpty);
    });

    test('drag into letterbox clamps to remote edge and releases cleanly', () {
      final sink = _RecordingDirectTouchSink();
      final dispatcher = DirectTouchDispatcher(sink: sink);

      dispatcher.down(
        const PointerDownEvent(
          pointer: 1,
          kind: PointerDeviceKind.touch,
          position: Offset(100, 175),
        ),
        view,
      );
      expect(dispatcher.active, isTrue);

      dispatcher.move(
        const PointerMoveEvent(
          pointer: 1,
          kind: PointerDeviceKind.touch,
          position: Offset(100, 0),
        ),
        view,
      );
      expect(sink.events.last.op, 'move');
      expect(sink.events.last.position, const Offset(200, 0));

      dispatcher.up(
        const PointerUpEvent(
          pointer: 1,
          kind: PointerDeviceKind.touch,
          position: Offset(100, 0),
        ),
        view,
      );
      expect(dispatcher.active, isFalse);
      expect(sink.events.last.op, 'button');
      expect(sink.events.last.flag, PointerFlags.button1);
      expect(sink.events.last.down, isFalse);
    });

    test('abandon releases held button at last remote position', () {
      final sink = _RecordingDirectTouchSink();
      final dispatcher = DirectTouchDispatcher(sink: sink);

      dispatcher.down(
        const PointerDownEvent(
          pointer: 1,
          kind: PointerDeviceKind.touch,
          position: Offset(100, 175),
        ),
        view,
      );
      dispatcher.abandon();

      expect(dispatcher.active, isFalse);
      expect(sink.events.last.op, 'button');
      expect(sink.events.last.position, const Offset(200, 200));
      expect(sink.events.last.flag, PointerFlags.button1);
      expect(sink.events.last.down, isFalse);

      // Second abandon is a no-op.
      final count = sink.events.length;
      dispatcher.abandon();
      expect(sink.events.length, count);
    });
  });

  group('SessionView directTouch mode', () {
    testWidgets(
      'PointerDown immediately emits PTR_MOVE + BUTTON1|DOWN before PointerUp',
      (tester) async {
        final surface = _FakeSessionSurface();
        addTearDown(surface.dispose);

        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.directTouch,
            zoomable: false,
          ),
        );

        final gesture = await tester.startGesture(
          const Offset(100, 50),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();

        expect(surface.packets, hasLength(2));
        expect(surface.packets[0], (
          x: 200,
          y: 100,
          flags: PointerFlags.move,
          withCursor: false,
        ));
        expect(surface.packets[1], (
          x: 200,
          y: 100,
          flags: PointerFlags.button1 | PointerFlags.down,
          withCursor: false,
        ));

        await gesture.up();
        await tester.pump();
      },
    );

    testWidgets(
      'small 4 dp PointerMove immediately emits PTR_MOVE with exact remote coords and zero deadzone',
      (tester) async {
        final surface = _FakeSessionSurface();
        addTearDown(surface.dispose);

        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.directTouch,
            zoomable: false,
          ),
        );

        final gesture = await tester.startGesture(
          const Offset(100, 50),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        surface.packets.clear();

        // 4 dp is well below kTouchSlop (18 dp).
        await gesture.moveBy(const Offset(4, 0));
        await tester.pump();

        expect(surface.packets, hasLength(1));
        expect(surface.packets.single, (
          x: 208,
          y: 100,
          flags: PointerFlags.move,
          withCursor: false,
        ));

        await gesture.up();
        await tester.pump();
      },
    );

    testWidgets(
      'holding finger for 600 ms does not emit BUTTON2 and keeps BUTTON1 held until release',
      (tester) async {
        final surface = _FakeSessionSurface();
        addTearDown(surface.dispose);

        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.directTouch,
            zoomable: false,
          ),
        );

        final gesture = await tester.startGesture(
          const Offset(150, 75),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();

        // Hold past TouchpadGesturePolicy.longPress (500 ms).
        await tester.pump(const Duration(milliseconds: 600));

        expect(
          surface.packets.where((p) => (p.flags & PointerFlags.button2) != 0),
          isEmpty,
        );
        // Only the initial move + button1 down should have fired so far.
        expect(surface.packets, hasLength(2));
        expect(
          surface.packets.last.flags,
          PointerFlags.button1 | PointerFlags.down,
        );

        await gesture.up();
        await tester.pump();

        expect(surface.packets.last.flags, PointerFlags.button1);
      },
    );

    testWidgets(
      'PointerUp, PointerCancel, releaseInput, mode switch, and dispose cleanly release BUTTON1',
      (tester) async {
        final surface = _FakeSessionSurface();
        addTearDown(surface.dispose);
        final viewKey = GlobalKey<SessionViewState>();

        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.directTouch,
            zoomable: false,
            viewKey: viewKey,
          ),
        );

        // 1. PointerUp release
        final g1 = await tester.startGesture(
          const Offset(100, 50),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        surface.packets.clear();
        await g1.up();
        await tester.pump();
        expect(surface.packets, hasLength(2));
        expect(surface.packets[0].flags, PointerFlags.move);
        expect(surface.packets[1].flags, PointerFlags.button1);

        // 2. PointerCancel release
        final g2 = await tester.startGesture(
          const Offset(120, 60),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        surface.packets.clear();
        await g2.cancel();
        await tester.pump();
        expect(surface.packets, hasLength(2));
        expect(surface.packets[0].flags, PointerFlags.move);
        expect(surface.packets[1].flags, PointerFlags.button1);

        // 3. releaseInput() while pressed
        final g3 = await tester.startGesture(
          const Offset(140, 70),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        surface.packets.clear();
        viewKey.currentState!.releaseInput();
        await tester.pump();
        expect(surface.packets, hasLength(1));
        expect(surface.packets.single.flags, PointerFlags.button1);
        expect(surface.packets.single.x, 280);
        expect(surface.packets.single.y, 140);
        await g3.up();
        await tester.pump();

        // 4. Mode switch while pressed
        final g4 = await tester.startGesture(
          const Offset(160, 80),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        surface.packets.clear();
        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.trackpad,
            zoomable: false,
            viewKey: viewKey,
          ),
        );
        expect(
          surface.packets.any((p) => p.flags == PointerFlags.button1),
          isTrue,
        );
        await g4.up();
        await tester.pump();

        // Switch back to directTouch for dispose check.
        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.directTouch,
            zoomable: false,
            viewKey: viewKey,
          ),
        );

        // 5. Widget dispose while pressed
        final g5 = await tester.startGesture(
          const Offset(180, 90),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        surface.packets.clear();
        await tester.pumpWidget(const SizedBox.shrink());
        expect(
          surface.packets.any((p) => p.flags == PointerFlags.button1),
          isTrue,
        );
        await g5.up();
      },
    );

    testWidgets(
      'secondary finger does not cancel primary drag, emit wheel/button2/button3, or pan/zoom',
      (tester) async {
        final surface = _FakeSessionSurface();
        addTearDown(surface.dispose);
        final viewKey = GlobalKey<SessionViewState>();

        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.directTouch,
            zoomable: true,
            viewKey: viewKey,
          ),
        );

        final primary = await tester.startGesture(
          const Offset(100, 50),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        surface.packets.clear();

        // Second finger lands, moves wide (would pinch/scroll in touch mode), and lifts.
        final secondary = await tester.startGesture(
          const Offset(300, 150),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        await secondary.moveBy(const Offset(100, 80));
        await tester.pump();
        await secondary.up();
        await tester.pump();

        // No wheel, button2, button3, or premature button1 release occurred.
        expect(surface.packets, isEmpty);
        expect(viewKey.currentState!.zoom, 1.0);

        // Primary finger still drags smoothly.
        await primary.moveBy(const Offset(10, 5));
        await tester.pump();
        expect(surface.packets, hasLength(1));
        expect(surface.packets.single, (
          x: 220,
          y: 110,
          flags: PointerFlags.move,
          withCursor: false,
        ));

        await primary.up();
        await tester.pump();
        expect(surface.packets.last.flags, PointerFlags.button1);
      },
    );

    testWidgets(
      'cursor overlay is not mounted in directTouch by default and cursor never moves',
      (tester) async {
        final surface = _FakeSessionSurface();
        addTearDown(surface.dispose);

        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.directTouch,
            zoomable: false,
          ),
        );

        expect(find.byType(RemoteCursorOverlay), findsNothing);

        final gesture = await tester.startGesture(
          const Offset(100, 50),
          kind: PointerDeviceKind.touch,
        );
        await gesture.moveBy(const Offset(20, 10));
        await gesture.up();
        await tester.pump();

        expect(surface.cursor!.localMoves, 0);
        expect(surface.cursor!.position, isNull);
      },
    );

    test(
      'RdpSessionController cursor suppression and SessionSurface default fallback',
      () {
        final controller = RdpSessionController(bindings: _StubBindings());
        addTearDown(controller.dispose);

        expect(controller.debugCursor.localMoves, 0);
        expect(controller.debugCursor.position, isNull);

        controller.sendPointerWithoutCursor(100, 200, PointerFlags.move);
        expect(controller.debugCursor.localMoves, 0);
        expect(controller.debugCursor.position, isNull);

        controller.sendPointer(300, 400, PointerFlags.move);
        expect(controller.debugCursor.localMoves, 1);
        expect(controller.debugCursor.position, const Offset(300, 400));

        // Legacy SessionSurface subclass falls back to sendPointer.
        final legacy = _LegacySessionSurface();
        addTearDown(legacy.dispose);
        legacy.sendPointerWithoutCursor(42, 84, PointerFlags.move);
        expect(legacy.packets, [(x: 42, y: 84, flags: PointerFlags.move)]);
      },
    );

    testWidgets(
      'showCursor overrides default visibility in directTouch, touch, and trackpad',
      (tester) async {
        final surface = _FakeSessionSurface();
        addTearDown(surface.dispose);

        // showCursor: true mounts RemoteCursorOverlay in directTouch.
        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.directTouch,
            showCursor: true,
          ),
        );
        expect(find.byType(RemoteCursorOverlay), findsOneWidget);

        // showCursor: false suppresses RemoteCursorOverlay and cursor.move in touch.
        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.touch,
            showCursor: false,
          ),
        );
        expect(find.byType(RemoteCursorOverlay), findsNothing);
        final hiddenTouch = await tester.startGesture(
          const Offset(100, 50),
          kind: PointerDeviceKind.touch,
        );
        await hiddenTouch.up();
        await tester.pump();
        expect(surface.cursor!.localMoves, 0);

        // showCursor: false suppresses RemoteCursorOverlay and cursor.move in trackpad.
        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.trackpad,
            showCursor: false,
          ),
        );
        expect(find.byType(RemoteCursorOverlay), findsNothing);
        final hiddenTrackpad = await tester.startGesture(
          const Offset(100, 50),
          kind: PointerDeviceKind.touch,
        );
        await hiddenTrackpad.moveBy(const Offset(20, 0));
        await hiddenTrackpad.up();
        await tester.pump();
        expect(surface.cursor!.localMoves, 0);

        // Touch and trackpad defaults (showCursor: null) mount RemoteCursorOverlay.
        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.touch,
          ),
        );
        expect(find.byType(RemoteCursorOverlay), findsOneWidget);

        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.trackpad,
          ),
        );
        expect(find.byType(RemoteCursorOverlay), findsOneWidget);
      },
    );

    testWidgets(
      'swapping controller while directTouch is held releases BUTTON1 on the previous controller',
      (tester) async {
        final first = _FakeSessionSurface();
        final second = _FakeSessionSurface();
        addTearDown(first.dispose);
        addTearDown(second.dispose);

        await tester.pumpWidget(
          _wrapSessionView(
            controller: first,
            pointerMode: PointerMode.directTouch,
            zoomable: false,
          ),
        );

        final gesture = await tester.startGesture(
          const Offset(100, 50),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        expect(first.packets.last.flags, PointerFlags.button1 | PointerFlags.down);

        await tester.pumpWidget(
          _wrapSessionView(
            controller: second,
            pointerMode: PointerMode.directTouch,
            zoomable: false,
          ),
        );

        expect(first.packets.last.flags, PointerFlags.button1);
        expect(second.packets, isEmpty);

        await gesture.up();
        await tester.pump();
        expect(second.packets, isEmpty);
      },
    );

    testWidgets(
      'swapping controller mid-drag in PointerMode.touch releases BUTTON1 on the previous controller',
      (tester) async {
        final first = _FakeSessionSurface();
        final second = _FakeSessionSurface();
        addTearDown(first.dispose);
        addTearDown(second.dispose);

        await tester.pumpWidget(
          _wrapSessionView(
            controller: first,
            pointerMode: PointerMode.touch,
            zoomable: false,
          ),
        );

        final gesture = await tester.startGesture(
          const Offset(100, 50),
          kind: PointerDeviceKind.touch,
        );
        await gesture.moveBy(const Offset(30, 0));
        await tester.pump();
        expect(
          first.packets.any(
            (p) => p.flags == (PointerFlags.button1 | PointerFlags.down),
          ),
          isTrue,
        );

        await tester.pumpWidget(
          _wrapSessionView(
            controller: second,
            pointerMode: PointerMode.touch,
            zoomable: false,
          ),
        );

        expect(first.packets.last.flags, PointerFlags.button1);
        expect(second.packets, isEmpty);
        expect(second.cursor!.localMoves, 0);

        await gesture.up();
        await tester.pump();
        expect(second.packets, isEmpty);
      },
    );

    testWidgets(
      'directTouch with showCursor: true clears an earlier mouse cursor on touch down',
      (tester) async {
        final surface = _FakeSessionSurface();
        addTearDown(surface.dispose);

        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.directTouch,
            showCursor: true,
          ),
        );

        final mouse = await tester.startGesture(
          const Offset(100, 50),
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryMouseButton,
        );
        await mouse.up();
        await tester.pump();
        expect(surface.cursor!.position, const Offset(200, 100));

        final touch = await tester.startGesture(
          const Offset(150, 75),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        expect(surface.cursor!.position, isNull);
        await touch.up();
        await tester.pump();
      },
    );

    test(
      'TouchGestureTranslator ignores events when configured with PointerMode.directTouch',
      () {
        final sink = _RecordingPointerSink();
        final translator = TouchGestureTranslator(sink: sink);
        const view = RemoteViewport(
          box: Size(400, 200),
          remote: Size(800, 400),
          zoom: 1,
          pan: Offset.zero,
        );
        translator.update(view: view, mode: PointerMode.directTouch);
        translator.down(
          const PointerDownEvent(
            pointer: 1,
            position: Offset(100, 50),
            kind: PointerDeviceKind.touch,
          ),
        );
        translator.move(
          const PointerMoveEvent(
            pointer: 1,
            position: Offset(140, 80),
            kind: PointerDeviceKind.touch,
          ),
        );
        translator.longPressElapsed();
        translator.up(
          const PointerUpEvent(
            pointer: 1,
            position: Offset(140, 80),
            kind: PointerDeviceKind.touch,
          ),
        );
        expect(sink.events, isEmpty);
      },
    );

    testWidgets(
      'backwards compatibility: touch tap clicks on release and leaves cursor on up',
      (tester) async {
        final surface = _FakeSessionSurface();
        addTearDown(surface.dispose);

        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.touch,
            zoomable: false,
          ),
        );

        final gesture = await tester.startGesture(
          const Offset(100, 50),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();

        // PointerMode.touch moves cursor on down, does NOT press BUTTON1 yet.
        expect(
          surface.packets.where((p) => (p.flags & PointerFlags.button1) != 0),
          isEmpty,
        );
        expect(surface.cursor!.position, const Offset(200, 100));

        await gesture.up();
        await tester.pump();

        // Clicks on release...
        expect(
          surface.packets.any(
            (p) => p.flags == (PointerFlags.button1 | PointerFlags.down),
          ),
          isTrue,
        );
        expect(
          surface.packets.any((p) => p.flags == PointerFlags.button1),
          isTrue,
        );
        // ...and clears local cursor position so no stuck arrow remains.
        expect(surface.cursor!.position, isNull);
      },
    );

    testWidgets(
      'backwards compatibility: physical mouse sends immediate down/move/up and moves cursor when showCursor is true',
      (tester) async {
        final surface = _FakeSessionSurface();
        addTearDown(surface.dispose);

        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.directTouch,
            showCursor: true,
          ),
        );

        final mouse = await tester.startGesture(
          const Offset(100, 50),
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryMouseButton,
        );
        await tester.pump();

        expect(surface.packets, hasLength(2));
        expect(surface.packets[0].flags, PointerFlags.move);
        expect(surface.packets[0].withCursor, isTrue);
        expect(
          surface.packets[1].flags,
          PointerFlags.button1 | PointerFlags.down,
        );
        expect(surface.cursor!.position, const Offset(200, 100));

        await mouse.moveBy(const Offset(10, 5));
        await tester.pump();
        expect(surface.cursor!.position, const Offset(220, 110));

        await mouse.up();
        await tester.pump();
        expect(surface.packets.last.flags, PointerFlags.button1);
      },
    );

    testWidgets(
      'backwards compatibility: trackpad mode moves cursor relatively and clicks on tap',
      (tester) async {
        final surface = _FakeSessionSurface();
        addTearDown(surface.dispose);

        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.trackpad,
            zoomable: false,
          ),
        );

        final drag = await tester.startGesture(
          const Offset(100, 50),
          kind: PointerDeviceKind.touch,
        );
        await drag.moveBy(const Offset(20, 0));
        await drag.up();
        await tester.pump();

        expect(surface.packets.any((p) => p.flags == PointerFlags.move), isTrue);
        expect(surface.cursor!.localMoves, greaterThan(0));

        surface.packets.clear();
        final tap = await tester.startGesture(
          const Offset(100, 50),
          kind: PointerDeviceKind.touch,
        );
        await tap.up();
        await tester.pump();

        expect(
          surface.packets.any(
            (p) => p.flags == (PointerFlags.button1 | PointerFlags.down),
          ),
          isTrue,
        );
        expect(
          surface.packets.any((p) => p.flags == PointerFlags.button1),
          isTrue,
        );
      },
    );

    test('SessionSettings.toJson / fromJson round-trips PointerMode.directTouch', () {
      const settings = SessionSettings(pointerMode: PointerMode.directTouch);
      final json = settings.toJson();
      expect(json['pointerMode'], 'directTouch');

      final restored = SessionSettings.fromJson(json);
      expect(restored.pointerMode, PointerMode.directTouch);
      expect(restored, settings);
    });
  });
}
