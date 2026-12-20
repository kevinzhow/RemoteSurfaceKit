/// What the remote Host can change, independent of the client's platform.
/// Missing fields mean unknown, so old saved entries and ordinary RDP servers
/// remain configurable before their channels have been negotiated.
class HostCapabilities {
  const HostCapabilities({
    this.desktopSize,
    this.desktopScale,
    this.desktopHiDpi,
    this.clipboardSync,
    this.videoBitrate,
    this.streamSize,
    this.frameRate,
    this.atomicScene,
  });

  final bool? desktopSize;
  final bool? desktopScale;
  final bool? desktopHiDpi;
  final bool? clipboardSync;
  final bool? videoBitrate;
  final bool? streamSize;

  /// The Host aims at the rate this device's display can show.
  final bool? frameRate;

  /// Window orders arrive with the picture that makes them true.
  final bool? atomicScene;

  factory HostCapabilities.fromJson(Object? value) {
    final map = value is Map ? value : const {};
    bool? read(String key) => map[key] is bool ? map[key] as bool : null;
    return HostCapabilities(
      desktopSize: read('desktopSize'),
      desktopScale: read('desktopScale'),
      desktopHiDpi: read('desktopHiDpi'),
      clipboardSync: read('clipboardSync'),
      videoBitrate: read('videoBitrate'),
      streamSize: read('streamSize'),
      frameRate: read('frameRate'),
      atomicScene: read('atomicScene'),
    );
  }

  /// Older RemoteSurface Hosts advertised their backend but no feature flags.
  /// Explicit flags take precedence when a newer backend gains a capability.
  factory HostCapabilities.legacyRemoteSurface(String platform) {
    final fixed = platform == 'macos' || platform == 'windows';
    return HostCapabilities(
      desktopSize: fixed ? false : null,
      desktopScale: fixed ? false : null,
      desktopHiDpi: fixed ? false : null,
      clipboardSync: false,
      videoBitrate: false,
      streamSize: false,
      frameRate: false,
      atomicScene: false,
    );
  }

  HostCapabilities fallbackTo(HostCapabilities other) => HostCapabilities(
    desktopSize: desktopSize ?? other.desktopSize,
    desktopScale: desktopScale ?? other.desktopScale,
    desktopHiDpi: desktopHiDpi ?? other.desktopHiDpi,
    clipboardSync: clipboardSync ?? other.clipboardSync,
    videoBitrate: videoBitrate ?? other.videoBitrate,
    streamSize: streamSize ?? other.streamSize,
    frameRate: frameRate ?? other.frameRate,
    atomicScene: atomicScene ?? other.atomicScene,
  );

  /// A display setting needs both Host support and an open Display Control
  /// channel to take effect during this connection.
  HostCapabilities forSession({
    required bool displayControl,
    required bool videoBitrateControl,
    required bool streamSizeControl,
    required bool? clipboardControl,
  }) => HostCapabilities(
    desktopSize: displayControl && desktopSize != false,
    desktopScale: displayControl && desktopScale != false,
    desktopHiDpi: displayControl && desktopHiDpi != false,
    clipboardSync: clipboardControl ?? clipboardSync,
    videoBitrate: videoBitrateControl,
    streamSize: streamSizeControl,
    frameRate: frameRate,
    atomicScene: atomicScene,
  );

  Map<String, bool> toJson() => {
    'desktopSize': ?desktopSize,
    'desktopScale': ?desktopScale,
    'desktopHiDpi': ?desktopHiDpi,
    'clipboardSync': ?clipboardSync,
    'videoBitrate': ?videoBitrate,
    'streamSize': ?streamSize,
    'frameRate': ?frameRate,
    'atomicScene': ?atomicScene,
  };
}
