import 'clipboard_mirror.dart';
import 'host_capabilities.dart';
import 'session_capabilities.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'audio_native.dart';
import 'cadence.dart';
import 'bindings.dart';
import 'certificate_trust.dart';
import 'native_session_resource.dart';
import 'cursor_native.dart';
import 'remote_cursor.dart';
import 'frame_rate.dart';
import 'performance.dart';
import 'performance_native.dart';
import 'graphics/session.dart';
import 'graphics/frame.dart';
import 'keymap.dart';
import 'session_settings.dart';
import 'session_lifecycle_native.dart';
import 'usb_recovery.dart';
import 'session_surface.dart';
import 'display_rate.dart';
import 'stream_size.dart';
import 'agent/trace.dart';
import 'video_bitrate.dart';
import 'video_transport.dart';

/// Owns one connection. The native side runs the protocol on its own thread and
/// publishes frames; this polls, so nothing calls back across the FFI boundary.
class RdpSessionController extends SessionSurface {
  RdpSessionController({RdpBindings? bindings})
    : _bindings = bindings ?? RdpBindings.instance {
    if (bindings == null) {
      _nativeCursor = NativeCursor(_bindings.library, _cursor);
      _nativePerformance = NativePerformance(_bindings.library, performance);
      _nativeAudio = NativeAudio(_bindings.library);
      _nativeLifecycle = NativeSessionLifecycle(_bindings.library);
    }
    // Android's plugin pushes a wake on every frame and every state change, so
    // the steady-state poll becomes a slow watchdog and a disconnect shows at
    // once. Other platforms never invoke this channel and keep polling.
    if (Platform.isAndroid && !_wakeHandlerInstalled) {
      _wakeHandlerInstalled = true;
      _wakeChannel.setMethodCallHandler(_dispatchWake);
    }
  }

  // Android routes each wake by its session, so several controllers can be
  // live at once (desktop tabs) and disposing one does not deafen the rest.
  static bool _wakeHandlerInstalled = false;
  static final _wakeTargets = <int, RdpSessionController>{};

  static Future<void> _dispatchWake(MethodCall call) async {
    final session = call.arguments;
    if (session is! int) return;
    final target = _wakeTargets[session];
    if (target == null || target._disposed) return;
    final live = target._session;
    if (live == null) return;
    switch (call.method) {
      case 'wake':
        target._wakeDriven = true;
        await target._tick();
      case 'pictureLost':
        target._pictureLost(live);
    }
  }

  /// The platform dropped this session's picture on its own (Android: the
  /// Activity holding its view went away while the session lived on). Forget
  /// it and ask again on the next tick, as for the first frame.
  void _pictureLost(Pointer<RdpSession> session) {
    if (_session != session) return;
    _direct = false;
    _textureId = null;
    _videoRect = null;
    _videoSource = null;
    _videoPixelRatio = null;
    _lastSerial = 0;
    notifyListeners();
    unawaited(_tick());
  }

  final RdpBindings _bindings;
  final performance = SessionPerformance();
  NativePerformance? _nativePerformance;
  NativeAudio? _nativeAudio;
  NativeSessionLifecycle? _nativeLifecycle;
  final _cursor = RemoteCursor();
  NativeCursor? _nativeCursor;
  @override
  RemoteCursor? get cursor => _nativeCursor == null ? null : _cursor;

  @visibleForTesting
  RemoteCursor get debugCursor => _cursor;
  late final _channel = _bindings.sessionChannel;
  late final videoTransport = VideoTransportControl(_sendSessionMessage)
    ..addListener(_videoBitrateChanged);
  late final videoBitrate = VideoBitrateControl(_sendSessionMessage)
    ..addListener(_videoBitrateChanged);
  late final streamSize = StreamSizeControl(_sendSessionMessage)
    ..addListener(_videoBitrateChanged);
  late final frameRate = DisplayRateControl(_sendSessionMessage)
    ..addListener(_videoBitrateChanged);
  void _videoBitrateChanged() {
    if (!_disposed) notifyListeners();
  }

  bool _sendSessionMessage(Map<String, Object?> message) {
    final session = _session;
    if (session == null || _state != RdpState.connected) return false;
    final text = jsonEncode(message).toNativeUtf8();
    try {
      return _channel.rdp_session_app_request(session.cast(), text.cast()) != 0;
    } finally {
      calloc.free(text);
    }
  }

