import 'dart:ui' as ui;

import 'usb_devices.dart';

typedef DesktopDisplay = ({ui.Size pixels, int percent});

/// How the remote desktop size is chosen.
enum ResolutionMode {
  /// Ask for the size of this device's screen, so the picture fills it with no
  /// letterbox. Followed again on rotation, which is why it is the default on a
  /// phone: a fixed landscape desktop wastes most of a portrait screen.
  matchDevice,

  /// One of [kResolutionPresets].
  preset,

  /// Whatever the user typed.
  custom,
}

const minDesktopScale = 100;
const maxDesktopScale = 200;
const desktopScaleStep = 25;

int normalizeDesktopScale(num value) => value.isFinite
    ? ((value.clamp(minDesktopScale, maxDesktopScale) / desktopScaleStep)
              .round() *
          desktopScaleStep)
    : minDesktopScale;

/// Common desktop sizes, widest first. A server may clamp any of them.
const kResolutionPresets = <ui.Size>[
  ui.Size(2560, 1440),
  ui.Size(1920, 1080),
  ui.Size(1600, 900),
  ui.Size(1366, 768),
  ui.Size(1280, 720),
];

/// How one finger drives the remote pointer. A physical mouse ignores this and
/// always maps absolutely, because it already has its own buttons and a wheel.
enum PointerMode {
  /// The finger is the cursor: a tap clicks where it landed. Familiar, and exact
  /// on a tablet, but a fingertip covers far more than a menu item on a phone.
  touch,

  /// The finger is a trackpad: dragging moves the cursor from where it already
  /// is, so the target stays visible and small controls are reachable.
  trackpad,

  /// Direct touchscreen input: sends absolute touch presses immediately without
  /// gesture emulation or a local mouse cursor.
  directTouch,
}

/// When a decoded frame is handed to the display.
enum PresentationMode {
  /// Every frame goes to the compositor the moment it is decoded. Lowest
  /// delay, but frames that arrive just past the compositor's cut-off wait a
  /// whole refresh, so motion can stutter on a jittery link.
  lowLatency,

  /// Frames are held for a short, measured allowance and released on the
  /// display's own beat, so each one lands before the cut-off and motion stays
  /// even. Costs up to one refresh of delay; for video and games.
  smooth,
}

/// How large the Host codes the desktop's video.
enum StreamSize {
  /// The Host shrinks the picture to its cap (about 1080p) before encoding:
  /// a stream every phone decodes, at a bandwidth every link carries.
  dynamic,

  /// The Host codes every pixel of the desktop as it is: a 2x display's full
  /// picture, at the decoder and bandwidth cost that implies.
  original,
}

/// The remote size and input behaviour of one session. Held by the connect form,
/// then by the session, which can change parts of it while connected.
class SessionSettings {
  /// Retina changes sampling density; scale changes the logical UI size.
  /// Multiplying RDP DPI by both keeps Retina from magnifying the desktop.
  DesktopDisplay resolveDisplay(ui.Size viewport, double devicePixelRatio) {
    final logical = switch (resolutionMode) {
      ResolutionMode.matchDevice => viewport,
      ResolutionMode.preset => preset,
      ResolutionMode.custom => custom,
    };
    final uiScale = normalizeDesktopScale(scalePercent) / 100;
    var density = retina && devicePixelRatio.isFinite && devicePixelRatio > 0
        ? devicePixelRatio.clamp(1.0, 5.0)
        : 1.0;
    density = density.clamp(0.0, 5 / uiScale);
    if (logical.longestSide > 0) {
      density = density.clamp(0.0, 3840 / logical.longestSide);
    }
    final percent = (density * uiScale * 100).floor().clamp(100, 500);
    // Quantize pixels with the same integer DPI sent over RDP. Budgeting the
    // sampling density, instead of UI scale, preserves the user's layout.
    final pixelDensity = percent / (uiScale * 100);
    return (
      pixels: clampRemoteSize(
        ui.Size(logical.width * pixelDensity, logical.height * pixelDensity),
      ),
      percent: percent,
    );
  }

