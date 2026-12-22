import 'dart:async';
import 'dart:ffi';
import 'dart:ui' as ui;

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../agent/trace.dart';
import '../native_ownership_bindings.g.dart' as ownership;
import '../native_resource.dart';
import '../process_environment.dart';

import 'bindings.g.dart';
import 'compositor.dart';
import 'frame.dart';

class _Presentation {
  const _Presentation(
    this.surface,
    this.generation,
    this.window,
    this.width,
    this.height,
    this.serial,
    this.published,
    this.outputRect,
    this.outputWidth,
    this.outputHeight,
    this.frameId,
    this.lease,
  );
  final int surface, generation, window, width, height, serial, published;
  /// The RDPGFX frame marker this picture arrived under.
  final int frameId;
  final ui.Rect outputRect;
  final int outputWidth, outputHeight;
  final NativeResource<RdpGraphicsLease> lease;
}

/// Native wakes arrive through the platform plugin. All FFI operations remain
/// synchronous reads on the Dart isolate, with owned per-update pixel leases.
class FlutterGraphicsSession implements Finalizable {
  FlutterGraphicsSession._(this.compositor) {
    _updateFinalizer.attach(this, _update.cast(), detach: this);
  }
  static final _updateFinalizer = NativeFinalizer(calloc.nativeFree);
  static const _channel = MethodChannel('remote_surface/texture');
  static final _sessions = <int, FlutterGraphicsSession>{};
  static bool _handlerInstalled = false;
  final FlutterSurfaceCompositor compositor;
  late GraphicsBindings _bindings;
  late NativeFinalizer _leaseFinalizer;
  Pointer<RdpSession>? _session;
  final _update = calloc<RdpGraphicsUpdate>();
  Future<void>? _pumping, _closing;
  bool _stopped = false, _wakePending = false;
  final _frames = <int, GraphicsFrame>{};
  final _windowPresentations = <int, _Presentation>{};
  final _traceGeometry = <int, String>{};
  final _pending = <int, _Presentation>{};
  final _outputs = <int, GraphicsLayer>{};
  final _outputPresentations = <int, _Presentation>{};
  int _outputWidth = 0, _outputHeight = 0;
  bool _outputDirty = false;
  int _composedFrames = 0, _stalePresentations = 0;
  void Function(int window, GraphicsFrame frame)? onFrame;
  void Function(Object error)? onError;
  /// The last picture composed for this window, until a newer one replaces
  /// it.
  ///
  /// Deliberately not gated on the lease still being current. A lease stops
  /// being current the moment the Host replaces the window's surface, which
  /// is what an application does whenever it resizes itself — opening a
  /// sidebar or a dialog. Under scene transactions that replacement is part
  /// of a transaction the window's geometry waits for, and the picture on
  /// screen is the committed one until the next commit brings a newer one;
  /// this is what "until a newer one replaces it" means there. The pixels
  /// are ours either way: this presentation's lease is held until
  /// [_removeWindowFrame] releases it, which happens only when a newer frame
  /// arrives or the session closes.
  GraphicsFrame? frame(int window) {
    if (!active) return null;
    return _frames[window];
  }

  /// The size, in the client's own pixels, that the Host mapped this
  /// window's current picture to.
  ///
  /// `MapSurfaceToScaledWindow` carries both the surface and the rectangle it
  /// is mapped to, and their ratio is the scale the Host actually rendered
  /// at. That is not always the scale the client asked for: a macOS Host
  /// clamps to its own display's density, because asking ScreenCaptureKit for
  /// 2x on a 1x display upscales a bitmap rather than producing detail. A
  /// client that assumes its request was granted then divides by two and
  /// draws every one of that Host's windows at half size. Nothing has to be
  /// inferred — the Host says it with every picture.
  ///
  /// Kept beside [frame] and released with it, so a picture and the size it
  /// is of can never disagree.
  ui.Size? shownSize(int window) {
    if (!active || _frames[window] == null) return null;
    return _windowPresentations[window]?.outputRect.size;
  }

