// The Mac desktop's presenter: AppKit views and a display layer below Flutter.
// iOS presents through Flutter textures (RdpTexture.swift) and compiles none of
// this.
#if os(macOS)
import AVFoundation
import Cocoa
import CoreImage
import CoreVideo

// Exact C ABI mirror of RdpGraphicsUpdate in native/bridge/rdp_graphics.h.
// Keeping it in Swift avoids a header-only C target in SwiftPM/Xcode builds.
@frozen
public struct RdpGraphicsUpdate {
  public var kind: UInt32 = 0
  public var surface: UInt32 = 0
  public var generation: UInt32 = 0
  public var window: UInt32 = 0
  public var width: UInt32 = 0
  public var height: UInt32 = 0
  public var x: UInt32 = 0
  public var y: UInt32 = 0
  public var rect_width: UInt32 = 0
  public var rect_height: UInt32 = 0
  public var output_width: UInt32 = 0
  public var output_height: UInt32 = 0
  public var alpha: UInt32 = 0
  public var length: UInt32 = 0
  public var frame_id: UInt32 = 0
  public var reserved0: UInt32 = 0
  public var serial: UInt64 = 0
  public var published_ns: UInt64 = 0
  public var pixels: UnsafePointer<UInt8>? = nil
  public init() {}
}

// The shared Swift journal supplies ordered, owned updates to both presenters.
// Full desktop video can hand its decoder IOSurface straight to WindowServer.
// Core Image is only needed for partial/CPU updates or mapped desktop outputs.
public final class RdpDirectAPI {
  public typealias SessionFlag = @convention(c) (OpaquePointer?) -> Int32
  public typealias Stop = @convention(c) (OpaquePointer?) -> Void
  public typealias Take =
    @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?) -> OpaquePointer?
  public typealias Release = @convention(c) (OpaquePointer?) -> Void
  public typealias Video = @convention(c) (OpaquePointer?) -> UnsafeMutableRawPointer?
  public let enable: SessionFlag, active: SessionFlag, current: SessionFlag
  private let preferYUV: SessionFlag?
  public func prepareVideo(_ session: OpaquePointer, preferNativeYuv: Bool? = nil) {
    let enabled = preferNativeYuv ?? (ProcessInfo.processInfo.environment["REMOTE_SURFACE_MACOS_NV12"] != "0")
    if enabled { _ = preferYUV?(session) }
  }
  public let stop: Stop, take: Take, release: Release, video: Video
  private let library: UnsafeMutableRawPointer

  public init?(libraryPath: String) {
    guard let lib = dlopen(libraryPath, RTLD_NOW) else { return nil }
    guard let enable = dlsym(lib, "rdp_session_enable_flutter_graphics"),
      let active = dlsym(lib, "rdp_session_flutter_graphics_active"),
      let stop = dlsym(lib, "rdp_session_stop_graphics"),
      let take = dlsym(lib, "rdp_session_take_graphics"),
      let release = dlsym(lib, "rdp_graphics_release"),
      let current = dlsym(lib, "rdp_graphics_lease_current"),
      let video = dlsym(lib, "rdp_graphics_copy_video_buffer")
    else {
      dlclose(lib)
      return nil
    }
    library = lib
    self.enable = unsafeBitCast(enable, to: SessionFlag.self)
    preferYUV = dlsym(lib, "rdp_session_prefer_native_yuv").map { unsafeBitCast($0, to: SessionFlag.self) }
    self.active = unsafeBitCast(active, to: SessionFlag.self)
    self.current = unsafeBitCast(current, to: SessionFlag.self)
    self.stop = unsafeBitCast(stop, to: Stop.self)
    self.take = unsafeBitCast(take, to: Take.self)
    self.release = unsafeBitCast(release, to: Release.self)
    self.video = unsafeBitCast(video, to: Video.self)
  }
  deinit { dlclose(library) }
}