  const SessionSettings({
    this.resolutionMode = ResolutionMode.matchDevice,
    this.preset = const ui.Size(1920, 1080),
    this.custom = const ui.Size(1920, 1080),
    this.pointerMode = PointerMode.trackpad,
    this.commandAsSuper = true,
    this.presentationMode = PresentationMode.lowLatency,
    this.retina = true,
    this.scalePercent = minDesktopScale,
    this.usbDevices = '',
    this.audioPlayback = true,
    this.audioOffWhenMetered = false,
    this.drives = const [],
    this.videoBitrateKbps = 0,
    this.videoTransport = VideoTransportMode.tcp,
    this.streamSize = StreamSize.dynamic,
  }) : assert(
         scalePercent >= minDesktopScale &&
             scalePercent <= maxDesktopScale &&
             scalePercent % desktopScaleStep == 0,
       );

  final ResolutionMode resolutionMode;
  final ui.Size preset;
  final ui.Size custom;
  final PointerMode pointerMode;

  /// On a Mac keyboard, whether ⌘ reaches the server as Super (the Windows or
  /// Meta key) or as Ctrl. Super is what the key is; Ctrl is what a Mac user's
  /// fingers expect for copy and paste.
  final bool commandAsSuper;

  /// Immediate presentation or paced, see [PresentationMode]. Applied by the
  /// Linux direct presenter; other paths present immediately.
  final PresentationMode presentationMode;

  /// Use the local display's backing density for a sharper source image.
  final bool retina;

  /// Text and control size, independent of Retina sampling density.
  final int scalePercent;

  /// Local USB devices handed to the Host for the length of the session
  /// ([MS-RDPEUSB]): empty for none, `auto` for every device this client may
  /// open, or `vid:pid` pairs separated by `#`. The Host takes the devices
  /// over completely, so their local drivers are detached while connected.
  final String usbDevices;

  /// Play what the Host's desktop plays through this device's speakers.
  final bool audioPlayback;

  /// Leave sound out of a connection opened on a metered network (mobile
  /// data, a phone's hotspot). Only a client that can tell, Android, offers
  /// it; sound itself is compressed either way when the Host can.
  final bool audioOffWhenMetered;

  /// Local folders the Host may mount for the session (drive redirection).
  final List<SharedFolder> drives;

  /// The list as the bridge takes it: one `name=path` per line.
  String get drivesWire => drives.map((d) => '${d.name}=${d.path}').join('\n');

  /// Average video bitrate requested from a supporting Host; zero is automatic.
  /// Desktop geometry and lossless UI updates are independent of this target.
  final int videoBitrateKbps;
  final VideoTransportMode videoTransport;

  /// Whether the Host codes the desktop at its own size or under its cap.
  /// Negotiated over the session channel once the Host says it can.
  final StreamSize streamSize;

  /// A label for the resolution choice, as shown on host rows and in the HUD.
  String describe() => switch (resolutionMode) {
    ResolutionMode.matchDevice => 'This device',
    ResolutionMode.preset =>
      '${preset.width.round()} × ${preset.height.round()}',
    ResolutionMode.custom =>
      '${custom.width.round()} × ${custom.height.round()}',
  };

  Map<String, Object?> toJson() => {
    'resolutionMode': resolutionMode.name,
    'preset': [preset.width, preset.height],
    'custom': [custom.width, custom.height],
    'pointerMode': pointerMode.name,
    'commandAsSuper': commandAsSuper,
    'presentationMode': presentationMode.name,
    'retina': retina,
    'scalePercent': normalizeDesktopScale(scalePercent),
    if (usbDevices.isNotEmpty) 'usbDevices': usbDevices,
    'audioPlayback': audioPlayback,
    'audioOffWhenMetered': audioOffWhenMetered,
    if (drives.isNotEmpty) 'drives': [for (final d in drives) d.toJson()],
    'videoBitrateKbps': videoBitrateKbps,
    'videoTransport': videoTransport.name,
    'streamSize': streamSize.name,
  };