  /// The RDPGFX frame marker the window's current picture arrived under:
  /// what a Host's `scene` transaction names to say which picture completes
  /// it. Null before the first picture.
  int? presentedFrameId(int window) {
    if (!active || _frames[window] == null) return null;
    return _windowPresentations[window]?.frameId;
  }

  Map<String, Object?> get statistics => {
    'active': active,
    'composedFrames': _composedFrames,
    'stalePresentations': _stalePresentations,
    'surfaces': [
      for (final surface in compositor.surfaces)
        {
          'id': surface.id,
          'generation': surface.generation,
          'width': surface.width,
          'height': surface.height,
          'colorSnapshots': surface.colorSnapshots,
          'alphaSnapshots': surface.alphaSnapshots,
        },
    ],
  };
  bool get active =>
      _session != null &&
      _bindings.rdp_session_flutter_graphics_active(_session!) != 0;

  static Future<FlutterGraphicsSession?> prepare({
    bool applications = false,
    bool? enableFlutterGpu,
  }) async {
    final enabled =
        enableFlutterGpu ??
        (environmentVariable('REMOTE_SURFACE_FLUTTER_GPU') != '0');
    if (!enabled) return null;
    try {
      if (await _channel.invokeMethod<bool>('graphicsCapabilities', {
            'applications': applications,
          }) !=
          true) {
        return null;
      }
      final compositor = await FlutterSurfaceCompositor.create();
      if (!_handlerInstalled) {
        _handlerInstalled = true;
        _channel.setMethodCallHandler((call) async {
          if (call.method == 'graphicsReady' && call.arguments is int) {
            _sessions[call.arguments]?.wake();
          }
        });
      }
      return FlutterGraphicsSession._(compositor);
    } catch (error) {
      debugPrint('[graphics/flutter] unavailable: $error');
      return null;
    }
  }

  Future<void> attach(DynamicLibrary library, int address) async {
    _bindings = GraphicsBindings(library);
    _leaseFinalizer = nativeResourceFinalizer(
      ownership.NativeOwnershipBindings(library).addresses.rdp_graphics_release
          .cast(),
    );
    final pointer = Pointer<RdpSession>.fromAddress(address);
    if (_bindings.rdp_session_enable_flutter_graphics(pointer) == 0) {
      throw StateError('Cannot enable the Flutter graphics stream');
    }
    _session = pointer;
    _sessions[address] = this;
    await _channel.invokeMethod<void>('watchGraphics', address);
    wake();
  }

  void wake() {
    if (_stopped || _session == null) return;
    if (_pumping != null) {
      _wakePending = true;
      return;
    }
    _wakePending = false;
    final completer = Completer<void>();
    _pumping = completer.future;
    unawaited(() async {
      try {
        await _drain();
      } catch (error, stack) {
        _stopped = true;
        final session = _session;
        if (session != null) _bindings.rdp_session_stop_graphics(session);
        debugPrint('[graphics/flutter] $error\n$stack');
        onError?.call(error);
      } finally {
        _pumping = null;
        completer.complete();
        if (_wakePending) wake();
      }
    }());
  }