public final class RdpDirectPresentation {
  public let update: RdpGraphicsUpdate, lease: OpaquePointer, api: RdpDirectAPI
  public init(update: RdpGraphicsUpdate, lease: OpaquePointer, api: RdpDirectAPI) {
    self.update = update; self.lease = lease; self.api = api
  }
  public var current: Bool { api.current(lease) != 0 }
  deinit { api.release(lease) }
}

public final class RdpDirectBufferPool {
  private var pool: CVPixelBufferPool?
  private var size = CGSize.zero
  public init() {}
  public func next(width: Int, height: Int) -> CVPixelBuffer? {
    guard width > 0, height > 0, width <= 8192, height <= 8192,
      width * height <= 16 * 1024 * 1024
    else { return nil }
    if pool == nil || size != CGSize(width: width, height: height) {
      let attributes: [CFString: Any] = [
        kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
        kCVPixelBufferMetalCompatibilityKey: true,
        kCVPixelBufferIOSurfacePropertiesKey: [:],
      ]
      var next: CVPixelBufferPool?
      guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &next) == kCVReturnSuccess
      else { return nil }
      pool = next
      size = CGSize(width: width, height: height)
    }
    var buffer: CVPixelBuffer?
    let limit = [kCVPixelBufferPoolAllocationThresholdKey: 4] as CFDictionary
    guard
      CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool!, limit, &buffer)
        == kCVReturnSuccess
    else { return nil }
    return buffer
  }
}

public final class RdpDirectSurface {
  public let generation: UInt32
  public let width: Int, height: Int
  public private(set) var buffer: CVPixelBuffer?
  private var color: CIImage?, coverage: CIImage?
  public private(set) var operations = 0
  private let colorPool = RdpDirectBufferPool(), outputPool = RdpDirectBufferPool()
  private var bounds: CGRect { CGRect(x: 0, y: 0, width: width, height: height) }
  public init(generation: UInt32, width: Int, height: Int) {
    self.generation = generation
    self.width = width
    self.height = height
  }
  private var colors: CIImage {
    color ?? buffer.map { CIImage(cvPixelBuffer: $0) }
      ?? CIImage(color: .black).cropped(to: bounds)
  }
  private func replacing(_ source: CIImage, in background: CIImage, rect: CGRect) -> CIImage {
    source.applyingFilter(
      "CIBlendWithAlphaMask",
      parameters: [
        kCIInputBackgroundImageKey: background,
        kCIInputMaskImageKey: CIImage(color: .white).cropped(to: rect),
      ]
    ).cropped(to: bounds)
  }
  private func rect(_ topLeft: CGRect) -> CGRect {
    CGRect(
      x: topLeft.minX, y: CGFloat(height) - topLeft.maxY, width: topLeft.width,
      height: topLeft.height)
  }
  public func video(_ next: CVPixelBuffer, rect topLeft: CGRect) {
    if topLeft == bounds && CVPixelBufferGetWidth(next) == width
      && CVPixelBufferGetHeight(next) == height
    {
      if coverage == nil {
        buffer = next
        color = nil
        operations = 0
      } else {
        color = CIImage(cvPixelBuffer: next)
        buffer = nil
        operations = 1
      }
      return
    }
    let area = rect(topLeft)
    let source = CIImage(cvPixelBuffer: next).transformed(
      by: CGAffineTransform(
        translationX: 0, y: CGFloat(height - CVPixelBufferGetHeight(next))))
    color = replacing(source.cropped(to: area), in: colors, rect: area)
    buffer = nil
    operations += 1
  }
  public func pixels(_ data: Data, rect topLeft: CGRect, alphaOnly: Bool) {
    let area = rect(topLeft)
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let transform = CGAffineTransform(translationX: area.minX, y: area.minY)
    if !alphaOnly {
      // RDP keeps straight RGB even under zero coverage. Import it as RGBX,
      // separately from A, so a later Alpha command can reveal the original
      // colors. Premultiplying the only copy would irreversibly erase them.
      let provider = CGDataProvider(data: data as CFData)!
      let image = CGImage(
        width: Int(area.width), height: Int(area.height),
        bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: Int(area.width) * 4,
        space: space,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
          .union(.byteOrder32Big), provider: provider, decode: nil, shouldInterpolate: false,
        intent: .defaultIntent)!
      color = replacing(CIImage(cgImage: image).transformed(by: transform), in: colors, rect: area)
    } else if color == nil {
      color = colors
    }
    let opaque = stride(from: 3, to: data.count, by: 4).allSatisfy { data[$0] == 255 }
    if opaque && (coverage == nil || topLeft == bounds) {
      // A desktop's initial lossless frame must not manufacture a permanent
      // mask and prevent later video from retaining its decoder IOSurface.
      coverage = nil
    } else {
      let mask = CIImage(
        bitmapData: data, bytesPerRow: Int(area.width) * 4,
        size: area.size, format: .RGBA8, colorSpace: space
      ).transformed(by: transform)
      coverage = replacing(mask, in: coverage ?? CIImage(color: .white), rect: area)
    }
    buffer = nil
    operations += 1
  }
  public func snapshot(context: () -> CIContext) -> CVPixelBuffer? {
    if let buffer { return buffer }
    guard let opaque = colorPool.next(width: width, height: height) else { return nil }
    let space = CGColorSpace(name: CGColorSpace.sRGB)
    guard let coverage else {
      context().render(colors, to: opaque, bounds: bounds, colorSpace: space)
      buffer = opaque
      color = nil
      operations = 0
      return opaque
    }
    guard let target = outputPool.next(width: width, height: height) else { return nil }
    context().render(colors, to: opaque, bounds: bounds, colorSpace: space)
    let rgb = CIImage(cvPixelBuffer: opaque)
    let image = rgb.applyingFilter(
      "CIBlendWithAlphaMask",
      parameters: [
        kCIInputBackgroundImageKey: CIImage(color: .clear), kCIInputMaskImageKey: coverage,
      ]
    ).cropped(to: bounds)
    context().render(image, to: target, bounds: bounds, colorSpace: space)
    // These immutable buffers flatten both graphs. Only the compatibility UI
    // path needs them; a complete video frame above still keeps decoder identity.
    color = rgb
    self.coverage = CIImage(cvPixelBuffer: target)
    buffer = target
    operations = 0
    return target
  }
}

