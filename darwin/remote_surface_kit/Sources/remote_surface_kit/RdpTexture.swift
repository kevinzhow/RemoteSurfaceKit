import CoreVideo
#if os(macOS)
import Cocoa
import FlutterMacOS
#else
import Flutter
import UIKit
#endif

/// Where the embedding app carries the bridge. A Mac app ships loose dylibs in
/// Frameworks; an iOS app may only carry dynamic code inside frameworks, so
/// native/build-ios.sh wraps the same library as rdpbridge.framework.
func rdpBridgeDefaultPath() -> String? {
  #if os(macOS)
  let name = "librdpbridge.dylib"
  #else
  let name = "rdpbridge.framework/rdpbridge"
  #endif
  return Bundle.main.privateFrameworksURL?.appendingPathComponent(name).path
}

private typealias FrameSerial = @convention(c) (UnsafeMutableRawPointer?) -> UInt64
private typealias CopyPixelBuffer = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
private typealias AppFrameSerial = @convention(c) (UnsafeMutableRawPointer?, UInt32) -> UInt64
private typealias CopyAppPixelBuffer = @convention(c) (UnsafeMutableRawPointer?, UInt32) -> UnsafeMutableRawPointer?
private typealias WakeDescriptor = @convention(c) (UnsafeMutableRawPointer?) -> Int32
private typealias InstallSessionActivity = @convention(c) (@convention(c) (Int32, UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?) -> Int32
private typealias CopyVideo = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
private typealias CopyFrame = @convention(c) (UnsafeMutableRawPointer?, UInt32,
  UnsafeMutablePointer<UInt64>?, UnsafeMutablePointer<UInt64>?) -> UnsafeMutableRawPointer?

private final class RdpFrameAPI {
  let frameSerial: FrameSerial
  let copyPixelBuffer: CopyPixelBuffer
  let appFrameSerial: AppFrameSerial
  let copyAppPixelBuffer: CopyAppPixelBuffer
  let wakeDescriptor: WakeDescriptor?
  let copyFrame: CopyFrame?
  let copyVideo: CopyVideo?
  private let library: UnsafeMutableRawPointer

  init?(libraryPath: String? = nil) {
    guard let path = libraryPath ?? rdpBridgeDefaultPath(), let library = dlopen(path, RTLD_NOW) else { return nil }
    guard let serial = dlsym(library, "rdp_session_frame_serial"),
      let copy = dlsym(library, "rdp_session_copy_pixel_buffer"),
      let appSerial = dlsym(library, "rdp_session_app_frame_serial"),
      let appCopy = dlsym(library, "rdp_session_copy_app_pixel_buffer")
    else {
      dlclose(library)
      return nil
    }
    self.library = library
    if let install = dlsym(library, "rdp_session_install_activity_callback") {
      RdpSessionActivity.didInstall(unsafeBitCast(install, to: InstallSessionActivity.self)(RdpSessionActivity.callback) == 1)
    }
    frameSerial = unsafeBitCast(serial, to: FrameSerial.self)
    copyPixelBuffer = unsafeBitCast(copy, to: CopyPixelBuffer.self)
    appFrameSerial = unsafeBitCast(appSerial, to: AppFrameSerial.self)
    copyAppPixelBuffer = unsafeBitCast(appCopy, to: CopyAppPixelBuffer.self)
    wakeDescriptor = dlsym(library, "rdp_session_wake_fd").map { unsafeBitCast($0, to: WakeDescriptor.self) }
    copyFrame = dlsym(library, "rdp_session_copy_macos_frame").map { unsafeBitCast($0, to: CopyFrame.self) }
    copyVideo = dlsym(library, "rdp_graphics_copy_video_buffer").map { unsafeBitCast($0, to: CopyVideo.self) }
  }

  deinit { dlclose(library) }
}

// Every registration refers to one immutable decode result. A later native
// frame cannot replace the source of an already queued Flutter composition.
private final class RdpVideoTexture: NSObject, FlutterTexture {
  let buffer: CVPixelBuffer
  init(buffer: CVPixelBuffer) { self.buffer = buffer }
  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? { Unmanaged.passRetained(buffer) }
}

private final class RdpTexture: NSObject, FlutterTexture {
  private let api: RdpFrameAPI
  // Unregistration and raster callbacks must finish using the pointer before Dart frees it.
  private let lock = NSLock()
  private var session: UnsafeMutableRawPointer?
  private var serial: UInt64 = 0
  private let windowID: UInt32
  let sessionKey: UInt
  private let tracing = ProcessInfo.processInfo.environment["REMOTE_SURFACE_LATENCY_TRACE"] == "1"
  private var rasterSerial: UInt64 = 0

  init(session: UnsafeMutableRawPointer, api: RdpFrameAPI, windowID: UInt32 = 0) {
    self.session = session
    self.api = api
    self.windowID = windowID
    sessionKey = UInt(bitPattern: session)
  }

  func detach() {
    lock.lock()
    defer { lock.unlock() }
    session = nil
  }

  func hasNewFrame() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard let session else { return false }
    let next = windowID == 0 ? api.frameSerial(session) : api.appFrameSerial(session, windowID)
    // A retired RemoteApp has no next frame. Keep Flutter's last immutable
    // image during its bounded, noninteractive dismissal transition.
    guard next != 0, next != serial else { return false }
    serial = next
    if tracing, let copy = api.copyFrame {
      var frame: UInt64 = 0, published: UInt64 = 0
      if let buffer = copy(session, windowID, &frame, &published) {
        trace("notify", serial: frame, published: published)
        Unmanaged<CVPixelBuffer>.fromOpaque(buffer).release()
      }
    }
    return true
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock()
    defer { lock.unlock() }
    guard let session else { return nil }
    if let copy = api.copyFrame {
      var frame: UInt64 = 0, published: UInt64 = 0
      guard let buffer = copy(session, windowID, &frame, &published) else { return nil }
      if tracing, frame != rasterSerial {
        rasterSerial = frame
        trace("raster", serial: frame, published: published)
      }
      return Unmanaged<CVPixelBuffer>.fromOpaque(buffer)
    }
    guard let buffer = windowID == 0 ? api.copyPixelBuffer(session) : api.copyAppPixelBuffer(session, windowID) else { return nil }
    // The bridge transfers a retain. Flutter can keep the immutable IOSurface
    // after this callback or after disconnect without holding the session alive.
    return Unmanaged<CVPixelBuffer>.fromOpaque(buffer)
  }

  private func trace(_ stage: String, serial: UInt64, published: UInt64) {
    var time = timespec()
    clock_gettime(CLOCK_UPTIME_RAW, &time)
    let now = UInt64(time.tv_sec) * 1_000_000_000 + UInt64(time.tv_nsec)
    #if os(macOS)
    let platform = "macos"
    #else
    let platform = "ios"
    #endif
    NSLog("[latency/%@] %@ session=%llu window=%u serial=%llu published_ns=%llu now_ns=%llu",
      platform, stage, sessionKey, windowID, serial, published, now)
  }
}