  Future<void> _drain() async {
    final session = _session!;
    final budget = Stopwatch()..start();
    while (!_stopped) {
      var rawLease = _bindings.rdp_session_take_graphics(session, _update);
      if (rawLease == nullptr) {
        await _present();
        // A frame can span more decoder pictures/windows than the native pool.
        // Retire sampled video at an idle boundary even before EndFrame arrives;
        // the resulting backing images remain private until a presentation.
        await compositor.flushVideoUpdates();
        budget.reset();
        // A wake can arrive while a GPU command is in flight. Clear the native
        // coalescing flag, then inspect once more to close that handoff race.
        await _channel.invokeMethod<void>('graphicsIdle', session.address);
        if (_stopped) return;
        rawLease = _bindings.rdp_session_take_graphics(session, _update);
        if (rawLease == nullptr) return;
      }
      final lease = NativeResource(
        rawLease,
        _bindings.rdp_graphics_release,
        _leaseFinalizer,
      );
      var transferred = false;
      try {
        final u = _update.ref;
        if (u.kind == 1) {
          _discardPending(u.surface);
          _removeOutput(u.surface);
          compositor.createSurface(u.surface, u.generation, u.width, u.height);
          continue;
        }
        final surface = compositor.surface(u.surface);
        if (surface == null || surface.generation != u.generation) continue;
        final rect = ui.Rect.fromLTWH(
          u.x.toDouble(),
          u.y.toDouble(),
          u.rect_width.toDouble(),
          u.rect_height.toDouble(),
        );
        switch (u.kind) {
          case 2:
          case 3:
            // Once the next frame starts, an older presentation must not expose
            // that frame's incomplete deltas if the producer pauses mid-frame.
            _discardPending(u.surface);
            await surface.pixels(
              rect,
              u.pixels.asTypedList(u.length),
              alphaOnly: u.kind == 3,
            );
          case 4:
            _discardPending(u.surface);
            final texture = await _channel.invokeMethod<int>(
              'createVideoTexture',
              lease.address,
            );
            if (texture == null) {
              throw StateError('Cannot import a decoder frame');
            }
            final owned = lease;
            try {
              await surface.video(
                rect,
                texture,
                ui.Size(u.width.toDouble(), u.height.toDouble()),
                () async {
                  try {
                    await _channel.invokeMethod<void>(
                      'disposeVideoTexture',
                      texture,
                    );
                  } finally {
                    owned.release();
                  }
                },
              );
              transferred = true;
            } finally {
              if (!transferred) {
                await _channel.invokeMethod<void>(
                  'disposeVideoTexture',
                  texture,
                );
              }
            }
          case 5:
            _discardPending(u.surface);
            _pending[u.surface] = _Presentation(
              u.surface,
              u.generation,
              u.window,
              u.width,
              u.height,
              u.serial,
              u.published_ns,
              rect,
              u.output_width,
              u.output_height,
              u.frame_id,
              lease,
            );
            transferred = true;
            // Coalesce presentation, never delta data. The time budget prevents
            // a busy producer from indefinitely postponing visible progress.
            if (budget.elapsedMicroseconds >= 8000) {
              await _present();
              budget.reset();
            }
          case 6:
            _discardPending(u.surface);
            _removeOutput(u.surface);
            await compositor.deleteSurface(u.surface, u.generation);
        }
      } finally {
        if (!transferred) lease.release();
      }
    }
  }