  void _pollSessionMessages(Pointer<RdpSession> session) {
    for (var i = 0; i < 64; ++i) {
      final size = _channel.rdp_session_app_message_size(session.cast());
      if (size <= 0 || size > 8 * 1024 * 1024) return;
      final buffer = calloc<Uint8>(size + 1);
      try {
        final length = _channel.rdp_session_pop_app_message(
          session.cast(),
          buffer.cast(),
          size + 1,
        );
        if (length <= 0) return;
        final message = jsonDecode(utf8.decode(buffer.asTypedList(length)));
        if (message is Map) {
          final channels = message['channels'];
          if (channels is Map && channels['clipboardSync'] is bool) {
            clipboardAvailable = channels['clipboardSync'] as bool;
          }
          videoBitrate.receive(message);
          videoTransport.receive(message);
          streamSize.receive(message);
          frameRate.receive(message);
          _receiveScene(message);
        }
      } on FormatException {
        // An optional extension cannot break ordinary desktop presentation.
      } finally {
        calloc.free(buffer);
      }
    }
  }

  /// The Host's scene transactions for the desktop: each new desktop surface
  /// (a relayout, a stream-size change) is announced with the keyframe that
  /// made it, so the Agent can pair the size with the picture. The desktop
  /// draws its picture at the picture's own size, so nothing waits here.
  int sceneReceived = 0;
  Map<String, Object?>? lastScene;
  Map<String, Object?> get sceneStatus => {
    'received': sceneReceived,
    ...?lastScene,
  };
  void _receiveScene(Map<dynamic, dynamic> message) {
    final scene = message['scene'];
    if (scene is! Map) return;
    sceneReceived++;
    final desktop = scene['desktop'];
    lastScene = {
      'lastRevision': scene['revision'],
      if (desktop is Map) ...{
        'width': desktop['width'],
        'height': desktop['height'],
      },
      'frames': scene['frames'],
    };
    AgentTrace.log('scene.desktop', {
      'revision': scene['revision'],
      if (desktop is Map) ...{
        'width': desktop['width'],
        'height': desktop['height'],
      },
      'frames': scene['frames'],
    });
    notifyListeners();
  }

  Pointer<RdpSession>? _session;
  NativeSessionResource? _sessionOwner;
  Timer? _poll;
  Timer? _clipboardPoll;
  final _clipboardMirror = ClipboardMirror();

  // Scratch cells reused every poll so a 60 Hz loop allocates nothing.
  final _dataOut = calloc<Pointer<Uint8>>();
  final _wOut = calloc<Int32>();
  final _hOut = calloc<Int32>();
  final _strideOut = calloc<Int32>();
  final _serialOut = calloc<Uint64>();

  static const _textureChannel = MethodChannel('remote_surface/texture');
  static const _wakeChannel = MethodChannel('remote_surface/wake');
  // True once a native wake has arrived: the steady poll then slows to a
  // watchdog because state changes and frames drive updates through the channel.
  bool _wakeDriven = false;

  int? _textureId;
  // Native presentation below Flutter; the picture widget clears a video hole.
  bool _direct = false;
  ui.Rect? _videoRect;
  ui.Rect? _videoSource;
  double? _videoPixelRatio;
  // Set once the platform reports no texture plugin; then frames are decoded in
  // Dart instead. Supported platforms normally use their native texture plugin.
  bool _textureUnavailable = false;
  ui.Image? _image;
  bool _decoding = false;
  Future<int?>? _creatingTexture;
  bool _disposed = false;
  FlutterGraphicsSession? _graphics;
  bool _graphicsPresented = false;
  int _connectionGeneration = 0;
  int _width = 0;
  int _height = 0;
  // What was last asked for, which is not what is on screen until the server
  // answers with a DesktopResize. Kept so a repeated request is dropped rather
  // than flooding the channel while a device is being rotated.
  ui.Size? _requestedSize;
  int _requestedScale = 100;
  Timer? _displayTimer;
  int _lastSerial = 0;
  RdpState _state = RdpState.idle;
  String _error = '';
  int _fps = 0;
  bool _clipboardSync = true;
  final _capabilityState = SessionCapabilities();

  /// One effective capability snapshot for the page, settings and agent API.
  HostCapabilities get capabilities => _capabilityState.resolve(
    connected: _state == RdpState.connected && _session != null,
    displayControl: _lastCanResize,
    videoBitrateControl: videoBitrate.supported,
    streamSizeControl: streamSize.supported,
  );

  /// Configure discovery metadata before opening this Host connection.
  void configureCapabilities(HostCapabilities advertised) {
    _capabilityState.configure(advertised);
    AgentTrace.log('session.capabilities.advertised', capabilityStatus);
  }

  SessionClipboardAvailability get clipboardAvailability =>
      _capabilityState.clipboardAvailability(
        connected: _state == RdpState.connected && _session != null,
      );

  Map<String, Object?> get capabilityStatus => {
    'generation': _connectionGeneration,
    'advertised': _capabilityState.advertised.toJson(),
    'negotiatedClipboard': _capabilityState.negotiatedClipboard,
    'clipboardState': clipboardAvailability.name,
    'effective': capabilities.toJson(),
  };