public final class RdpDesktopContainer: NSView {
  public override var isFlipped: Bool { true }
}

// A layer-backed video sibling must never become the mouse target. Flutter's
// tracking areas still receive hover even when an NSView intercepts down/up,
// making this omission look like a remote input/protocol failure.
public final class RdpDirectVideoView: NSView {
  public override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

public final class RdpDirectPresenter {
  public let api: RdpDirectAPI
  public let session: OpaquePointer
  private let view = RdpDirectVideoView()
  private let layer = AVSampleBufferDisplayLayer()
  private var renderer: AVQueuedSampleBufferRendering {
    if #available(macOS 14.0, *) { return layer.sampleBufferRenderer }
    return layer
  }
  private weak var flutterView: NSView?
  private var surfaces: [UInt32: RdpDirectSurface] = [:]
  private var pendingOutputs: [UInt32: RdpDirectPresentation] = [:]
  private var outputs: [UInt32: (RdpDirectPresentation, CVPixelBuffer)] = [:]
  private var outputDirty = false
  private var retry: DispatchWorkItem?
  private var fold: RdpDirectSurface?
  private var pending: CMSampleBuffer?
  private var pendingPresentations: [RdpDirectPresentation] = []
  private var submitted: CMSampleBuffer?
  private var submittedSerial: UInt64 = 0, submittedFrames: UInt64 = 0
  private var requesting = false, stopped = false
  private var serial: UInt64 = 0
  private var published: UInt64 = 0
  private var format: CMVideoFormatDescription?
  private let outputPool = RdpDirectBufferPool()
  private lazy var context = CIContext(options: [
    .useSoftwareRenderer: false, .cacheIntermediates: false,
  ])
  private let tracing: Bool

