import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import 'remote_pointer.dart';

/// Two pointers, because a remote session has two.
///
/// The *local* pointer is where the hand is. It moves the instant input
/// arrives and never waits for the network, so pointing feels like pointing.
/// The *remote* pointer is where the Host last said its own pointer was. It
/// trails the local one by the round trip and shows, without any guessing,
/// how far behind the other machine is. Both wear the shape the Host sent.
///
/// The Host's position reports never drag the local pointer while the hand is
/// moving; they only take it over after catching up to the last local move
/// and once the hand has been still for a while,
/// which is how a Host-side warp (an application moving the pointer, a dialog
/// centring it) reaches the screen without fighting the person holding the
/// mouse.
class RemoteCursor extends ChangeNotifier {
  int kind = 0;
  int shapeSerial = 0;
  ui.Image? image;
  Offset hotspot = Offset.zero;

  /// Where the hand is, in remote pixels. Null until the first input or the
  /// first remote report.
  Offset? position;

  /// Where the Host says its pointer is, in remote pixels. Null until the Host
  /// has said.
  Offset? remotePosition;

  int localMoves = 0;
  int remoteMoves = 0;
  int adopted = 0;

  /// A cursor for one window of a session borrows the session's picture
  /// rather than owning a copy: `ownsImage: false` keeps it from disposing a
  /// picture that other windows are still drawing.
  RemoteCursor({int Function()? micros, this.ownsImage = true})
    : _micros = micros ?? _running();
  final bool ownsImage;
  static int Function() _running() {
    final watch = Stopwatch()..start();
    return () => watch.elapsedMicroseconds;
  }

  /// Microseconds from a clock a test can hold still.
  final int Function() _micros;
  int _lastLocalMicros = -1000000;
  bool _localLeft = false;
  bool _awaitingLocalEcho = false;

  /// How long the hand must be still, after the Host has caught up, before
  /// a remote position is allowed to move the local pointer.
  static const idleBeforeAdopt = Duration(milliseconds: 500);

  bool get visible => kind == 2 || (kind == 3 && image != null);
  bool get localVisible => position != null;

  /// Whether the remote pointer is worth drawing separately: it is known and
  /// it is not sitting under the local one.
  bool get remoteApart {
    final remote = remotePosition, local = position;
    if (remote == null) return false;
    if (local == null) return true;
    return (remote - local).distanceSquared > 1;
  }

  /// The hand moved. Local pointers do not wait for anybody.
  void move(Offset value) {
    _localLeft = false;
    _lastLocalMicros = _micros();
    localMoves++;
    if (position == value) return;
    _awaitingLocalEcho = true;
    position = value;
    notifyListeners();
  }

  /// The Host reported where its pointer is. The remote pointer follows at
  /// once. A late intermediate echo must never move the local pointer back,
  /// however long the hand has been still: time alone cannot acknowledge input.
  void moveRemote(Offset value) {
    remoteMoves++;
    var changed = false;
    if (remotePosition != value) {
      remotePosition = value;
      changed = true;
    }
    final awaiting = _awaitingLocalEcho;
    final local = position;
    if (awaiting && local != null && (value - local).distanceSquared <= 1) {
      _awaitingLocalEcho = false;
      changed = true;
    }
    final idle = _micros() - _lastLocalMicros >= idleBeforeAdopt.inMicroseconds;
    // The matching echo only releases the barrier; it never changes the hand's
    // exact position, including a one-pixel rounding difference across Hosts.
    if (!_localLeft && !awaiting && idle && position != value) {
      position = value;
      adopted++;
      changed = true;
    }
    if (changed) notifyListeners();
  }

  void setShape(int type, int serial, ui.Image? pixels, Offset hot) {
    final old = image;
    kind = type;
    shapeSerial = serial;
    image = pixels;
    hotspot = hot;
    notifyListeners();
    if (ownsImage && old != pixels) old?.dispose();
  }

  /// The hand went to another window: this one no longer has a local pointer
  /// to draw, though it may still show where the remote one is.
  void leave() {
    _localLeft = true;
    _awaitingLocalEcho = false;
    if (position == null) return;
    position = null;
    notifyListeners();
  }