public final class RdpTexturePlugin: NSObject, FlutterPlugin {
  private let registry: FlutterTextureRegistry
  private var api: RdpFrameAPI?
  private var customLibraryPath: String?
  // The native display layer below Flutter is the Mac desktop's presenter.
  // iOS presents through Flutter textures only: `prepareDirect` answers false
  // there and the session takes the shared compositor or the texture path.
  #if os(macOS)
  private var directAPI: RdpDirectAPI?
  private weak var flutterView: NSView?
  private var directs: [UInt: RdpDirectPresenter] = [:]
  private var directSerials: [UInt: UInt64] = [:]
  #endif
  private var textures: [Int64: RdpTexture] = [:]
  private var timer: Timer?
  private var wakes: [UInt: DispatchSourceRead] = [:]
  private var graphics: Set<UInt> = []
  private var notifiedGraphics: Set<UInt> = []
  private var videos: [Int64: RdpVideoTexture] = [:]
  private var channel: FlutterMethodChannel?
  // Retain the previous cadence only for measured comparisons or old bridges.
  private let pollMilliseconds = ProcessInfo.processInfo.environment["REMOTE_SURFACE_MACOS_POLL_MS"]
    .flatMap(Double.init).flatMap { $0.isFinite && $0 >= 1 && $0 <= 1000 ? $0 : nil }