  Future<void> _present() async {
    final pending = _pending.values.toList();
    final transferred = <_Presentation>{};
    _pending.clear();
    _traceGeometry.clear();
    try {
      for (final p in pending) {
        if (!_presentationCurrent(p)) continue;
        final surface = compositor.surface(p.surface);
        if (surface == null || surface.generation != p.generation) continue;
        final frame = await surface.presentFrame(p.width, p.height);
        if (frame == null) continue;
        // The four sizes that have to agree: the surface the Host allocated,
        // the size it says this picture is mapped at, and the size the
        // picture ends up declaring. When they part, the picture is drawn
        // inside its own frame and whatever it stops covering shows through.
        AgentTrace.logChange('present.${p.window}', 'graphics.present', {
          'window': p.window,
          'surface': p.surface,
          'surfaceWidth': surface.width,
          'surfaceHeight': surface.height,
          'mappedWidth': p.width,
          'mappedHeight': p.height,
          'frameWidth': frame.width,
          'frameHeight': frame.height,
          'rectX': p.outputRect.left.round(),
          'rectY': p.outputRect.top.round(),
          'rectWidth': p.outputRect.width.round(),
          'rectHeight': p.outputRect.height.round(),
          'frameId': p.frameId,
        });
        if (environmentVariable('REMOTE_SURFACE_TRACE_WINDOWS') == '1') {
          final geometry =
              '${surface.width}x${surface.height} -> ${frame.width}x${frame.height}';
          if (_traceGeometry[p.window] != geometry) {
            _traceGeometry[p.window] = geometry;
            debugPrint('[graphics-window] window=${p.window} pixels=$geometry');
          }
        }
        if (!_presentationCurrent(p)) {
          frame.dispose();
          continue;
        }
        _composedFrames++;
        if (p.window == 0) {
          _removeOutput(p.surface);
          _outputs[p.surface] = GraphicsLayer(p.outputRect, frame);
          _outputPresentations[p.surface] = p;
          transferred.add(p);
          _outputWidth = p.outputWidth;
          _outputHeight = p.outputHeight;
          _outputDirty = true;
        } else {
          _removeWindowFrame(p.window);
          _frames[p.window] = frame;
          _windowPresentations[p.window] = p;
          // onFrame can synchronously notice a native window deletion and
          // release this frame. Ownership has already left this drain batch.
          transferred.add(p);
          onFrame?.call(p.window, frame);
        }
        if (environmentVariable('REMOTE_SURFACE_LATENCY_TRACE') == '1') {
          final ready = _bindings.rdp_graphics_now_ns();
          debugPrint(
            '[latency/flutter] ready window=${p.window} serial=${p.serial} '
            'published_ns=${p.published} ready_ns=$ready '
            'queue_to_ready_us=${(ready - p.published) ~/ 1000}',
          );
        }
      }
    } finally {
      for (final p in pending) {
        if (!transferred.contains(p)) {
          p.lease.release();
        }
      }
    }
    for (final p in _outputPresentations.values.toList()) {
      if (!_presentationCurrent(p)) _removeOutput(p.surface);
    }
    if (_outputDirty && !_stopped && _outputWidth > 0 && _outputHeight > 0) {
      final frame = GraphicsFrame.compose(
        _outputWidth,
        _outputHeight,
        _outputs.values,
      );
      if (_stopped ||
          !_outputPresentations.values.every(_presentationCurrent)) {
        frame.dispose();
        return;
      }
      _frames.remove(0)?.dispose();
      _frames[0] = frame;
      _outputDirty = false;
      onFrame?.call(0, frame);
    }
  }

  bool _presentationCurrent(_Presentation presentation) {
    if (_stopped || !_leaseCurrent(presentation)) {
      _stalePresentations++;
      return false;
    }
    return true;
  }

  bool _leaseCurrent(_Presentation presentation) =>
      _bindings.rdp_graphics_lease_current(presentation.lease.pointer) != 0;

  void _removeWindowFrame(int window) {
    _frames.remove(window)?.dispose();
    final presentation = _windowPresentations.remove(window);
    if (presentation != null) {
      presentation.lease.release();
    }
  }

  void _discardPending(int surface) {
    final presentation = _pending.remove(surface);
    if (presentation != null) {
      presentation.lease.release();
    }
  }

  void _removeOutput(int surface) {
    final presentation = _outputPresentations.remove(surface);
    if (presentation != null) {
      presentation.lease.release();
    }
    final output = _outputs.remove(surface);
    if (output == null) return;
    output.frame.dispose();
    _outputDirty = true;
  }

  void forgetWindow(int window) {
    _traceGeometry.remove(window);
    // An old Dart view can finish detaching after the native ID was reused.
    // Its cleanup must not discard a frame owned by the new generation.
    final presentation = _windowPresentations[window];
    if (presentation == null || !_leaseCurrent(presentation)) {
      _removeWindowFrame(window);
    }
    for (final surface
        in _pending.values
            .where((p) => p.window == window && !_leaseCurrent(p))
            .map((p) => p.surface)
            .toList()) {
      _discardPending(surface);
    }
  }

  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    _stopped = true;
    final session = _session;
    if (session != null) {
      _bindings.rdp_session_stop_graphics(session);
      _sessions.remove(session.address);
      await _channel.invokeMethod<void>('unwatchGraphics', session.address);
    }
    await _pumping;
    await compositor.dispose();
    for (final window in _frames.keys.toList()) {
      _removeWindowFrame(window);
    }
    for (final surface in _outputs.keys.toList()) {
      _removeOutput(surface);
    }
    for (final surface in _pending.keys.toList()) {
      _discardPending(surface);
    }
    _session = null;
    _updateFinalizer.detach(this);
    calloc.free(_update);
  }
}
