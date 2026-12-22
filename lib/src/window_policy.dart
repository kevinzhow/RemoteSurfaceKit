import 'dart:ffi' hide Size;
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/animation.dart';

import 'window_policy_bindings.g.dart';

typedef _Configuration = ({
  Size minimum,
  Size maximum,
  Curve curve,
  Duration windowOpen,
  Duration windowClose,
  Duration popupOpen,
  Duration popupClose,
  Duration railRelease,
  Duration deskSettling,
});

/// UI types over the same Swift policy used by the native window adapters.
abstract final class SharedWindowPolicy {
  static final _bindings = WindowPolicyBindings(_open());
  static final _configuration = _readConfiguration();
  // Calls are synchronous on one isolate; no native callback reenters Dart.
  static final _origin = calloc<RSWindowDeskGeometry>();
  static final _resized = calloc<RSWindowDeskGeometry>();

  static DynamicLibrary _open() {
    final override = Platform.environment['REMOTE_SURFACE_FRAME_LIBRARY'];
    if (override != null) return DynamicLibrary.open(override);
    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      final name = Platform.isWindows
          ? 'rsframe.dll'
          : Platform.isMacOS
          ? 'librsframe.dylib'
          : 'librsframe.so';
      final directory = Platform.isWindows ? 'windows-build' : 'build';
      return DynamicLibrary.open(
        '${Directory.current.path}/native/bridge/$directory/$name',
      );
    }
    if (Platform.isMacOS) {
      final contents = File(Platform.resolvedExecutable).parent.parent.path;
      return DynamicLibrary.open('$contents/Frameworks/librsframe.dylib');
    }
    if (Platform.isWindows) {
      return DynamicLibrary.open(
        '${File(Platform.resolvedExecutable).parent.path}/rsframe.dll',
      );
    }
    if (Platform.isAndroid || Platform.isLinux) {
      return DynamicLibrary.open('librsframe.so');
    }
    if (Platform.isIOS) {
      // rsframe.framework, as native/build-ios.sh packages every library.
      final app = File(Platform.resolvedExecutable).parent.path;
      return DynamicLibrary.open('$app/Frameworks/rsframe.framework/rsframe');
    }
    throw UnsupportedError(
      'Shared window policy is unavailable on ${Platform.operatingSystem}',
    );
  }

  static Duration _duration(double milliseconds) =>
      Duration(microseconds: (milliseconds * 1000).round());
  static _Configuration _readConfiguration() {
    final pointer = calloc<RSWindowPolicyConfiguration>();
    try {
      if (_bindings.rs_window_policy_configuration(
                pointer,
                sizeOf<RSWindowPolicyConfiguration>(),
              ) ==
              0 ||
          pointer.ref.version != 1) {
        throw StateError('Shared Swift window policy ABI is unavailable');
      }
      final value = pointer.ref;
      return (
        minimum: Size(value.minimum_width, value.minimum_height),
        maximum: Size(value.maximum_width, value.maximum_height),
        curve: Cubic(
          value.ease_x1,
          value.ease_y1,
          value.ease_x2,
          value.ease_y2,
        ),
        windowOpen: _duration(value.window_open_ms),
        windowClose: _duration(value.window_close_ms),
        popupOpen: _duration(value.popup_open_ms),
        popupClose: _duration(value.popup_close_ms),
        railRelease: _duration(value.rail_release_ms),
        deskSettling: _duration(value.desk_settling_ms),
      );
    } finally {
      calloc.free(pointer);
    }
  }

  static Size get minimum => _configuration.minimum;
  static Size get maximum => _configuration.maximum;
  static Curve get curve => _configuration.curve;
  static Duration get deskSettling => _configuration.deskSettling;
  static Duration duration({required bool popup, required bool closing}) =>
      popup
      ? (closing ? _configuration.popupClose : _configuration.popupOpen)
      : (closing ? _configuration.windowClose : _configuration.windowOpen);
  static bool acceptsRemoteMove(
    Offset reported,
    Offset sent,
    Duration? since,
  ) =>
      _bindings.rs_window_accepts_desk_move(
        reported.dx,
        reported.dy,
        sent.dx,
        sent.dy,
        // The ABI's negative sentinel means no local move was sent. A wall
        // clock correction must instead keep waiting for that move's reply.
        since == null
            ? -1
            : since.isNegative
            ? 0
            : since.inMicroseconds / 1000,
      ) !=
      0;

  static ({Offset origin, Size size}) resizeOnDesk({
    required Offset origin,
    required Size size,
    required int edge,
    required Offset delta,
    required double scale,
    required Size bounds,
  }) {
    _origin.ref
      ..local_x = origin.dx
      ..local_y = origin.dy
      ..remote_width = size.width
      ..remote_height = size.height;
    if (_bindings.rs_window_resize_on_desk(
          _origin,
          delta.dx,
          delta.dy,
          edge,
          scale,
          bounds.width,
          bounds.height,
          _resized,
        ) ==
        0) {
      return (origin: origin, size: size);
    }
    final value = _resized.ref;
    return (
      origin: Offset(value.local_x, value.local_y),
      size: Size(value.remote_width, value.remote_height),
    );
  }

  static Map<String, Object> get diagnostics => {
    'implementation': 'swift',
    'version': 1,
    'liveTransitions': _bindings.rs_window_live_transitions(),
    'railReleaseMs': _configuration.railRelease.inMicroseconds / 1000,
    'deskSettlingMs': _configuration.deskSettling.inMicroseconds / 1000,
  };
}