  bool? get clipboardAvailable => _capabilityState.clipboardAvailable;
  set clipboardAvailable(bool? value) {
    if (value == _capabilityState.negotiatedClipboard) return;
    _capabilityState.negotiatedClipboard = value;
    AgentTrace.log('session.capabilities.negotiated', capabilityStatus);
    final session = _session;
    if (session != null) {
      _bindings.setClipboardEnabled(
        session,
        _clipboardSync && clipboardAvailable != false ? 1 : 0,
      );
    }
    _clipboardMirror.reset();
    if (!_disposed) notifyListeners();
  }

  Map<String, Object?> get clipboardStatus => {
    'enabled': _clipboardSync,
    'available': clipboardAvailable,
    ..._clipboardMirror.status,
  };
  bool _lastCanResize = false;
  bool _lastCanTouch = false;
  final _frameRate = FrameRateCounter();
  final _clock = Stopwatch()..start();

  /// Non-null once the platform texture is registered; feed it to a [Texture].
  @override
  int? get textureId => _textureId;

  @override
  bool get directVideo => _direct;

  /// On-demand readback of the immutable frame submitted to macOS's native
  /// display layer. It does not capture the user's screen or Flutter overlays.
  Future<Map<String, dynamic>?> nativeFrame() async {
    final session = _session;
    if (!_direct || !Platform.isMacOS || session == null) return null;
    return _textureChannel.invokeMapMethod<String, dynamic>(
      'directFrame',
      session.address,
    );
  }

  ui.Rect? get videoDest => _videoRect;
  ui.Rect? get videoSource => _videoSource;

  @override
  void invalidateVideoRect() {
    _videoRect = null;
    _videoSource = null;
    _videoPixelRatio = null;
  }

  @override
  void reportVideoRect(ui.Rect? rect, {ui.Rect? source, double? pixelRatio}) {
    final session = _session;
    if (!_direct || session == null) return;
    final src = rect == null
        ? null
        : (source ?? const ui.Rect.fromLTWH(0, 0, 1, 1));
    if (rect == _videoRect &&
        src == _videoSource &&
        pixelRatio == _videoPixelRatio) {
      return;
    }
    _videoRect = rect;
    _videoSource = src;
    _videoPixelRatio = pixelRatio;
    unawaited(
      _textureChannel.invokeMethod<void>('setDirectRect', {
        'session': session.address,
        'x': rect?.left ?? 0.0,
        'y': rect?.top ?? 0.0,
        'width': rect?.width ?? 0.0,
        'height': rect?.height ?? 0.0,
        'srcX': src?.left ?? 0.0,
        'srcY': src?.top ?? 0.0,
        'srcW': src?.width ?? 1.0,
        'srcH': src?.height ?? 1.0,
        'pixelRatio': pixelRatio ?? 0.0,
      }),
    );
  }

  /// The H.264 decoder this build will use, for display. Reads a static string
  /// out of the bridge, so it is safe to call before connecting.
  static String get videoDecoder =>
      RdpBindings.instance.videoDecoder().toDartString();

  /// The decoder in use: the live session's answer once connected, which on
  /// Linux names the GPU path, otherwise what this build would use.
  /// Whether this build can redirect local USB devices to the Host.
  bool get usbAvailable => _bindings.usbAvailable() != 0;

  /// Whether this build can play the Host's sound.
  bool get audioAvailable => _bindings.audioAvailable() != 0;

  /// Whether this build can share local folders with the Host.
  bool get drivesAvailable => _bindings.drivesAvailable() != 0;

  String get decoder {
    final session = _session;
    if (session == null) return videoDecoder;
    final name = _bindings.sessionVideoDecoder(session).toDartString();
    return _direct && Platform.isMacOS
        ? name.replaceAll('Flutter GPU', 'Core Animation')
        : name;
  }

  /// Whether the server opened the Display Control channel. The client always
  /// offers it, so a false here is the server's answer, not a missing feature:
  /// KRDP does not implement it and mirrors its own monitor size instead.
  bool get canResize {
    final session = _session;
    return session != null && _bindings.canResize(session) != 0;
  }

  /// Whether the server opened the MS-RDPEI multi-touch input channel.
  @override
  bool get canTouch {
    final session = _session;
    return session != null &&
        _state == RdpState.connected &&
        _bindings.canTouch(session);
  }

  /// Whether the two clipboards are mirrored while connected. Off, text only
  /// crosses when [paste] is used, which is what someone who copies passwords
  /// locally wants.
  bool get clipboardSync => _clipboardSync;
  set clipboardSync(bool value) {
    if (value == _clipboardSync) return;
    _clipboardSync = value;
    final session = _session;
    if (session != null) {
      _bindings.setClipboardEnabled(
        session,
        value && clipboardAvailable != false ? 1 : 0,
      );
    }
    _clipboardMirror.reset();
    notifyListeners();
  }