  factory SessionSettings.fromJson(Map<String, Object?> json) {
    ui.Size size(Object? value, ui.Size fallback) {
      if (value case [final num w, final num h]) {
        return ui.Size(w.toDouble(), h.toDouble());
      }
      return fallback;
    }

    const defaults = SessionSettings();
    return SessionSettings(
      resolutionMode:
          ResolutionMode.values.asNameMap()[json['resolutionMode']] ??
          defaults.resolutionMode,
      preset: size(json['preset'], defaults.preset),
      custom: size(json['custom'], defaults.custom),
      pointerMode:
          PointerMode.values.asNameMap()[json['pointerMode']] ??
          defaults.pointerMode,
      commandAsSuper:
          json['commandAsSuper'] as bool? ?? defaults.commandAsSuper,
      presentationMode:
          PresentationMode.values.asNameMap()[json['presentationMode']] ??
          defaults.presentationMode,
      retina: json['retina'] as bool? ?? (json['displayScale'] != 'x1'),
      scalePercent: normalizeDesktopScale(
        json['scalePercent'] is num
            ? json['scalePercent'] as num
            : defaults.scalePercent,
      ),
      usbDevices: normalizeUsbDevices(json['usbDevices'] as String? ?? ''),
      audioPlayback: json['audioPlayback'] as bool? ?? defaults.audioPlayback,
      audioOffWhenMetered:
          json['audioOffWhenMetered'] as bool? ?? defaults.audioOffWhenMetered,
      drives: SharedFolder.listFromJson(json['drives']),
      videoBitrateKbps: normalizeVideoBitrate(json['videoBitrateKbps']),
      videoTransport:
          VideoTransportMode.values.asNameMap()[json['videoTransport']] ??
          VideoTransportMode.tcp,
      streamSize:
          StreamSize.values.asNameMap()[json['streamSize']] ??
          defaults.streamSize,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SessionSettings &&
      other.resolutionMode == resolutionMode &&
      other.preset == preset &&
      other.custom == custom &&
      other.pointerMode == pointerMode &&
      other.commandAsSuper == commandAsSuper &&
      other.presentationMode == presentationMode &&
      other.retina == retina &&
      other.scalePercent == scalePercent &&
      other.usbDevices == usbDevices &&
      other.audioPlayback == audioPlayback &&
      other.audioOffWhenMetered == audioOffWhenMetered &&
      other.videoBitrateKbps == videoBitrateKbps &&
      other.videoTransport == videoTransport &&
      other.streamSize == streamSize &&
      _sameDrives(other.drives, drives);

  static bool _sameDrives(List<SharedFolder> a, List<SharedFolder> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    resolutionMode,
    preset,
    custom,
    pointerMode,
    commandAsSuper,
    presentationMode,
    retina,
    scalePercent,
    usbDevices,
    audioPlayback,
    audioOffWhenMetered,
    Object.hashAll(drives),
    videoBitrateKbps,
    videoTransport,
    streamSize,
  );

  SessionSettings copyWith({
    ResolutionMode? resolutionMode,
    ui.Size? preset,
    ui.Size? custom,
    PointerMode? pointerMode,
    bool? commandAsSuper,
    PresentationMode? presentationMode,
    bool? retina,
    int? scalePercent,
    String? usbDevices,
    bool? audioPlayback,
    bool? audioOffWhenMetered,
    List<SharedFolder>? drives,
    int? videoBitrateKbps,
    VideoTransportMode? videoTransport,
    StreamSize? streamSize,
  }) => SessionSettings(
    resolutionMode: resolutionMode ?? this.resolutionMode,
    preset: preset ?? this.preset,
    custom: custom ?? this.custom,
    pointerMode: pointerMode ?? this.pointerMode,
    commandAsSuper: commandAsSuper ?? this.commandAsSuper,
    presentationMode: presentationMode ?? this.presentationMode,
    retina: retina ?? this.retina,
    scalePercent: normalizeDesktopScale(scalePercent ?? this.scalePercent),
    usbDevices: normalizeUsbDevices(usbDevices ?? this.usbDevices),
    audioPlayback: audioPlayback ?? this.audioPlayback,
    audioOffWhenMetered: audioOffWhenMetered ?? this.audioOffWhenMetered,
    drives: drives == null ? this.drives : List.unmodifiable(drives),
    videoBitrateKbps: normalizeVideoBitrate(
      videoBitrateKbps ?? this.videoBitrateKbps,
    ),
    videoTransport: videoTransport ?? this.videoTransport,
    streamSize: streamSize ?? this.streamSize,
  );

  /// The size to ask the server for, given the space the picture will occupy.
  ///
  /// Uses the same HiDPI policy as the connection so previews cannot disagree
  /// with the pixel count sent to the Host.
  ui.Size resolve(ui.Size viewport, double devicePixelRatio) =>
      resolveDisplay(viewport, devicePixelRatio).pixels;
}

/// A local folder shared with the Host, shown there under [name].
class SharedFolder {
  const SharedFolder({required this.name, required this.path});

  final String name;
  final String path;

  /// A name the Host and the file system accept: no path separators or
  /// control characters, at most 32 characters, never empty.
  static String normalizeName(String value) {
    final cleaned = value.trim().replaceAll(RegExp(r'[\\/\x00-\x1f=]'), '_');
    final short = cleaned.length > 32 ? cleaned.substring(0, 32) : cleaned;
    return short.isEmpty ? 'Folder' : short;
  }

  /// Parses `name=path` lines (the agent may send them as one string).
  static List<SharedFolder> parseLines(String text) => [
    for (final line in text.split(RegExp(r'[\r\n]+')))
      if (line.contains('=') && !line.startsWith('='))
        SharedFolder(
          name: normalizeName(line.substring(0, line.indexOf('='))),
          path: line.substring(line.indexOf('=') + 1).trim(),
        ),
  ];

  static List<SharedFolder> listFromJson(Object? value) {
    if (value is String) return List.unmodifiable(parseLines(value));
    if (value is! List) return const [];
    return List.unmodifiable([
      for (final item in value)
        if (item is Map &&
            item['path'] is String &&
            (item['path'] as String).isNotEmpty)
          SharedFolder(
            name: normalizeName('${item['name'] ?? ''}'),
            path: item['path'] as String,
          )
        else if (item is String && item.contains('='))
          ...parseLines(item),
    ]);
  }

  Map<String, Object?> toJson() => {'name': name, 'path': path};

  @override
  bool operator ==(Object other) =>
      other is SharedFolder && other.name == name && other.path == path;

  @override
  int get hashCode => Object.hash(name, path);
}

/// Whether this build's bridge carries the drive redirection device; set at
/// startup like the other capability flags.
bool driveRedirectionAvailable = false;

const videoBitratePresets = [0, 2000, 5000, 10000, 20000, 40000, 80000];
int normalizeVideoBitrate(Object? value) =>
    value is int && (value == 0 || (value >= 1000 && value <= 100000))
    ? value
    : 0;
String describeVideoBitrate(int kbps) =>
    kbps == 0 ? 'Automatic' : '${kbps / 1000} Mbps';

/// Canonical form of a USB device list: `auto`, or lower-case `vid:pid` pairs
/// joined by `#`; anything that is not four hex digits each side is dropped.
/// Commas and whitespace are accepted as separators for typing convenience.
String normalizeUsbDevices(String value) {
  final text = value.trim().toLowerCase();
  if (text.isEmpty) return '';
  if (text == 'auto' || text == '*') return 'auto';
  final pair = RegExp(r'^[0-9a-f]{4}:[0-9a-f]{4}$');
  final pairs = text
      .split(RegExp(r'[#,\s]+'))
      .where((part) => pair.hasMatch(part))
      .toList();
  return pairs.join('#');
}

/// Whether this client can redirect USB devices: the bridge carries FreeRDP's
/// urbdrc channel (Linux, and a Mac built with libusb); the app sets the flag
/// from the bridge at startup, so previews and tests see it off unless they
/// say otherwise. The Host side needs Linux vhci-hcd either way.
bool get usbRedirectionSupported => usbRedirectionAvailable;

/// Whether this build's bridge can play the Host's sound (rdpsnd with a
/// platform backend). Set at startup from the bridge; off in previews and
/// tests unless they say otherwise.
bool audioPlaybackAvailable = false;

/// The Display Control PDU carries the size as unsigned pixels and servers
/// reject odd values, so every requested size passes through here. The lower
/// bound matches Display Control and the Host; the upper bound is our budget.
ui.Size clampRemoteSize(ui.Size size) {
  double even(double value) => (value.clamp(200, 3840) / 2).round() * 2.0;
  return ui.Size(even(size.width), even(size.height));
}

enum VideoTransportMode { tcp, udp }
