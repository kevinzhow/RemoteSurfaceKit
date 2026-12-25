// Legacy bridge bindings. New display and graphics APIs use generated bindings
// so additions cannot silently disagree with the native ABI.
import 'dart:ffi';
import 'dart:io';

import 'clipboard_bindings.g.dart' as clipboard;
import 'clipboard_mirror.dart' show ClipboardDrops;
import 'certificate_trust.dart';
import 'display_bindings.g.dart' as display;
import 'native_session_resource.dart';
import 'remote_apps/bindings.g.dart' as channel;

import 'package:ffi/ffi.dart';

final class RdpSession extends Opaque {}

final class RdpConnectOptions extends Struct {
  external Pointer<Utf8> host;
  @Int32()
  external int port;
  external Pointer<Utf8> username;
  external Pointer<Utf8> password;
  external Pointer<Utf8> domain;
  @Int32()
  external int width;
  @Int32()
  external int height;

  /// 1 accepts any certificate without comparing it with a pin. Only native
  /// test fixtures set it; the client pins through `CertificateBindings`.
  @Int32()
  external int acceptAnyCertificate;
  @Int32()
  external int enableH264;

  /// USB redirection: nullptr/"" off, "auto", or "vid:pid#vid:pid".
  external Pointer<Utf8> usbDevices;

  /// 1 plays the Host's sound through this machine's default output.
  @Int32()
  external int audioPlayback;

  /// Shared folders, one `name=path` per line; nullptr/"" shares nothing.
  external Pointer<Utf8> drives;

  /// 1 takes a session over from the client that holds it, once signed in.
  @Int32()
  external int takeOver;
}

/// Mirrors enum RdpState in rdp_bridge.h.
enum RdpState { idle, connecting, connected, error, closed }

enum TouchAction {
  down(0),
  up(1),
  move(2),
  cancel(3);

  const TouchAction(this.wireValue);
  final int wireValue;
}

class RdpTouchBindings {
  factory RdpTouchBindings(DynamicLibrary lib) =>
      RdpTouchBindings.fromFunctions(
        canTouch: _lookupOptional(
          lib,
          'rdp_session_can_touch',
          (symbol) => lib.lookupFunction<
            Int32 Function(Pointer<RdpSession>),
            int Function(Pointer<RdpSession>)
          >(symbol),
        ),
        sendTouch: _lookupOptional(
          lib,
          'rdp_session_send_touch',
          (symbol) => lib.lookupFunction<
            Void Function(Pointer<RdpSession>, Int32, Int32, Int32, Int32),
            void Function(Pointer<RdpSession>, int, int, int, int)
          >(symbol),
        ),
      );

  RdpTouchBindings.fromFunctions({
    int Function(Pointer<RdpSession>)? canTouch,
    void Function(Pointer<RdpSession>, int, int, int, int)? sendTouch,
  }) : _canTouch = canTouch != null && sendTouch != null ? canTouch : null,
       _sendTouch = canTouch != null && sendTouch != null ? sendTouch : null;

  final int Function(Pointer<RdpSession>)? _canTouch;
  final void Function(Pointer<RdpSession>, int, int, int, int)? _sendTouch;

  bool canTouch(Pointer<RdpSession> session) =>
      _canTouch != null && _canTouch(session) != 0;

  void sendTouch(
    Pointer<RdpSession> session,
    int pointerId,
    TouchAction action,
    int x,
    int y,
  ) {
    _sendTouch?.call(session, pointerId, action.wireValue, x, y);
  }

  static F? _lookupOptional<F extends Function>(
    DynamicLibrary lib,
    String symbol,
    F Function(String) resolve,
  ) {
    if (!lib.providesSymbol(symbol)) return null;
    try {
      return resolve(symbol);
    } on ArgumentError {
      return null;
    }
  }
}

/// Mirrors enum RdpPointerFlags; these are RDP wire values, not FreeRDP internals.
abstract final class PointerFlags {
  static const move = 0x0800;
  static const down = 0x8000;
  static const button1 = 0x1000;
  static const button2 = 0x2000;
  static const button3 = 0x4000;
  static const wheel = 0x0200;
  static const horizontalWheel = 0x0400;
  static const wheelNegative = 0x0100;
}

