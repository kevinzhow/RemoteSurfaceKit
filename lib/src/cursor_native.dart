import 'dart:ffi';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ffi/ffi.dart';

import 'cursor_bindings.g.dart';
import 'remote_cursor.dart';

class NativeCursor {
  NativeCursor(DynamicLibrary library, this.cursor)
    : _api = CursorBindings(library);
  final CursorBindings _api;
  final RemoteCursor cursor;
  final _info = calloc<RdpCursorInfo>();
  final _input = calloc<RdpInputInfo>();
  Map<String, Object?>? get inputStatus {
    final session = _session;
    if (session == null || _api.rdp_session_input_info(session, _input) == 0) {
      return null;
    }
    final stats = _input.ref;
    return {
      "queued": stats.queued,
      "highWater": stats.high_water,
      "sent": stats.sent,
      "coalescedMoves": stats.coalesced,
      "meanQueueMilliseconds": stats.mean_queue_ms,
      "maxQueueMilliseconds": stats.max_queue_ms,
      "meanSendMilliseconds": stats.mean_send_ms,
      "maxSendMilliseconds": stats.max_send_ms,
    };
  }

  Pointer<RdpSession>? _session;
  int _shape = 0, _position = 0, _generation = 0;
  bool _decoding = false;

  bool attach(Pointer<Void> session) {
    reset();
    if (_api.rdp_session_enable_cursor(session.cast()) == 0) return false;
    _session = session.cast();
    return true;
  }

  void poll() {
    final session = _session;
    if (session == null || _api.rdp_session_cursor_info(session, _info) == 0) {
      return;
    }
    final info = _info.ref;
    if (info.position_serial != _position) {
      _position = info.position_serial;
      cursor.moveRemote(ui.Offset(info.x.toDouble(), info.y.toDouble()));
    }
    if (_decoding || info.shape_serial == _shape) return;
    final serial = info.shape_serial;
    final kind = info.kind;
    final hotspot = ui.Offset(info.hot_x.toDouble(), info.hot_y.toDouble());
    if (kind != 3) {
      _shape = serial;
      cursor.setShape(kind, serial, null, hotspot);
      return;
    }
    final width = info.width, height = info.height;
    if (width <= 0 || height <= 0 || width > 384 || height > 384) return;
    final length = width * height * 4;
    final bytes = calloc<Uint8>(length);
    Uint8List? owned;
    try {
      if (_api.rdp_session_copy_cursor(session, serial, bytes, length) ==
          length) {
        owned = Uint8List.fromList(bytes.asTypedList(length));
      }
    } finally {
      calloc.free(bytes);
    }
    if (owned == null) return;
    final generation = _generation;
    _decoding = true;
    ui.decodeImageFromPixels(owned, width, height, ui.PixelFormat.rgba8888, (
      image,
    ) {
      if (generation != _generation) {
        image.dispose();
        return;
      }
      _decoding = false;
      _shape = serial;
      cursor.setShape(kind, serial, image, hotspot);
      poll();
    });
  }

  void reset() {
    _generation++;
    _session = null;
    _shape = _position = 0;
    _decoding = false;
    cursor.reset();
  }

  void dispose() {
    reset();
    calloc.free(_info);
    calloc.free(_input);
  }
}