  /// Immediate or paced presentation, see [PresentationMode]. Only the Linux
  /// direct presenter paces; elsewhere the value is kept for when it does.
  PresentationMode get presentationMode => _presentationMode;
  set presentationMode(PresentationMode value) {
    if (value == _presentationMode) return;
    _presentationMode = value;
    _sendPresentationMode();
  }

  /// Turns the Android desktop presenter's measured ledger on or off. See
  /// `videoProbe` in docs/agent.md. Null when there is no native session
  /// or no such presenter on this platform.
  Future<Map<String, Object?>?> setVideoProbe(bool enabled) async {
    final session = _session;
    if (!Platform.isAndroid || session == null) return null;
    await _textureChannel.invokeMethod<void>('setVideoProbe', {
      'session': session.address,
      'enabled': enabled,
    });
    return {'videoProbe': enabled};
  }

  PresentationMode _presentationMode = PresentationMode.lowLatency;
  void _sendPresentationMode() {
    final session = _session;
    if (!(Platform.isLinux || Platform.isAndroid) ||
        !_direct ||
        session == null) {
      return;
    }
    unawaited(
      _textureChannel.invokeMethod<void>('setPresentationMode', {
        'session': session.address,
        'mode': _presentationMode.name,
      }),
    );
  }

  /// Set when there is no platform texture and frames are decoded in Dart.
  @override
  ui.Image? get image => _image;
  @override
  GraphicsFrame? get graphicsFrame => _graphics?.frame(0);
  Map<String, Object?>? get graphicsStatistics => _graphics?.statistics;
  Map<String, Object?>? get inputStatistics => _nativeCursor?.inputStatus;
  Map<String, Object?>? get audioStatistics =>
      _nativeAudio?.read(_session?.cast());
  Map<String, Object?>? get lifecycleStatistics =>
      _nativeLifecycle?.read(_session?.cast());
  RdpState get state => _state;
  String get error => _error;

  /// What the native session decided about the Host's certificate on the
  /// current attempt; null until it has presented one.
  CertificateCheck? get certificate => _certificate;
  CertificateCheck? _certificate;
  String? _certificatePin;
  CertificateBindings get _certificates => _bindings.certificates;
  int get fps => _fps;
  // dart:ffi also exports Size, so qualify it.
  @override
  ui.Size? get remoteSize =>
      _width == 0 ? null : ui.Size(_width.toDouble(), _height.toDouble());