class RdpBindings {
  NativeSessionResource adoptSession(Pointer<RdpSession> session) {
    try {
      return NativeSessionResource(library, session.cast());
    } catch (_) {
      destroy(session);
      rethrow;
    }
  }

  late final _display = display.DisplayBindings(library);
  late final _clipboard = clipboard.ClipboardBindings(library);

  /// Clipboard items the session dropped since the last call; null when none.
  ClipboardDrops? takeClipboardDrops(Pointer<RdpSession> session) {
    final out = calloc<clipboard.RdpClipboardDropInfo>();
    try {
      if (_clipboard.rdp_session_take_clipboard_drops(session.cast(), out) ==
          0) {
        return null;
      }
      final info = out.ref;
      return ClipboardDrops(
        remote: info.remote_dropped,
        local: info.local_dropped,
        reason: info.last_reason,
        bytes: info.last_bytes,
        limit: info.limit_bytes,
      );
    } finally {
      calloc.free(out);
    }
  }


  /// Pins and reads the Host certificate on a session handle.
  late final certificates = CertificateBindings(library);
  late final sessionChannel = channel.RemoteAppBindings(library);

  int setDisplay(
    Pointer<RdpSession> session,
    int width,
    int height,
    int percent,
  ) => _display.rdp_session_set_display(session.cast(), width, height, percent);