  Map<String, Object?> get status => {
    'mode': 'local',
    'kind': ['unknown', 'hidden', 'default', 'image'][kind],
    'shapeSerial': shapeSerial,
    'localVisible': localVisible,
    'remoteVisible': visible,
    'width': image?.width,
    'height': image?.height,
    'hotX': hotspot.dx,
    'hotY': hotspot.dy,
    'x': position?.dx,
    'y': position?.dy,
    'remoteX': remotePosition?.dx,
    'remoteY': remotePosition?.dy,
    'remoteApart': remoteApart,
    'localMoves': localMoves,
    'remoteMoves': remoteMoves,
    'adopted': adopted,
    'awaitingLocalEcho': _awaitingLocalEcho,
  };

  void reset() {
    if (ownsImage) image?.dispose();
    image = null;
    kind = shapeSerial = localMoves = remoteMoves = adopted = 0;
    hotspot = Offset.zero;
    position = remotePosition = null;
    _lastLocalMicros = -1000000;
    _localLeft = false;
    _awaitingLocalEcho = false;
    notifyListeners();
  }

  @override
  void dispose() {
    if (ownsImage) image?.dispose();
    super.dispose();
  }
}

/// Only this small overlay repaints on motion, including over native video.
class RemoteCursorOverlay extends StatelessWidget {
  const RemoteCursorOverlay({
    super.key,
    required this.cursor,
    required this.view,
  });
  final RemoteCursor cursor;
  final RemoteViewport view;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: cursor,
    builder: (context, _) => MouseRegion(
      // A Host's hidden pointer says nothing about the user's local hand.
      // Keep the system arrow until our own plane can replace it.
      cursor:
          !view.remote.isEmpty &&
              cursor.position != null &&
              (Offset.zero & view.box).contains(view.toLocal(cursor.position!))
          ? SystemMouseCursors.none
          : SystemMouseCursors.basic,
      onExit: (_) => cursor.leave(),
      child: IgnorePointer(
        child: RepaintBoundary(
          child: CustomPaint(
            painter: RemoteCursorPainter(cursor, view),
            size: view.box,
          ),
        ),
      ),
    ),
  );
}

class RemoteCursorPainter extends CustomPainter {
  RemoteCursorPainter(RemoteCursor cursor, this.view)
    : position = cursor.position,
      remotePosition = cursor.visible && cursor.remoteApart
          ? cursor.remotePosition
          : null,
      image = cursor.visible ? cursor.image : null,
      hotspot = cursor.hotspot,
      visible = cursor.visible;
  final RemoteViewport view;
  final Offset? position;

  /// Drawn translucent, and only when it is not under the local pointer.
  final Offset? remotePosition;
  final ui.Image? image;
  final Offset hotspot;
  final bool visible;

  /// How faint the remote pointer is drawn: present enough to read, never
  /// mistaken for the one the hand is holding.
  static const remoteOpacity = 0.45;

  @override
  void paint(Canvas canvas, Size size) {
    if (view.remote.isEmpty) return;
    canvas.save();
    canvas.clipRect((Offset.zero & size).intersect(view.origin & view.drawn));
    if (remotePosition case final remote?) {
      _pointer(canvas, remote, remoteOpacity);
    }
    if (position case final local?) {
      _pointer(canvas, local, 1);
    }
    canvas.restore();
  }

  void _pointer(Canvas canvas, Offset at, double opacity) {
    final point = view.toLocal(at);
    canvas.save();
    canvas.translate(point.dx, point.dy);
    canvas.scale(view.scale);
    if (image case final pixels?) {
      canvas.drawImage(
        pixels,
        -hotspot,
        Paint()
          ..filterQuality = FilterQuality.low
          ..color = Color.fromRGBO(0, 0, 0, opacity),
      );
    } else {
      final arrow = Path()
        ..moveTo(0, 0)
        ..lineTo(0, 23)
        ..lineTo(6, 17)
        ..lineTo(10, 26)
        ..lineTo(14, 24)
        ..lineTo(10, 15)
        ..lineTo(19, 15)
        ..close();
      canvas.drawPath(arrow, Paint()..color = Color.fromRGBO(0, 0, 0, opacity));
      canvas.drawPath(
        arrow,
        Paint()
          ..color = Color.fromRGBO(255, 255, 255, opacity)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(RemoteCursorPainter old) =>
      position != old.position ||
      remotePosition != old.remotePosition ||
      image != old.image ||
      hotspot != old.hotspot ||
      visible != old.visible ||
      view != old.view;
}