  Future<void> connect({
    required String host,
    required int port,
    required String username,
    required String password,
    String domain = '',
    int width = 1920,
    int height = 1080,
    int desktopScale = 100,
    String usbDevices = '',
    bool audioPlayback = true,
    String drives = '',
    int videoBitrateKbps = 0,
    VideoTransportMode videoTransport = VideoTransportMode.tcp,
    StreamSize streamSize = StreamSize.dynamic,
    bool takeOver = false,
    String? certificatePin,
    bool? preferDirect,
    bool? enableFlutterGpu,
    bool? preferNativeYuv,
    bool? latencyTrace,
  }) async {
    await disconnect();
    if (_disposed) return;
    _certificate = null;
    _certificatePin = certificatePin;
    videoBitrate.reset(videoBitrateKbps);
    this.videoTransport.reset(videoTransport);
    this.streamSize.reset(streamSize);
    final generation = ++_connectionGeneration;
    await prepareSessionPlatform();
    if (_disposed || generation != _connectionGeneration) return;
    // Full desktops default to system presentation; RemoteApp keeps its shared
    // Flutter compositor. The overrides preserve both GPU and legacy comparisons.
    // Only one consumer may enable the stream, before FreeRDP connects.
    final useDirect =
        preferDirect ??
        (Platform.isMacOS &&
            Platform.environment['REMOTE_SURFACE_DIRECT'] != '0' &&
            enableFlutterGpu != true &&
            Platform.environment['REMOTE_SURFACE_FLUTTER_GPU'] == null);
    var graphics = useDirect
        ? null
        : await FlutterGraphicsSession.prepare(
            enableFlutterGpu: enableFlutterGpu,
          );
    if (_disposed || generation != _connectionGeneration) {
      await graphics?.close();
      return;
    }

    // Android exposes no HOME; without one WinPR's GetKnownPath returns null and
    // context creation fails. systemTemp is the app's own cache directory there.
    final home = Directory.systemTemp.path.toNativeUtf8();
    _bindings.setHomeDirectory(home);
    calloc.free(home);

    final session = _bindings.create();
    if (session == nullptr) {
      await graphics?.close();
      _error = 'could not allocate a session';
      _state = RdpState.error;
      notifyListeners();
      return;
    }
    // The fingerprint saved for this Host, or none on its first connection.
    // A pin the handle refuses must not turn into "trust anything".
    if (!_certificates.pin(session, certificatePin)) {
      _bindings.destroy(session);
      await graphics?.close();
      _error = 'The saved certificate fingerprint is not a SHA-256 fingerprint';
      _state = RdpState.error;
      notifyListeners();
      return;
    }
    _bindings.setClipboardEnabled(
      session,
      _clipboardSync && clipboardAvailable != false ? 1 : 0,
    );
    final owner = _bindings.adoptSession(session);
    var preparedDirect = false;
    try {
      if (useDirect) {
        try {
          final hasOptions =
              preferNativeYuv != null ||
              latencyTrace != null ||
              RdpBindings.configuredLibraryPath != null;
          preparedDirect =
              await _textureChannel.invokeMethod<bool>(
                'prepareDirect',
                hasOptions
                    ? <String, Object?>{
                        'session': session.address,
                        'preferNativeYuv': ?preferNativeYuv,
                        'latencyTrace': ?latencyTrace,
                        if (RdpBindings.configuredLibraryPath != null)
                          'libraryPath': RdpBindings.configuredLibraryPath,
                      }
                    : session.address,
              ) ??
              false;
        } on MissingPluginException {
          preparedDirect = false;
        } on PlatformException {
          preparedDirect = false;
        }
        if (!preparedDirect) {
          graphics = await FlutterGraphicsSession.prepare(
            enableFlutterGpu: enableFlutterGpu,
          );
        }
      }
      await graphics?.attach(_bindings.library, session.address);
    } catch (failure) {
      await graphics?.close();
      if (preparedDirect) {
        await _textureChannel.invokeMethod<void>(
          'disposeDirect',
          session.address,
        );
      }
      owner.release();
      if (!_disposed) {
        _error = 'Cannot initialize graphics: $failure';
        _state = RdpState.error;
        notifyListeners();
      }
      return;
    }
    if (_disposed || generation != _connectionGeneration) {
      await graphics?.close();
      if (preparedDirect) {
        await _textureChannel.invokeMethod<void>(
          'disposeDirect',
          session.address,
        );
      }
      owner.release();
      return;
    }
    _session = session;
    _wakeTargets[session.address] = this;
    _sessionOwner = owner;
    _direct = preparedDirect;
    _graphics = graphics;
    if (graphics != null) {
      graphics.onFrame = (window, image) {
        if (_disposed || _session != session || window != 0) return;
        _width = image.width;
        _height = image.height;
        if (!_graphicsPresented) {
          _graphicsPresented = true;
          _schedulePolling(_steadyInterval);
        }
        notifyListeners();
      };
      graphics.onError = (failure) {
        if (_disposed || _session != session) return;
        _error = 'Cannot render the desktop: $failure';
        _state = RdpState.error;
        _poll?.cancel();
        notifyListeners();
      };
    }

    final opts = calloc<RdpConnectOptions>();
    opts.ref
      ..host = host.toNativeUtf8()
      ..port = port
      ..username = username.toNativeUtf8()
      ..password = password.toNativeUtf8()
      ..domain = domain.toNativeUtf8()
      ..width = width
      ..height = height
      ..enableH264 = 1
      ..usbDevices = usbDevices.isEmpty ? nullptr : usbDevices.toNativeUtf8()
      ..audioPlayback = audioPlayback ? 1 : 0
      ..takeOver = takeOver ? 1 : 0
      ..drives = drives.isEmpty ? nullptr : drives.toNativeUtf8();
    // The devices leave this machine now; the note makes sure they come back
    // even if this process does not live to see the session end.
    _redirectedUsb = usbDevices;
    if (usbDevices.isNotEmpty) await UsbRecovery.mark(usbDevices);

    _nativeCursor?.attach(session.cast());
    _bindings.setDisplay(session, width, height, desktopScale);
    final rc = _bindings.connect(session, opts);

    calloc.free(opts.ref.host);
    calloc.free(opts.ref.username);
    calloc.free(opts.ref.password);
    calloc.free(opts.ref.domain);
    if (opts.ref.usbDevices != nullptr) calloc.free(opts.ref.usbDevices);
    if (opts.ref.drives != nullptr) calloc.free(opts.ref.drives);
    calloc.free(opts);

    if (rc != 0) {
      _error = 'connect returned $rc';
      _state = RdpState.error;
      notifyListeners();
      return;
    }

    _requestedSize = ui.Size(width.toDouble(), height.toDouble());
    _requestedScale = desktopScale;
    _state = RdpState.connecting;
    notifyListeners();
    _schedulePolling(const Duration(milliseconds: 16));
    // Clipboard changes are human-paced; polling it at frame rate would be waste.
    _clipboardPoll = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => _syncClipboard(),
    );
  }

  // Steady-state cadence. On the wake-driven path a frame or state change pushes
  // a tick, so this is only a watchdog; elsewhere it is the update rate.
  Duration get _steadyInterval => _wakeDriven
      ? const Duration(seconds: 1)
      : const Duration(milliseconds: 100);

  void _schedulePolling(Duration interval) {
    _poll?.cancel();
    _poll = Timer.periodic(interval, (_) => _tick());
  }

  Future<void> _tick() async {
    final session = _session;
    if (session == null) return;
    _nativeAudio?.traceCodec(session.cast());

    final native = RdpState.values[_bindings.state(session)];
    // Read before the state is announced, so a page told the attempt failed
    // already knows whether the certificate is why.
    if (_certificate == null) {
      final check = _certificates.read(session, pinned: _certificatePin);
      if (check != null) {
        _certificate = check;
        notifyListeners();
      }
    }
    if (native != _state) {
      _state = native;
      if (native == RdpState.error) {
        _error = _bindings.lastError(session).toDartString();
      }
      notifyListeners();
    }
    if (native != RdpState.connected) {
      _nativePerformance?.reset();
      return;
    }
    _nativeCursor?.poll();
    _pollSessionMessages(session);

    final resizeSupported = canResize;
    if (resizeSupported != _lastCanResize) {
      _lastCanResize = resizeSupported;
      notifyListeners();
    }
    final touchSupported = canTouch;
    if (touchSupported != _lastCanTouch) {
      _lastCanTouch = touchSupported;
      notifyListeners();
    }

    // Only the geometry and the frame counter are read here. The pixels are
    // consumed by the platform texture natively; on the Linux zero-copy path
    // they never exist in CPU memory at all.
    if (_bindings.frameInfo(session, _wOut, _hOut, _serialOut) != 0) {
      _nativePerformance?.poll(session.cast(), () => {});
      return;
    }
    final serial = _serialOut.value;
    // A new serial is a new picture, whichever way it reached the screen: the
    // zero-copy path never calls back, so this is the one place both paths
    // pass through. The tick that reads it is pushed by the frame itself.
    if (serial != _cadenceSerial) {
      final since = _cadenceSerial < 0 ? 1 : serial - _cadenceSerial;
      _cadenceSerial = serial;
      cadence.present(_cadenceNow, pictures: since < 1 ? 1 : since);
    }
    final w = _wOut.value, h = _hOut.value;
    _nativePerformance?.poll(session.cast(), () => {0: serial});

    final fps = _frameRate.sample(serial, _clock.elapsed);
    if (fps != _fps) {
      _fps = fps;
      notifyListeners();
    }
    if (serial == _lastSerial) return;
    // The fallback may still be decoding the previous image. Only acknowledge
    // its serial when a decode starts, so its final pending frame is not lost.
    if (!_textureUnavailable) _lastSerial = serial;

    if (w != _width || h != _height) {
      _width = w;
      _height = h;
      notifyListeners();
    }

    if (_direct) {
      if (!_graphicsPresented) {
        _graphicsPresented = true;
        _schedulePolling(_steadyInterval);
      }
      return;
    }
    if (_graphics?.active == true) return;
    if (!_textureUnavailable &&
        !_direct &&
        _textureId == null &&
        _creatingTexture == null &&
        w > 0) {
      // Direct presentation first: the runner answers true only on Wayland
      // with GPU frames, otherwise the texture path is used as before.
      final request = _createPicture(session);
      _creatingTexture = request;
      try {
        final id = await request;
        if (_disposed || _session != session) return;
        if (_direct) {
          _schedulePolling(_steadyInterval);
          notifyListeners();
          return;
        }
        _textureId = id;
        _textureUnavailable = id == null;
        if (id != null) {
          // Native textures retain their own frame-rate poll. Dart only needs
          // status, geometry and FPS; input is forwarded immediately via FFI.
          _schedulePolling(_steadyInterval);
        }
        notifyListeners();
      } on MissingPluginException {
        if (_disposed || _session != session) return;
        _textureUnavailable = true;
      } on PlatformException {
        if (_disposed || _session != session) return;
        _textureUnavailable = true;
      } finally {
        if (_creatingTexture == request) _creatingTexture = null;
      }
    }
    if (_textureUnavailable) await _decodeFrame(session);
  }

  Future<int?> _createPicture(Pointer<RdpSession> session) async {
    // Linux answers true on Wayland with GPU frames; Android answers true unless
    // the Activity was launched with the external texture for comparison. Both
    // then present without a Flutter frame and Flutter clears the picture's
    // rectangle instead.
    if (Platform.isLinux || Platform.isAndroid) {
      bool direct = false;
      try {
        direct =
            await _textureChannel.invokeMethod<bool>(
              'createDirect',
              session.address,
            ) ??
            false;
      } on MissingPluginException {
        direct = false;
      } on PlatformException {
        direct = false;
      }
      if (_disposed || _session != session) return null;
      if (direct) {
        _direct = true;
        _sendPresentationMode();
        return null;
      }
    }
    return _textureChannel.invokeMethod<int>('createTexture', session.address);
  }

  /// Fallback for platforms without a texture plugin. Costs a copy and a GPU
  /// upload per frame, which is why the texture path exists.
  Future<void> _decodeFrame(Pointer<RdpSession> session) async {
    if (_disposed || _session != session || _decoding) return;
    if (_bindings.lockFrame(
          session,
          _dataOut,
          _wOut,
          _hOut,
          _strideOut,
          _serialOut,
        ) !=
        0) {
      return;
    }
    final w = _wOut.value, h = _hOut.value, stride = _strideOut.value;
    final bytes = Uint8List.fromList(_dataOut.value.asTypedList(stride * h));
    _lastSerial = _serialOut.value;
    _bindings.unlockFrame(session);

    _decoding = true;
    final format = RdpBindings.bgraFrames
        ? ui.PixelFormat.bgra8888
        : ui.PixelFormat.rgba8888;
    ui.decodeImageFromPixels(bytes, w, h, format, (image) {
      if (_disposed || _session != session) {
        image.dispose();
        return;
      }
      _image?.dispose();
      _image = image;
      _decoding = false;
      notifyListeners();
    }, rowBytes: stride);
  }

  /// Mirrors the two clipboards. The remote side is drained once per change; the
  /// local side is only offered when it actually differs, so the two do not
  /// bounce updates off each other.
  Future<void> _syncClipboard() async {
    final session = _session;
    if (session == null) return;
    await _clipboardMirror.poll(
      isCurrent: () =>
          !_disposed &&
          _session == session &&
          _state == RdpState.connected &&
          _clipboardSync &&
          clipboardAvailable != false,
      takeRemote: () {
        final incoming = _bindings.takeRemoteClipboard(session);
        if (incoming == nullptr) return null;
        try {
          return incoming.toDartString();
        } finally {
          calloc.free(incoming);
        }
      },
      takeDrops: () => _bindings.takeClipboardDrops(session),
      readLocal: () async =>
          (await Clipboard.getData(Clipboard.kTextPlain))?.text,
      writeLocal: (text) => Clipboard.setData(ClipboardData(text: text)),
      offer: (text) {
        final value = text.toNativeUtf8();
        try {
          _bindings.offerClipboard(session, value);
        } finally {
          calloc.free(value);
        }
      },
    );
  }

  /// Offers the local clipboard to the server and presses Ctrl+V there. With
  /// sync off this is the only way text crosses; with it on it saves finding a
  /// paste command with a finger.
  Future<void> paste() async {
    final session = _session;
    if (session == null ||
        capabilities.clipboardSync == false ||
        _state != RdpState.connected) {
      return;
    }
    final local = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (_disposed ||
        _session != session ||
        capabilities.clipboardSync == false) {
      return;
    }
    if (local != null && local.isNotEmpty) {
      // Pressing paste after a refused offer would paste the server's old text.
      if (!_clipboardMirror.admitOffer(local)) return;
      _clipboardMirror.didOffer(local);
      final native = local.toNativeUtf8();
      _bindings.offerClipboard(session, native);
      calloc.free(native);
      // The format list travels on its own channel, so the paste key must not
      // overtake it or the server pastes whatever it held before.
      await Future<void>.delayed(const Duration(milliseconds: 120));
      if (_disposed ||
          _session != session ||
          capabilities.clipboardSync == false) {
        return;
      }
    }
    sendScancode(Scancodes.controlLeft, true);
    sendScancode(Scancodes.keyV, true);
    sendScancode(Scancodes.keyV, false);
    sendScancode(Scancodes.controlLeft, false);
  }

  /// Asks the server for a different desktop size over the Display Control
  /// channel. The picture keeps its old size until the server answers, and a
  /// server may answer with something else or not at all.
  void resize(ui.Size size, {int desktopScale = 100}) {
    final session = _session;
    if (session == null || _state != RdpState.connected || !canResize) return;
    final target = clampRemoteSize(size);
    if (target == _requestedSize && desktopScale == _requestedScale) return;
    _requestedSize = target;
    _requestedScale = desktopScale;
    // A window drag can produce dozens of sizes. Reconfigure the compositor
    // once it settles, keeping the last frame visible during negotiation.
    _displayTimer?.cancel();
    _displayTimer = Timer(const Duration(milliseconds: 180), () {
      if (_session != session || !canResize) return;
      _bindings.setDisplay(
        session,
        target.width.round(),
        target.height.round(),
        desktopScale,
      );
    });
  }

  /// How smooth this desktop's pictures were, and how long the picture after
  /// an input took to arrive. The same measurement the published windows keep.
  final cadence = PresentCadence();
  int _cadenceSerial = -1;
  final _cadenceClock = Stopwatch()..start();
  double get _cadenceNow => _cadenceClock.elapsedMicroseconds / 1000;
  void resetCadence() => cadence.reset();

  @override
  void sendPointer(int x, int y, int flags) =>
      _sendPointer(x, y, flags, moveCursor: true);

  @override
  void sendPointerWithoutCursor(int x, int y, int flags) =>
      _sendPointer(x, y, flags, moveCursor: false);

  @override
  void sendTouch({
    required int pointerId,
    required TouchAction action,
    required int x,
    required int y,
  }) {
    cadence.input(_cadenceNow);
    final session = _session;
    if (session != null) {
      _bindings.sendTouch(session, pointerId, action, x, y);
    }
  }

  void _sendPointer(int x, int y, int flags, {required bool moveCursor}) {
    cadence.input(_cadenceNow);
    if (moveCursor) _cursor.move(ui.Offset(x.toDouble(), y.toDouble()));
    final session = _session;
    if (session != null) _bindings.sendPointer(session, x, y, flags);
  }

  @override
  void sendScancode(int scancode, bool down) {
    final session = _session;
    if (session != null) {
      _bindings.sendScancode(session, scancode, down ? 1 : 0);
    }
  }

  /// Sends a character rather than a key position. This is what an IME produces,
  /// and the only way text from a phone keyboard survives a layout mismatch
  /// between the device and the server.
  @override
  void sendUnicode(int codeUnit, bool down) {
    final session = _session;
    if (session != null) {
      _bindings.sendUnicode(session, codeUnit, down ? 1 : 0);
    }
  }

  /// The device list the current connection redirected, settled on disconnect.
  String _redirectedUsb = '';

  Future<void> disconnect() async {
    _nativePerformance?.reset();
    _nativeCursor?.reset();
    videoBitrate.reset();
    videoTransport.reset();
    streamSize.reset();
    _displayTimer?.cancel();
    _displayTimer = null;
    ++_connectionGeneration;
    _capabilityState.resetNegotiation();
    final redirected = _redirectedUsb;
    _redirectedUsb = '';
    _poll?.cancel();
    _poll = null;
    _clipboardMirror.reset();
    _clipboardPoll?.cancel();
    _clipboardPoll = null;
    final session = _session;
    _session = null;
    if (session != null && _wakeTargets[session.address] == this) {
      _wakeTargets.remove(session.address);
    }
    final owner = _sessionOwner;
    _sessionOwner = null;
    final graphics = _graphics;
    _graphics = null;
    _graphicsPresented = false;
    await graphics?.close();
    final id = _textureId;
    final creating = _creatingTexture;
    final direct = _direct;
    _creatingTexture = null;
    _textureId = null;
    _textureUnavailable = false;
    _direct = false;
    _videoRect = null;
    _videoSource = null;
    _videoPixelRatio = null;
    _decoding = false;
    _image?.dispose();
    _image = null;
    _width = 0;
    _height = 0;
    _requestedSize = null;
    _lastCanResize = false;
    _lastCanTouch = false;
    _lastSerial = 0;
    _frameRate.reset();
    _fps = 0;
    _state = RdpState.idle;
    AgentTrace.log('session.capabilities.reset', capabilityStatus);
    if (session != null) {
      var textureId = id;
      if (creating != null) {
        try {
          textureId ??= await creating;
        } on PlatformException {
          // A failed registration has no texture to release.
        } on MissingPluginException {
          // The Dart image fallback has no native texture.
        }
      }
      if (textureId != null) {
        // The raster thread must stop reading the session before its native memory is freed.
        await _textureChannel.invokeMethod<void>('disposeTexture', textureId);
      }
      if (direct) {
        await _textureChannel.invokeMethod<void>(
          'disposeDirect',
          session.address,
        );
      }
      owner!.release();
    }
    // Destroying the session let FreeRDP hand the devices back; settling the
    // note re-attaches anything it missed and clears the safety net.
    if (redirected.isNotEmpty) await UsbRecovery.settle(redirected);
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _nativeCursor?.dispose();
    _nativeCursor = null;
    _cursor.dispose();
    videoBitrate.dispose();
    videoTransport.dispose();
    streamSize.dispose();
    _nativePerformance?.dispose();
    _nativePerformance = null;
    _nativeAudio?.dispose();
    _nativeAudio = null;
    _nativeLifecycle?.dispose();
    _nativeLifecycle = null;
    performance.dispose();
    _disposed = true;
    unawaited(disconnect());
    calloc
      ..free(_dataOut)
      ..free(_wOut)
      ..free(_hOut)
      ..free(_strideOut)
      ..free(_serialOut);
    super.dispose();
  }
}