  RdpBindings(DynamicLibrary lib)
    : library = lib,
      _touch = RdpTouchBindings(lib),
      create = lib
          .lookupFunction<
            Pointer<RdpSession> Function(),
            Pointer<RdpSession> Function()
          >('rdp_session_create'),
      setHomeDirectory = lib
          .lookupFunction<
            Void Function(Pointer<Utf8>),
            void Function(Pointer<Utf8>)
          >('rdp_set_home_directory'),
      destroy = lib
          .lookupFunction<
            Void Function(Pointer<RdpSession>),
            void Function(Pointer<RdpSession>)
          >('rdp_session_destroy'),
      connect = lib
          .lookupFunction<
            Int32 Function(Pointer<RdpSession>, Pointer<RdpConnectOptions>),
            int Function(Pointer<RdpSession>, Pointer<RdpConnectOptions>)
          >('rdp_session_connect'),
      disconnect = lib
          .lookupFunction<
            Void Function(Pointer<RdpSession>),
            void Function(Pointer<RdpSession>)
          >('rdp_session_disconnect'),
      state = lib
          .lookupFunction<
            Int32 Function(Pointer<RdpSession>),
            int Function(Pointer<RdpSession>)
          >('rdp_session_state'),
      lastError = lib
          .lookupFunction<
            Pointer<Utf8> Function(Pointer<RdpSession>),
            Pointer<Utf8> Function(Pointer<RdpSession>)
          >('rdp_session_last_error'),
      lockFrame = lib
          .lookupFunction<
            Int32 Function(
              Pointer<RdpSession>,
              Pointer<Pointer<Uint8>>,
              Pointer<Int32>,
              Pointer<Int32>,
              Pointer<Int32>,
              Pointer<Uint64>,
            ),
            int Function(
              Pointer<RdpSession>,
              Pointer<Pointer<Uint8>>,
              Pointer<Int32>,
              Pointer<Int32>,
              Pointer<Int32>,
              Pointer<Uint64>,
            )
          >('rdp_session_lock_frame'),
      unlockFrame = lib
          .lookupFunction<
            Void Function(Pointer<RdpSession>),
            void Function(Pointer<RdpSession>)
          >('rdp_session_unlock_frame'),
      frameInfo = lib
          .lookupFunction<
            Int32 Function(
              Pointer<RdpSession>,
              Pointer<Int32>,
              Pointer<Int32>,
              Pointer<Uint64>,
            ),
            int Function(
              Pointer<RdpSession>,
              Pointer<Int32>,
              Pointer<Int32>,
              Pointer<Uint64>,
            )
          >('rdp_session_frame_info'),
      sessionVideoDecoder = lib
          .lookupFunction<
            Pointer<Utf8> Function(Pointer<RdpSession>),
            Pointer<Utf8> Function(Pointer<RdpSession>)
          >('rdp_session_video_decoder'),
      setClipboardEnabled = lib
          .lookupFunction<
            Void Function(Pointer<RdpSession>, Int32),
            void Function(Pointer<RdpSession>, int)
          >('rdp_session_set_clipboard_enabled'),
      takeRemoteClipboard = lib
          .lookupFunction<
            Pointer<Utf8> Function(Pointer<RdpSession>),
            Pointer<Utf8> Function(Pointer<RdpSession>)
          >('rdp_session_take_remote_clipboard'),
      offerClipboard = lib
          .lookupFunction<
            Void Function(Pointer<RdpSession>, Pointer<Utf8>),
            void Function(Pointer<RdpSession>, Pointer<Utf8>)
          >('rdp_session_offer_clipboard'),
      sendPointer = lib
          .lookupFunction<
            Void Function(Pointer<RdpSession>, Int32, Int32, Uint32),
            void Function(Pointer<RdpSession>, int, int, int)
          >('rdp_session_send_pointer'),
      sendScancode = lib
          .lookupFunction<
            Void Function(Pointer<RdpSession>, Uint32, Int32),
            void Function(Pointer<RdpSession>, int, int)
          >('rdp_session_send_scancode'),
      sendUnicode = lib
          .lookupFunction<
            Void Function(Pointer<RdpSession>, Uint16, Int32),
            void Function(Pointer<RdpSession>, int, int)
          >('rdp_session_send_unicode'),
      resize = lib
          .lookupFunction<
            Int32 Function(Pointer<RdpSession>, Int32, Int32),
            int Function(Pointer<RdpSession>, int, int)
          >('rdp_session_resize'),
      canResize = lib
          .lookupFunction<
            Int32 Function(Pointer<RdpSession>),
            int Function(Pointer<RdpSession>)
          >('rdp_session_can_resize'),
      videoDecoder = lib
          .lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
            'rdp_video_decoder',
          ),
      usbAvailable = lib.lookupFunction<Int32 Function(), int Function()>(
        'rdp_usb_available',
      ),
      audioAvailable = lib.lookupFunction<Int32 Function(), int Function()>(
        'rdp_audio_available',
      ),
      drivesAvailable = lib.lookupFunction<Int32 Function(), int Function()>(
        'rdp_drives_available',
      ),
      usbListDevices = lib
          .lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
            'rdp_usb_list_devices',
          ),
      usbFree = lib
          .lookupFunction<
            Void Function(Pointer<Utf8>),
            void Function(Pointer<Utf8>)
          >('rdp_usb_free'),
      usbReattach = lib
          .lookupFunction<
            Int32 Function(Pointer<Utf8>),
            int Function(Pointer<Utf8>)
          >('rdp_usb_reattach');

  final DynamicLibrary library;
  final RdpTouchBindings _touch;
  final Pointer<RdpSession> Function() create;
  final void Function(Pointer<Utf8>) setHomeDirectory;
  final void Function(Pointer<RdpSession>) destroy;
  final int Function(Pointer<RdpSession>, Pointer<RdpConnectOptions>) connect;
  final void Function(Pointer<RdpSession>) disconnect;
  final int Function(Pointer<RdpSession>) state;
  final Pointer<Utf8> Function(Pointer<RdpSession>) lastError;
  final int Function(
    Pointer<RdpSession>,
    Pointer<Pointer<Uint8>>,
    Pointer<Int32>,
    Pointer<Int32>,
    Pointer<Int32>,
    Pointer<Uint64>,
  )
  lockFrame;
  final void Function(Pointer<RdpSession>) unlockFrame;
  final void Function(Pointer<RdpSession>, int) setClipboardEnabled;
  final Pointer<Utf8> Function(Pointer<RdpSession>) takeRemoteClipboard;
  final void Function(Pointer<RdpSession>, Pointer<Utf8>) offerClipboard;
  final void Function(Pointer<RdpSession>, int, int, int) sendPointer;
  final void Function(Pointer<RdpSession>, int, int) sendScancode;
  final void Function(Pointer<RdpSession>, int, int) sendUnicode;
  final int Function(Pointer<RdpSession>, int, int) resize;
  final int Function(Pointer<RdpSession>) canResize;
  final Pointer<Utf8> Function() videoDecoder;

  /// 1 when the bridge carries the URBDRC channel (USB redirection).
  final int Function() usbAvailable;

  /// 1 when the bridge carries the rdpsnd channel with a playback backend.
  final int Function() audioAvailable;

  /// 1 when the bridge carries the drive redirection device.
  final int Function() drivesAvailable;

  /// Local USB devices as JSON; release with [usbFree].
  final Pointer<Utf8> Function() usbListDevices;
  final void Function(Pointer<Utf8>) usbFree;

  /// Re-attaches kernel drivers for a `vid:pid#...` list; -1 without libusb.
  final int Function(Pointer<Utf8>) usbReattach;

  /// Geometry and serial of the newest frame without touching pixels; the only
  /// way to observe frames on the Linux zero-copy path, which makes no CPU copy.
  final int Function(
    Pointer<RdpSession>,
    Pointer<Int32>,
    Pointer<Int32>,
    Pointer<Uint64>,
  )
  frameInfo;

  /// The decoder a live session actually uses, e.g. "VA-API (renderD129)".
  final Pointer<Utf8> Function(Pointer<RdpSession>) sessionVideoDecoder;

  /// Whether the session's MS-RDPEI multi-touch channel is open.
  bool canTouch(Pointer<RdpSession> session) => _touch.canTouch(session);

  /// Sends one MS-RDPEI touch contact event; no-op on older bridge binaries.
  void sendTouch(
    Pointer<RdpSession> session,
    int pointerId,
    TouchAction action,
    int x,
    int y,
  ) => _touch.sendTouch(session, pointerId, action, x, y);

  static RdpBindings? _instance;
  static String? _configuredLibraryPath;

  /// Overrides how [instance] loads the native bridge library. Call before
  /// first accessing [instance].
  static void configure({DynamicLibrary? library, String? libraryPath}) {
    if (library != null) {
      _instance = RdpBindings(library);
      _configuredLibraryPath = libraryPath;
      return;
    }
    _configuredLibraryPath = libraryPath;
    _instance = null;
  }

  /// Configured native bridge path, or null to use the app bundle default.
  static String? get configuredLibraryPath => _configuredLibraryPath;

  static RdpBindings get instance => _instance ??= RdpBindings(open());

  /// Where an iOS app carries one of the frameworks native/build-ios.sh
  /// packages: `<App>.app/Frameworks/<name>.framework/<name>`.
  static String iosFramework(String name) {
    final app = File(Platform.resolvedExecutable).parent.path;
    return '$app/Frameworks/$name.framework/$name';
  }

  /// Whether published frames are BGRA, which is what CoreVideo and both
  /// Apple texture registries want; every other platform publishes RGBA.
  static bool get bgraFrames => Platform.isMacOS || Platform.isIOS;

  static DynamicLibrary open({String? libraryPath}) {
    final override = libraryPath ?? _configuredLibraryPath;
    if (override != null && override.isNotEmpty) {
      return DynamicLibrary.open(override);
    }
    if (Platform.isWindows) {
      return DynamicLibrary.open(
        '${File(Platform.resolvedExecutable).parent.path}/rdpbridge.dll',
      );
    }
    if (Platform.isAndroid || Platform.isLinux) {
      return DynamicLibrary.open('librdpbridge.so');
    }
    if (Platform.isMacOS) {
      final frameworks = File(Platform.resolvedExecutable).parent.parent.path;
      return DynamicLibrary.open('$frameworks/Frameworks/librdpbridge.dylib');
    }
    if (Platform.isIOS) {
      // The same library as on macOS, wrapped as a framework because an iOS
      // app may carry dynamic code in no other form (native/build-ios.sh).
      return DynamicLibrary.open(iosFramework('rdpbridge'));
    }
    throw UnsupportedError('${Platform.operatingSystem} is not supported');
  }
}
