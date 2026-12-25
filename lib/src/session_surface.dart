import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import 'bindings.dart' show TouchAction;
import 'graphics/frame.dart';
import 'remote_cursor.dart';

/// A desktop or application window that can be drawn and receive remote input.
abstract class SessionSurface extends ChangeNotifier {
  int? get textureId;
  ui.Image? get image;
  GraphicsFrame? get graphicsFrame => null;
  ui.Size? get remoteSize;
  RemoteCursor? get cursor => null;
  void sendPointer(int x, int y, int flags);

  /// Sends pointer input without moving or showing the local cursor overlay.
  /// Defaults to [sendPointer] so external subclasses remain source-compatible.
  void sendPointerWithoutCursor(int x, int y, int flags) =>
      sendPointer(x, y, flags);

  /// Whether the remote session currently accepts multi-touch contacts over
  /// MS-RDPEI. Defaults to false so external subclasses remain source-compatible.
  bool get canTouch => false;

  /// Sends one MS-RDPEI contact event without updating local cursor state.
  /// Defaults to a no-op so external subclasses remain source-compatible.
  void sendTouch({
    required int pointerId,
    required TouchAction action,
    required int x,
    required int y,
  }) {}

  void sendScancode(int scancode, bool down);
  void sendUnicode(int codeUnit, bool down);

  /// True when the platform presents the picture itself, below the Flutter
  /// window, and the view only clears the rectangle it should show through.
  bool get directVideo => false;

  /// Where the picture is drawn, in logical pixels of the view; null hides it.
  /// [source] is the same region as a 0–1 rectangle of the remote framebuffer.
  /// [pixelRatio] is the Flutter view's device pixel ratio, so Android can
  /// convert without guessing from DisplayMetrics after a rotation.
  void reportVideoRect(ui.Rect? rect, {ui.Rect? source, double? pixelRatio}) {}

  /// Drop a cached dest so the next layout reports after rotation.
  void invalidateVideoRect() {}
}
