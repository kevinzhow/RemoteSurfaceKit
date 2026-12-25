import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_surface_kit/remote_surface_kit.dart';

typedef _PointerPacket = ({int x, int y, int flags, bool withCursor});
typedef _TouchPacket = ({int pointerId, TouchAction action, int x, int y});

class _FakeSessionSurface extends SessionSurface {
  _FakeSessionSurface({bool canTouch = false})
    : _cursor = RemoteCursor(),
      _canTouch = canTouch;

  final RemoteCursor _cursor;
  bool _canTouch;
  final List<_PointerPacket> packets = [];
  final List<_TouchPacket> touchEvents = [];

  @override
  bool get canTouch => _canTouch;

  void setCanTouch(bool value, {bool notify = true}) {
    _canTouch = value;
    if (notify) notifyListeners();
  }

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
  void sendTouch({
    required int pointerId,
    required TouchAction action,
    required int x,
    required int y,
  }) {
    touchEvents.add((pointerId: pointerId, action: action, x: x, y: y));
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

class _LegacySessionSurface extends SessionSurface {
  @override
  int? get textureId => null;

  @override
  ui.Image? get image => null;

  @override
  Size? get remoteSize => const Size(1600, 900);

  @override
  void sendPointer(int x, int y, int flags) {}

  @override
  void sendScancode(int scancode, bool down) {}

  @override
  void sendUnicode(int codeUnit, bool down) {}
}

class _StubBindings implements RdpBindings {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingDirectTouchSink extends DirectTouchSink {
  _RecordingDirectTouchSink({this.touchCapable = false});

  bool touchCapable;

  final List<({String op, Offset position, int? flag, bool? down})> events = [];
  final List<({int pointerId, TouchAction action, Offset position})>
  touchEvents = [];

  @override
  bool get canTouch => touchCapable;

  @override
  void sendTouch(int pointerId, TouchAction action, Offset position) {
    touchEvents.add((pointerId: pointerId, action: action, position: position));
  }

  @override
  void moveTo(Offset position) {
    events.add((op: 'move', position: position, flag: null, down: null));
  }

  @override
  void setButton(Offset position, int flag, bool down) {
    events.add((op: 'button', position: position, flag: flag, down: down));
  }
}

class _LegacyDirectTouchSink extends DirectTouchSink {
  final List<String> ops = [];

  @override
  void moveTo(Offset position) => ops.add('move');

  @override
  void setButton(Offset position, int flag, bool down) => ops.add('button');
}

PointerDownEvent _down(int id, double x, double y) => PointerDownEvent(
  pointer: id,
  kind: PointerDeviceKind.touch,
  position: Offset(x, y),
);

PointerMoveEvent _move(int id, double x, double y) => PointerMoveEvent(
  pointer: id,
  kind: PointerDeviceKind.touch,
  position: Offset(x, y),
);

PointerUpEvent _up(int id, double x, double y) => PointerUpEvent(
  pointer: id,
  kind: PointerDeviceKind.touch,
  position: Offset(x, y),
);

PointerCancelEvent _cancel(int id, double x, double y) => PointerCancelEvent(
  pointer: id,
  kind: PointerDeviceKind.touch,
  position: Offset(x, y),
);

Widget _wrapSessionView({
  required SessionSurface controller,
  required PointerMode pointerMode,
  bool zoomable = false,
  bool? showCursor,
  GlobalKey<SessionViewState>? viewKey,
  Size size = const Size(800, 450),
}) {
  return Directionality(
    textDirection: TextDirection.ltr,
    child: Align(
      alignment: Alignment.topLeft,
      child: SizedBox(
        width: size.width,
        height: size.height,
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

  group('DirectTouchDispatcher MS-RDPEI multi-touch unit tests', () {
    const view = RemoteViewport(
      box: Size(800, 600),
      remote: Size(1600, 900),
      zoom: 1,
      pan: Offset.zero,
    );

    test('DirectTouchSink defaults remain source-compatible', () {
      final legacy = _LegacyDirectTouchSink();
      expect(legacy.canTouch, isFalse);
      expect(
        () => legacy.sendTouch(1, TouchAction.down, const Offset(20, 30)),
        returnsNormally,
      );
    });

    test(
      'single-finger tap and drag emits RDPEI events with zero pointer packets',
      () {
        final sink = _RecordingDirectTouchSink(touchCapable: true);
        final dispatcher = DirectTouchDispatcher(sink: sink);

        dispatcher.down(_down(1, 100, 175), view);
        expect(dispatcher.active, isTrue);
        expect(dispatcher.usingTouchChannel, isTrue);
        expect(dispatcher.activeContactCount, 1);

        dispatcher.move(_move(1, 150, 225), view);
        dispatcher.up(_up(1, 150, 225), view);

        expect(dispatcher.active, isFalse);
        expect(dispatcher.usingTouchChannel, isFalse);
        expect(dispatcher.activeContactCount, 0);
        expect(sink.events, isEmpty);
        expect(sink.touchEvents, [
          (
            pointerId: 1,
            action: TouchAction.down,
            position: const Offset(200, 200),
          ),
          (
            pointerId: 1,
            action: TouchAction.move,
            position: const Offset(300, 300),
          ),
          (
            pointerId: 1,
            action: TouchAction.up,
            position: const Offset(300, 300),
          ),
        ]);
      },
    );

    test(
      'simultaneous 2-finger pinch tracks distinct pointerIds with zero pointer packets',
      () {
        final sink = _RecordingDirectTouchSink(touchCapable: true);
        final dispatcher = DirectTouchDispatcher(sink: sink);

        dispatcher.down(_down(11, 200, 275), view);
        dispatcher.down(_down(22, 600, 275), view);
        expect(dispatcher.activeContactCount, 2);

        dispatcher.move(_move(11, 150, 275), view);
        dispatcher.move(_move(22, 650, 275), view);
        dispatcher.up(_up(11, 150, 275), view);
        expect(dispatcher.active, isTrue);
        expect(dispatcher.activeContactCount, 1);

        dispatcher.up(_up(22, 650, 275), view);

        expect(dispatcher.active, isFalse);
        expect(sink.events, isEmpty);
        expect(sink.touchEvents, [
          (
            pointerId: 11,
            action: TouchAction.down,
            position: const Offset(400, 400),
          ),
          (
            pointerId: 22,
            action: TouchAction.down,
            position: const Offset(1200, 400),
          ),
          (
            pointerId: 11,
            action: TouchAction.move,
            position: const Offset(300, 400),
          ),
          (
            pointerId: 22,
            action: TouchAction.move,
            position: const Offset(1300, 400),
          ),
          (
            pointerId: 11,
            action: TouchAction.up,
            position: const Offset(300, 400),
          ),
          (
            pointerId: 22,
            action: TouchAction.up,
            position: const Offset(1300, 400),
          ),
        ]);
      },
    );

    test(
      'supports 10 simultaneous fingers and safely ignores an 11th finger',
      () {
        final sink = _RecordingDirectTouchSink(touchCapable: true);
        final dispatcher = DirectTouchDispatcher(sink: sink);
        expect(DirectTouchDispatcher.maxContacts, 10);

        for (var i = 1; i <= 10; i++) {
          dispatcher.down(_down(i, 40 + i * 50.0, 200), view);
        }
        expect(dispatcher.activeContactCount, 10);
        expect(sink.touchEvents, hasLength(10));

        dispatcher.down(_down(5, 250, 200), view);
        dispatcher.down(_down(11, 700, 200), view);
        dispatcher.move(_move(11, 710, 200), view);
        dispatcher.up(_up(11, 710, 200), view);
        dispatcher.cancel(_cancel(11, 710, 200), view);
        expect(dispatcher.activeContactCount, 10);
        expect(sink.touchEvents, hasLength(10));

        dispatcher.up(_up(1, 90, 200), view);
        expect(dispatcher.activeContactCount, 9);

        dispatcher.down(_down(12, 700, 200), view);
        expect(dispatcher.activeContactCount, 10);
        expect(sink.touchEvents.last.pointerId, 12);
        expect(sink.touchEvents.last.action, TouchAction.down);
      },
    );

    test(
      'letterbox tap ignored and out-of-bounds moves clamp into remote bounds',
      () {
        final sink = _RecordingDirectTouchSink(touchCapable: true);
        final dispatcher = DirectTouchDispatcher(sink: sink);

        dispatcher.down(_down(1, 100, 20), view);
        expect(dispatcher.active, isFalse);
        expect(sink.touchEvents, isEmpty);

        dispatcher.down(_down(1, 100, 175), view);
        dispatcher.move(_move(1, -50, 0), view);
        dispatcher.move(_move(1, 950, 700), view);

        expect(sink.touchEvents[1].position, const Offset(0, 0));
        expect(sink.touchEvents[2].position, const Offset(1599, 899));
      },
    );

    test('cancel and abandon emit TouchAction.cancel in deterministic order', () {
      final sink = _RecordingDirectTouchSink(touchCapable: true);
      final dispatcher = DirectTouchDispatcher(sink: sink);

      dispatcher.down(_down(30, 100, 175), view);
      dispatcher.down(_down(10, 200, 175), view);
      dispatcher.down(_down(20, 300, 175), view);
      sink.touchEvents.clear();

      dispatcher.cancel(_cancel(20, 300, 175), view);
      expect(sink.touchEvents, [
        (
          pointerId: 20,
          action: TouchAction.cancel,
          position: const Offset(600, 200),
        ),
      ]);
      expect(dispatcher.activeContactCount, 2);

      sink.touchEvents.clear();
      dispatcher.abandon();
      expect(dispatcher.active, isFalse);
      expect(dispatcher.usingTouchChannel, isFalse);
      expect(sink.touchEvents, [
        (
          pointerId: 10,
          action: TouchAction.cancel,
          position: const Offset(400, 200),
        ),
        (
          pointerId: 30,
          action: TouchAction.cancel,
          position: const Offset(200, 200),
        ),
      ]);

      dispatcher.abandon();
      expect(sink.touchEvents, hasLength(2));
    });

    test(
      'canTouch false -> true mid-gesture finishes on pointer fallback, next gesture uses RDPEI',
      () {
        final sink = _RecordingDirectTouchSink(touchCapable: false);
        final dispatcher = DirectTouchDispatcher(sink: sink);

        dispatcher.down(_down(1, 100, 175), view);
        expect(dispatcher.usingTouchChannel, isFalse);

        sink.touchCapable = true;

        dispatcher.move(_move(1, 120, 175), view);
        dispatcher.up(_up(1, 120, 175), view);

        expect(sink.touchEvents, isEmpty);
        expect(sink.events.last.op, 'button');
        expect(sink.events.last.down, isFalse);
        expect(dispatcher.active, isFalse);

        sink.events.clear();
        dispatcher.down(_down(2, 200, 175), view);
        expect(dispatcher.usingTouchChannel, isTrue);
        expect(sink.events, isEmpty);
        expect(sink.touchEvents, [
          (
            pointerId: 2,
            action: TouchAction.down,
            position: const Offset(400, 200),
          ),
        ]);
      },
    );

    test(
      'canTouch true -> false mid-gesture cleanly cancels held contacts on move, up, or new down',
      () {
        final sink = _RecordingDirectTouchSink(touchCapable: true);
        final dispatcher = DirectTouchDispatcher(sink: sink);

        dispatcher.down(_down(2, 100, 175), view);
        dispatcher.down(_down(1, 200, 175), view);
        sink.touchEvents.clear();
        sink.touchCapable = false;

        dispatcher.move(_move(1, 210, 175), view);
        expect(dispatcher.active, isFalse);
        expect(sink.touchEvents, [
          (
            pointerId: 1,
            action: TouchAction.cancel,
            position: const Offset(400, 200),
          ),
          (
            pointerId: 2,
            action: TouchAction.cancel,
            position: const Offset(200, 200),
          ),
        ]);

        sink.touchCapable = true;
        sink.touchEvents.clear();
        dispatcher.down(_down(4, 100, 175), view);
        dispatcher.down(_down(3, 200, 175), view);
        sink.touchEvents.clear();
        sink.touchCapable = false;

        dispatcher.up(_up(4, 110, 175), view);
        expect(dispatcher.active, isFalse);
        expect(sink.touchEvents, [
          (
            pointerId: 4,
            action: TouchAction.cancel,
            position: const Offset(220, 200),
          ),
          (
            pointerId: 3,
            action: TouchAction.cancel,
            position: const Offset(400, 200),
          ),
        ]);

        sink.touchCapable = true;
        sink.touchEvents.clear();
        sink.events.clear();
        dispatcher.down(_down(5, 100, 175), view);
        sink.touchEvents.clear();
        sink.touchCapable = false;

        dispatcher.down(_down(6, 300, 175), view);
        expect(dispatcher.active, isTrue);
        expect(dispatcher.usingTouchChannel, isFalse);
        expect(sink.touchEvents, [
          (
            pointerId: 5,
            action: TouchAction.cancel,
            position: const Offset(200, 200),
          ),
        ]);
        expect(sink.events, [
          (op: 'move', position: const Offset(600, 200), flag: null, down: null),
          (
            op: 'button',
            position: const Offset(600, 200),
            flag: PointerFlags.button1,
            down: true,
          ),
        ]);
      },
    );
  });

  group('SessionView directTouch MS-RDPEI integration', () {
    testWidgets(
      'single-finger tap and drag uses RDPEI, traces input.touchContact, never moves cursor, and hides cursor overlay',
      (tester) async {
        final surface = _FakeSessionSurface(canTouch: true);
        addTearDown(surface.dispose);
        final traceEvents = <Map<String, Object?>>[];
        AgentTrace.onEvent = traceEvents.add;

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
        await tester.pump();
        await gesture.moveBy(const Offset(4, 2));
        await tester.pump();
        await gesture.up();
        await tester.pump();

        expect(surface.packets, isEmpty);
        expect(surface.cursor!.localMoves, 0);
        expect(surface.cursor!.position, isNull);
        expect(surface.touchEvents, hasLength(3));
        expect(surface.touchEvents[0].action, TouchAction.down);
        expect(surface.touchEvents[0].x, 200);
        expect(surface.touchEvents[0].y, 100);
        expect(surface.touchEvents[1].action, TouchAction.move);
        expect(surface.touchEvents[1].x, 208);
        expect(surface.touchEvents[1].y, 104);
        expect(surface.touchEvents[2].action, TouchAction.up);
        expect(surface.touchEvents[2].x, 208);
        expect(surface.touchEvents[2].y, 104);
        expect(
          surface.touchEvents.map((e) => e.pointerId).toSet(),
          hasLength(1),
        );

        final contactTraces = traceEvents
            .where((e) => e['type'] == 'input.touchContact')
            .toList();
        expect(contactTraces, hasLength(3));
        expect(
          traceEvents.where((e) => e['type'] == 'input.touch'),
          isEmpty,
        );
      },
    );

    testWidgets(
      'simultaneous 2-finger pinch sends distinct pointerIds and zero pointer packets',
      (tester) async {
        final surface = _FakeSessionSurface(canTouch: true);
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

        final f1 = await tester.startGesture(
          const Offset(200, 150),
          kind: PointerDeviceKind.touch,
        );
        final f2 = await tester.startGesture(
          const Offset(600, 150),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();

        await f1.moveBy(const Offset(-50, 0));
        await f2.moveBy(const Offset(50, 0));
        await tester.pump();

        await f1.up();
        await f2.up();
        await tester.pump();

        expect(surface.packets, isEmpty);
        expect(viewKey.currentState!.zoom, 1.0);
        expect(surface.touchEvents, hasLength(6));
        final ids = surface.touchEvents.map((e) => e.pointerId).toSet();
        expect(ids, hasLength(2));
        expect(
          surface.touchEvents.map((e) => e.action).toList(),
          [
            TouchAction.down,
            TouchAction.down,
            TouchAction.move,
            TouchAction.move,
            TouchAction.up,
            TouchAction.up,
          ],
        );
      },
    );

    testWidgets(
      '10 simultaneous fingers all dispatch and 11th is safely ignored',
      (tester) async {
        final surface = _FakeSessionSurface(canTouch: true);
        addTearDown(surface.dispose);

        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.directTouch,
            zoomable: false,
          ),
        );

        final gestures = <TestGesture>[];
        for (var i = 0; i < 11; i++) {
          gestures.add(
            await tester.startGesture(
              Offset(50 + i * 60.0, 200),
              kind: PointerDeviceKind.touch,
            ),
          );
        }
        await tester.pump();

        expect(surface.packets, isEmpty);
        expect(
          surface.touchEvents.where((e) => e.action == TouchAction.down),
          hasLength(10),
        );

        for (final g in gestures) {
          await g.up();
        }
        await tester.pump();

        expect(
          surface.touchEvents.where((e) => e.action == TouchAction.up),
          hasLength(10),
        );
      },
    );

    testWidgets(
      'PointerCancel, releaseInput, mode switch, controller swap, dispose, and canTouch drop emit TouchAction.cancel',
      (tester) async {
        final surface = _FakeSessionSurface(canTouch: true);
        final replacement = _FakeSessionSurface(canTouch: true);
        addTearDown(surface.dispose);
        addTearDown(replacement.dispose);
        final viewKey = GlobalKey<SessionViewState>();

        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.directTouch,
            zoomable: false,
            viewKey: viewKey,
          ),
        );

        final g1 = await tester.startGesture(
          const Offset(100, 50),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        surface.touchEvents.clear();
        await g1.cancel();
        await tester.pump();
        expect(surface.touchEvents, hasLength(1));
        expect(surface.touchEvents.single.action, TouchAction.cancel);

        final g2a = await tester.startGesture(
          const Offset(120, 60),
          kind: PointerDeviceKind.touch,
        );
        final g2b = await tester.startGesture(
          const Offset(240, 120),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        surface.touchEvents.clear();
        viewKey.currentState!.releaseInput();
        await tester.pump();
        expect(surface.touchEvents, hasLength(2));
        expect(
          surface.touchEvents.every((e) => e.action == TouchAction.cancel),
          isTrue,
        );
        await g2a.up();
        await g2b.up();
        await tester.pump();

        final g3a = await tester.startGesture(
          const Offset(140, 70),
          kind: PointerDeviceKind.touch,
        );
        final g3b = await tester.startGesture(
          const Offset(260, 130),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        surface.touchEvents.clear();
        surface.setCanTouch(false);
        await tester.pump();
        expect(surface.touchEvents, hasLength(2));
        expect(
          surface.touchEvents.every((e) => e.action == TouchAction.cancel),
          isTrue,
        );
        await g3a.up();
        await g3b.up();
        await tester.pump();

        surface.setCanTouch(true);
        await tester.pump();

        final g4 = await tester.startGesture(
          const Offset(160, 80),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        surface.touchEvents.clear();
        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.trackpad,
            zoomable: false,
            viewKey: viewKey,
          ),
        );
        expect(surface.touchEvents, hasLength(1));
        expect(surface.touchEvents.single.action, TouchAction.cancel);
        await g4.up();
        await tester.pump();

        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.directTouch,
            zoomable: false,
            viewKey: viewKey,
          ),
        );

        final g5 = await tester.startGesture(
          const Offset(180, 90),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        surface.touchEvents.clear();
        await tester.pumpWidget(
          _wrapSessionView(
            controller: replacement,
            pointerMode: PointerMode.directTouch,
            zoomable: false,
            viewKey: viewKey,
          ),
        );
        expect(surface.touchEvents, hasLength(1));
        expect(surface.touchEvents.single.action, TouchAction.cancel);
        expect(replacement.touchEvents, isEmpty);
        await g5.up();
        await tester.pump();

        final g6 = await tester.startGesture(
          const Offset(200, 100),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        replacement.touchEvents.clear();
        await tester.pumpWidget(const SizedBox.shrink());
        expect(replacement.touchEvents, hasLength(1));
        expect(replacement.touchEvents.single.action, TouchAction.cancel);
        await g6.up();
      },
    );

    testWidgets(
      'RDPEI ignores letterbox taps and clamps drags to [0, width-1] x [0, height-1]',
      (tester) async {
        final surface = _FakeSessionSurface(canTouch: true);
        addTearDown(surface.dispose);

        await tester.pumpWidget(
          _wrapSessionView(
            controller: surface,
            pointerMode: PointerMode.directTouch,
            zoomable: false,
            size: const Size(800, 600),
          ),
        );

        final letterbox = await tester.startGesture(
          const Offset(100, 20),
          kind: PointerDeviceKind.touch,
        );
        await letterbox.up();
        await tester.pump();
        expect(surface.touchEvents, isEmpty);

        final drag = await tester.startGesture(
          const Offset(100, 175),
          kind: PointerDeviceKind.touch,
        );
        await drag.moveTo(const Offset(-40, 0));
        await drag.moveTo(const Offset(900, 700));
        await drag.up();
        await tester.pump();

        expect(surface.touchEvents[1].x, 0);
        expect(surface.touchEvents[1].y, 0);
        expect(surface.touchEvents[2].x, 1599);
        expect(surface.touchEvents[2].y, 899);
      },
    );

    test(
      'RdpSessionController touch defaults and SessionSurface backwards compatibility',
      () {
        final controller = RdpSessionController(bindings: _StubBindings());
        addTearDown(controller.dispose);

        expect(controller.canTouch, isFalse);
        controller.sendTouch(
          pointerId: 1,
          action: TouchAction.down,
          x: 200,
          y: 300,
        );
        expect(controller.debugCursor.localMoves, 0);
        expect(controller.debugCursor.position, isNull);

        final legacy = _LegacySessionSurface();
        addTearDown(legacy.dispose);
        expect(legacy.canTouch, isFalse);
        expect(
          () => legacy.sendTouch(
            pointerId: 1,
            action: TouchAction.down,
            x: 200,
            y: 300,
          ),
          returnsNormally,
        );
      },
    );
  });
}