  public init?(
    session: UnsafeMutableRawPointer,
    flutterView: NSView,
    api: RdpDirectAPI,
    preferNativeYuv: Bool? = nil,
    latencyTrace: Bool? = nil
  ) {
    // The registrar supplies FlutterView, nested in the controller's wrapper.
    var flutterRoot = flutterView
    while flutterRoot.superview != nil && !(flutterRoot.superview is RdpDesktopContainer) {
      flutterRoot = flutterRoot.superview!
    }
    guard let container = flutterRoot.superview as? RdpDesktopContainer,
      api.enable(OpaquePointer(session)) != 0
    else { return nil }
    self.tracing = latencyTrace ?? (ProcessInfo.processInfo.environment["REMOTE_SURFACE_LATENCY_TRACE"] == "1")
    self.session = OpaquePointer(session)
    api.prepareVideo(self.session, preferNativeYuv: preferNativeYuv)
    self.api = api
    self.flutterView = flutterView
    view.wantsLayer = true
    view.layer = layer
    view.isHidden = true
    layer.videoGravity = .resize
    layer.backgroundColor = NSColor.black.cgColor
    layer.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]
    container.addSubview(view, positioned: .below, relativeTo: flutterRoot)
    flutterView.window?.makeFirstResponder(flutterView)
  }
  public func setRect(_ rect: CGRect, source: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) {
    guard let flutterView, let container = view.superview else { return }
    view.frame = flutterView.convert(rect, to: container)
    view.isHidden = rect.isEmpty
    func unit(_ value: CGFloat) -> CGFloat { min(max(value, 0), 1) }
    // CALayer contentsRect is unit coordinates with a bottom-left origin.
    var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    if !source.isNull && !source.isInfinite && !source.isEmpty
      && [source.minX, source.minY, source.width, source.height].allSatisfy(\.isFinite)
    {
      crop = CGRect(
        x: unit(source.minX), y: unit(1 - source.maxY),
        width: unit(source.width), height: unit(source.height))
    }
    layer.contentsRect = crop.width < 0.001 || crop.height < 0.001
      ? CGRect(x: 0, y: 0, width: 1, height: 1)
      : crop
    if tracing {
      NSLog(
        "[latency/macos-direct] rect=%@ native=%@ layer=%@ crop=%@", NSStringFromRect(rect),
        NSStringFromRect(view.frame), NSStringFromRect(layer.frame), NSStringFromRect(layer.contentsRect))
    }
  }
  public func receive() {
    guard !stopped else { return }
    retry?.cancel()
    retry = nil
    var update = RdpGraphicsUpdate()
    let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000
    while true {
      // Bound the deferred Core Image graph as well as the decoder and display
      // pools. If the GPU retains every buffer, pause consumption, never reuse it.
      if let surface = fold {
        guard surface.snapshot(context: { self.context }) != nil else {
          scheduleRetry()
          return
        }
        fold = nil
      }
      guard let lease = withUnsafeMutablePointer(to: &update, { api.take(session, $0) }) else { break }
      let u = update
      var transferred = false
      defer { if !transferred { api.release(lease) } }
      if u.kind == 1 {
        pendingOutputs.removeValue(forKey: u.surface)
        if outputs.removeValue(forKey: u.surface) != nil { outputDirty = true }
        surfaces[u.surface] = RdpDirectSurface(
          generation: u.generation, width: Int(u.width), height: Int(u.height))
        continue
      }
      guard let surface = surfaces[u.surface], surface.generation == u.generation else { continue }
      let rect = CGRect(
        x: Int(u.x), y: Int(u.y), width: Int(u.rect_width), height: Int(u.rect_height))
      switch u.kind {
      case 2, 3:
        pendingOutputs.removeValue(forKey: u.surface)
        guard let pixels = u.pixels, u.length == u.rect_width * u.rect_height * 4 else { continue }
        let owner = api
        let data = Data(
          bytesNoCopy: UnsafeMutableRawPointer(mutating: pixels), count: Int(u.length),
          deallocator: .custom { _, _ in owner.release(lease) })
        transferred = true
        surface.pixels(data, rect: rect, alphaOnly: u.kind == 3)
      case 4:
        pendingOutputs.removeValue(forKey: u.surface)
        if let pointer = api.video(lease) {
          surface.video(
            Unmanaged<CVPixelBuffer>.fromOpaque(pointer).takeRetainedValue(), rect: rect)
        }
      case 5:
        guard u.window == 0 else { continue }
        pendingOutputs[u.surface] = RdpDirectPresentation(update: u, lease: lease, api: api)
        transferred = true
      case 6:
        surfaces.removeValue(forKey: u.surface)
        pendingOutputs.removeValue(forKey: u.surface)
        if outputs.removeValue(forKey: u.surface) != nil { outputDirty = true }
      default: break
      }
      if surface.operations >= 64 { fold = surface }
      if DispatchTime.now().uptimeNanoseconds >= deadline {
        scheduleRetry()
        break
      }
    }
    present()
  }
  private func scheduleRetry() {
    guard retry == nil, !stopped else { return }
    let task = DispatchWorkItem { [weak self] in self?.receive() }
    retry = task
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(2), execute: task)
  }
  private func present() {
    // Only a PRESENT makes a surface eligible. A later partial update invalidates
    // it; already displayed outputs retain their immutable, complete pictures.
    for (id, presentation) in pendingOutputs {
      let u = presentation.update
      guard presentation.current else { pendingOutputs.removeValue(forKey: id); continue }
      guard let surface = surfaces[id], surface.generation == u.generation else { continue }
      guard let buffer = surface.snapshot(context: { self.context }) else {
        scheduleRetry()
        continue
      }
      guard presentation.current else { pendingOutputs.removeValue(forKey: id); continue }
      outputs[id] = (presentation, buffer)
      outputDirty = true
      pendingOutputs.removeValue(forKey: id)
    }
    for (id, output) in outputs where !output.0.current {
      outputs.removeValue(forKey: id); outputDirty = true
    }
    guard outputDirty else { return }
    guard let latest = outputs.values.map({ $0.0.update }).max(by: { $0.published_ns < $1.published_ns }),
      latest.output_width > 0, latest.output_height > 0
    else {
      renderer.flush()
      outputDirty = false
      return
    }
    serial = latest.serial
    published = latest.published_ns
    if outputs.count == 1, let (_, buffer) = outputs[latest.surface],
      CVPixelBufferGetWidth(buffer) == latest.width,
      CVPixelBufferGetHeight(buffer) == latest.height,
      latest.x == 0, latest.y == 0, latest.width == latest.output_width,
      latest.height == latest.output_height,
      latest.rect_width == 0 || latest.rect_width == latest.width,
      latest.rect_height == 0 || latest.rect_height == latest.height
    {
      outputDirty = false
      display(buffer, serial: serial, published: published, presentations: outputs.values.map { $0.0 })
      return
    }
    let width = Int(latest.output_width)
    let height = Int(latest.output_height)
    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    guard let buffer = outputPool.next(width: width, height: height) else {
      scheduleRetry()
      return
    }
    var image = CIImage(color: .black).cropped(to: bounds)
    for (presentation, sourceBuffer) in outputs.sorted(by: { $0.key < $1.key }).map({ $0.value }) {
      let u = presentation.update
      guard u.width > 0, u.height > 0 else { continue }
      let sourceHeight = CVPixelBufferGetHeight(sourceBuffer)
      let w = u.rect_width > 0 ? u.rect_width : u.width
      let h = u.rect_height > 0 ? u.rect_height : u.height
      let source = CIImage(cvPixelBuffer: sourceBuffer).cropped(
        to: CGRect(
          x: 0, y: sourceHeight - Int(u.height), width: Int(u.width), height: Int(u.height))
      )
      .transformed(
        by: CGAffineTransform(translationX: 0, y: -CGFloat(sourceHeight - Int(u.height)))
      )
      .transformed(
        by: CGAffineTransform(
          scaleX: CGFloat(w) / CGFloat(u.width), y: CGFloat(h) / CGFloat(u.height))
      )
      .transformed(
        by: CGAffineTransform(translationX: CGFloat(u.x), y: CGFloat(height) - CGFloat(u.y + h)))
      image = source.composited(over: image)
    }
    context.render(
      image, to: buffer, bounds: bounds, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    outputDirty = false
    display(buffer, serial: serial, published: published, presentations: outputs.values.map { $0.0 })
  }
  public func display(_ buffer: CVPixelBuffer, serial: UInt64, published: UInt64, presentations: [RdpDirectPresentation] = []) {
    guard !stopped, presentations.allSatisfy({ $0.current }) else { return }
    if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: buffer) {
      guard
        CMVideoFormatDescriptionCreateForImageBuffer(
          allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format) == noErr
      else { return }
    }
    var timing = CMSampleTimingInfo(
      duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
      decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    guard
      CMSampleBufferCreateReadyWithImageBuffer(
        allocator: nil, imageBuffer: buffer, formatDescription: format!, sampleTiming: &timing,
        sampleBufferOut: &sample) == noErr,
      let sample
    else { return }
    let attachments =
      CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)! as NSArray
    let attachment = attachments[0] as! NSMutableDictionary
    attachment[kCMSampleAttachmentKey_DisplayImmediately] = true
    // At most one complete frame waits for the display layer. Never queue old
    // desktop pictures behind a slow display, and never drop decoder deltas.
    pending = sample
    pendingPresentations = presentations
    self.serial = serial
    self.published = published
    if #available(macOS 14.0, *) {
      if layer.sampleBufferRenderer.status == .failed { renderer.flush() }
    } else if layer.status == .failed {
      renderer.flush()
    }
    if renderer.isReadyForMoreMediaData {
      enqueue(serial: serial, published: published)
    } else if !requesting {
      requesting = true
      renderer.requestMediaDataWhenReady(on: .main) { [weak self] in
        guard let self else { return }
        self.renderer.stopRequestingMediaData()
        self.requesting = false
        if !self.stopped { self.enqueue(serial: self.serial, published: self.published) }
      }
    }
  }
  private func enqueue(serial: UInt64, published: UInt64) {
    guard let sample = pending, renderer.isReadyForMoreMediaData else { return }
    pending = nil
    let current = pendingPresentations.allSatisfy { $0.current }
    pendingPresentations.removeAll()
    guard !stopped, current else { return }
    renderer.enqueue(sample)
    submitted = sample
    submittedSerial = serial
    submittedFrames += 1
    if tracing {
      var now = timespec()
      clock_gettime(CLOCK_UPTIME_RAW, &now)
      let ns = UInt64(now.tv_sec) * 1_000_000_000 + UInt64(now.tv_nsec)
      NSLog(
        "[latency/macos-direct] submitted serial=%llu published_ns=%llu ready_ns=%llu", serial,
        published, ns)
    }
  }
  // Read the immutable picture handed to the display layer. This is an
  // on-demand agent readback, never part of the presentation hot path.
  public func frame() -> [String: Any]? {
    guard let sample = submitted, let buffer = CMSampleBufferGetImageBuffer(sample),
      let png = context.pngRepresentation(of: CIImage(cvPixelBuffer: buffer), format: .RGBA8,
        colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [:]) else { return nil }
    return ["source": "nativeSubmitted", "serial": submittedSerial, "frames": submittedFrames,
      "width": CVPixelBufferGetWidth(buffer), "height": CVPixelBufferGetHeight(buffer), "png": png]
  }
  public func stop() {
    guard !stopped else { return }
    stopped = true
    api.stop(session)
    retry?.cancel()
    retry = nil
    fold = nil
    renderer.stopRequestingMediaData()
    if #available(macOS 14.0, *) {
      layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    } else {
      layer.flushAndRemoveImage()
    }
    pending = nil
    pendingPresentations.removeAll()
    submitted = nil
    pendingOutputs.removeAll()
    outputs.removeAll()
    surfaces.removeAll()
    view.removeFromSuperview()
  }
  deinit { stop() }
}
#endif