  #if os(macOS)
  private init(registry: FlutterTextureRegistry, view: NSView?) {
    self.registry = registry; self.flutterView = view
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    let plugin = RdpTexturePlugin(registry: registrar.textures, view: registrar.view)
    let channel = FlutterMethodChannel(name: "remote_surface/texture", binaryMessenger: registrar.messenger)
    plugin.channel = channel
    registrar.addMethodCallDelegate(plugin, channel: channel)
  }
  #else
  private init(registry: FlutterTextureRegistry) { self.registry = registry }

  public static func register(with registrar: FlutterPluginRegistrar) {
    let plugin = RdpTexturePlugin(registry: registrar.textures())
    let channel = FlutterMethodChannel(name: "remote_surface/texture", binaryMessenger: registrar.messenger())
    plugin.channel = channel
    registrar.addMethodCallDelegate(plugin, channel: channel)
  }
  #endif

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    if call.method == "prepareSession" {
      let args = call.arguments as? [String: Any]
      if let path = args?["libraryPath"] as? String, !path.isEmpty {
        customLibraryPath = path
      }
      if api == nil { api = RdpFrameAPI(libraryPath: customLibraryPath) }
      result(nil)
      return
    }
    if call.method == "graphicsCapabilities" {
      if api == nil { api = RdpFrameAPI(libraryPath: customLibraryPath) }
      result(api?.copyVideo != nil && api?.wakeDescriptor != nil)
      return
    }
    let mixed = call.arguments as? [String: Any]
    let application = call.arguments as? [String: NSNumber]
    guard let argument = (call.arguments as? NSNumber) ?? application?["session"] ?? (mixed?["session"] as? NSNumber) else {
      result(FlutterError(code: "invalid_argument", message: "Expected an integer", details: nil))
      return
    }
    #if os(macOS)
    if handleDirect(call, argument: argument, mixed: mixed, application: application, result: result) { return }
    #else
    if call.method == "prepareDirect" { result(false); return }
    #endif
    switch call.method {
    case "watchGraphics":
      if api == nil { api = RdpFrameAPI(libraryPath: customLibraryPath) }
      guard let api, let session = UnsafeMutableRawPointer(bitPattern: argument.uintValue) else {
        result(FlutterError(code: "bridge_unavailable", message: "Graphics bridge unavailable", details: nil)); return
      }
      graphics.insert(argument.uintValue)
      watch(session, api: api)
      updateFallbackTimer()
      result(nil)
    case "graphicsIdle":
      notifiedGraphics.remove(argument.uintValue)
      result(nil)
    case "unwatchGraphics":
      let key = argument.uintValue
      graphics.remove(key); notifiedGraphics.remove(key)
      unwatchIfUnused(key)
      updateFallbackTimer()
      result(nil)
    case "createVideoTexture":
      guard let copy = api?.copyVideo, let lease = UnsafeMutableRawPointer(bitPattern: argument.uintValue),
            let pointer = copy(lease) else {
        result(FlutterError(code: "video_unavailable", message: "Decoded frame unavailable", details: nil)); return
      }
      let texture = RdpVideoTexture(buffer: Unmanaged<CVPixelBuffer>.fromOpaque(pointer).takeRetainedValue())
      let id = registry.register(texture)
      guard registered(id) else {
        result(FlutterError(code: "texture_unavailable", message: "Video texture registration failed", details: nil)); return
      }
      videos[id] = texture
      registry.textureFrameAvailable(id)
      result(id)
    case "disposeVideoTexture":
      let id = argument.int64Value
      if videos.removeValue(forKey: id) != nil { registry.unregisterTexture(id) }
      result(nil)
    case "createTexture", "createAppTexture":
      if api == nil { api = RdpFrameAPI(libraryPath: customLibraryPath) }
      guard let api, let session = UnsafeMutableRawPointer(bitPattern: argument.uintValue) else {
        result(FlutterError(code: "bridge_unavailable", message: "Could not load the RDP framebuffer", details: nil))
        return
      }
      let window = call.method == "createAppTexture" ? application?["windowId"]?.uint32Value ?? 0 : 0
      if call.method == "createAppTexture" && window == 0 {
        result(FlutterError(code: "invalid_argument", message: "Expected an application window ID", details: nil)); return
      }
      let texture = RdpTexture(session: session, api: api, windowID: window)
      let id = registry.register(texture)
      guard registered(id) else {
        result(FlutterError(code: "texture_unavailable", message: "Could not register the RDP texture", details: nil))
        return
      }
      textures[id] = texture
      watch(session, api: api)
      updateFallbackTimer()
      registry.textureFrameAvailable(id)
      result(id)
    case "disposeTexture":
      let id = argument.int64Value
      if let texture = textures.removeValue(forKey: id) {
        texture.detach()
        registry.unregisterTexture(id)
        unwatchIfUnused(texture.sessionKey)
      }
      updateFallbackTimer()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Whether a registration produced a texture. The Mac registry answers 0
  /// for one it could not make. The iOS registry numbers its textures from 0
  /// and has no failure value, so its first texture is 0 and is a texture.
  private func registered(_ id: Int64) -> Bool {
    #if os(macOS)
    return id != 0
    #else
    return true
    #endif
  }

  #if os(macOS)
  /// The Mac desktop's native presenter. True when the call was one of its own.
  private func handleDirect(_ call: FlutterMethodCall, argument: NSNumber, mixed: [String: Any]?,
    application: [String: NSNumber]?, result: @escaping FlutterResult) -> Bool {
    switch call.method {
    case "directFrame":
      guard var frame = directs[argument.uintValue]?.frame(), let png = frame["png"] as? Data else {
        result(FlutterError(code: "frame_unavailable", message: "No native frame submitted", details: nil)); return true
      }
      frame["png"] = FlutterStandardTypedData(bytes: png)
      result(frame)
    case "prepareDirect":
      let libraryPath = (mixed?["libraryPath"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? customLibraryPath
      if api == nil { api = RdpFrameAPI(libraryPath: libraryPath) }
      if directAPI == nil {
        if let resolved = libraryPath ?? rdpBridgeDefaultPath() { directAPI = RdpDirectAPI(libraryPath: resolved) }
      }
      let key = argument.uintValue
      if directs[key] != nil { result(true); return true }
      guard let api, let directAPI, let flutterView,
        let session = UnsafeMutableRawPointer(bitPattern: key),
        let presenter = RdpDirectPresenter(
          session: session,
          flutterView: flutterView,
          api: directAPI,
          preferNativeYuv: mixed?["preferNativeYuv"] as? Bool,
          latencyTrace: mixed?["latencyTrace"] as? Bool
        )
      else { result(false); return true }
      directs[key] = presenter
      watch(session, api: api); updateFallbackTimer()
      result(true)
    case "setDirectRect":
      let values = application ?? [:]
      let rect = CGRect(x: values["x"]?.doubleValue ?? 0, y: values["y"]?.doubleValue ?? 0,
        width: values["width"]?.doubleValue ?? 0, height: values["height"]?.doubleValue ?? 0)
      let source = CGRect(x: values["srcX"]?.doubleValue ?? 0, y: values["srcY"]?.doubleValue ?? 0,
        width: values["srcW"]?.doubleValue ?? 1, height: values["srcH"]?.doubleValue ?? 1)
      if [rect.minX, rect.minY, rect.width, rect.height].allSatisfy({ $0.isFinite }) {
        directs[argument.uintValue]?.setRect(rect, source: source)
      }
      result(nil)
    case "disposeDirect":
      let key = argument.uintValue
      directs.removeValue(forKey: key)?.stop(); directSerials.removeValue(forKey: key)
      unwatchIfUnused(key); updateFallbackTimer()
      result(nil)
    default:
      return false
    }
    return true
  }
  #endif

  private func watch(_ session: UnsafeMutableRawPointer, api: RdpFrameAPI) {
    let key = UInt(bitPattern: session)
    guard pollMilliseconds == nil, wakes[key] == nil,
          let wake = api.wakeDescriptor, wake(session) >= 0 else { return }
    // A duplicated descriptor remains ours until Dispatch has finished with it,
    // even if Dart tears down the session and the bridge closes its own ends.
    let descriptor = fcntl(wake(session), F_DUPFD_CLOEXEC, 0)
    guard descriptor >= 0 else { return }
    let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .main)
    source.setEventHandler { [weak self] in
      var bytes = [UInt64](repeating: 0, count: 64)
      while true {
        let count = bytes.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
        if count > 0 || (count < 0 && errno == EINTR) { continue }
        if count == 0 { self?.wakes[key]?.cancel() }
        break
      }
      guard let self else { return }
      #if os(macOS)
      self.notifyDirect(key)
      #endif
      self.notifyGraphics(key)
      for (id, texture) in self.textures where texture.sessionKey == key && texture.hasNewFrame() {
        self.registry.textureFrameAvailable(id)
      }
    }
    source.setCancelHandler { close(descriptor) }
    wakes[key] = source
    source.resume()
  }

  private func updateFallbackTimer() {
    var needed = textures.values.contains { wakes[$0.sessionKey] == nil } || graphics.contains { wakes[$0] == nil }
    #if os(macOS)
    needed = needed || directs.keys.contains { wakes[$0] == nil }
    #endif
    if !needed { timer?.invalidate(); timer = nil; return }
    guard timer == nil else { return }
    let poll = Timer(timeInterval: (pollMilliseconds ?? 16) / 1000, repeats: true) { [weak self] _ in
      guard let self else { return }
      #if os(macOS)
      for key in self.directs.keys where self.wakes[key] == nil { self.notifyDirect(key) }
      #endif
      for key in self.graphics where self.wakes[key] == nil { self.notifyGraphics(key) }
      for (id, texture) in self.textures where self.wakes[texture.sessionKey] == nil && texture.hasNewFrame() {
        self.registry.textureFrameAvailable(id)
      }
    }
    timer = poll
    RunLoop.main.add(poll, forMode: .common)
  }

  private func unwatchIfUnused(_ key: UInt) {
    #if os(macOS)
    if directs[key] != nil { return }
    #endif
    if !graphics.contains(key) && !textures.values.contains(where: { $0.sessionKey == key }) {
      wakes.removeValue(forKey: key)?.cancel()
    }
  }

  #if os(macOS)
  private func notifyDirect(_ key: UInt) {
    guard let direct = directs[key], let api else { return }
    direct.receive()
    // Legacy bitmap/RFX servers retain their CPU decoder, but presentation still
    // bypasses Flutter. GFX surfaces never take this compatibility copy path.
    guard direct.api.active(direct.session) == 0, let copy = api.copyFrame,
      let session = UnsafeMutableRawPointer(bitPattern: key) else { return }
    let current = api.frameSerial(session)
    guard current != 0, current != directSerials[key] else { return }
    var serial: UInt64 = 0, published: UInt64 = 0
    if let pointer = copy(session, 0, &serial, &published) {
      directSerials[key] = serial
      direct.display(Unmanaged<CVPixelBuffer>.fromOpaque(pointer).takeRetainedValue(), serial: serial, published: published)
    }
  }
  #endif

  private func notifyGraphics(_ key: UInt) {
    guard graphics.contains(key), notifiedGraphics.insert(key).inserted else { return }
    // This runs on Flutter's platform thread, never on FreeRDP's channel thread.
    channel?.invokeMethod("graphicsReady", arguments: key)
  }

  deinit {
    timer?.invalidate()
    for source in wakes.values { source.cancel() }
    for texture in textures.values { texture.detach() }
    #if os(macOS)
    for direct in directs.values { direct.stop() }
    #endif
  }
}
