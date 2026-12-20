import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

// Flutter GPU, or its shape on the web, where the widget previewer builds
// this package and `flutter_gpu` cannot be compiled (see gpu_web.dart).
import 'gpu_native.dart' if (dart.library.js_interop) 'gpu_web.dart' as gpu;

import 'frame.dart';

/// Flutter owns every graphics operation and output image. Platform code only
/// leases immutable decoder textures; no platform compositor is involved.
class FlutterSurfaceCompositor {
  FlutterSurfaceCompositor._(this.copyProgram, this.alphaProgram);

  static Future<FlutterSurfaceCompositor> create() async {
    // Resolve the context before the transport opts out of its image fallback.
    final context = gpu.gpuContext;
    final programs = await Future.wait([
      ui.FragmentProgram.fromAsset('packages/remote_surface_kit/shaders/surface_copy.frag'),
      ui.FragmentProgram.fromAsset('packages/remote_surface_kit/shaders/surface_alpha.frag'),
    ]);
    final result = FlutterSurfaceCompositor._(programs[0], programs[1]);
    result._upload = context.createDeviceBuffer(
      gpu.StorageMode.hostVisible,
      _uploadBytes,
    );
    return result;
  }

  static const _atlasSize = 4096;
  static const _uploadBytes = 8 * 1024 * 1024;
  final ui.FragmentProgram copyProgram, alphaProgram;
  late final gpu.DeviceBuffer _upload;
  gpu.Texture? _atlas;
  int _x = 0, _y = 0, _rowHeight = 0;
  final _surfaces = <int, FlutterGraphicsSurface>{};
  FlutterGraphicsSurface? _atlasOwner;

  Iterable<FlutterGraphicsSurface> get surfaces => _surfaces.values;
  FlutterGraphicsSurface? surface(int id) => _surfaces[id];

  Future<void> flushVideoUpdates() async {
    for (final surface in _surfaces.values) {
      if (surface._videoReleases.isNotEmpty) await surface.flush();
    }
  }

  void createSurface(int id, int generation, int width, int height) {
    if (_surfaces.containsKey(id)) throw StateError('Surface id is still live');
    _surfaces[id] = FlutterGraphicsSurface._(
      this,
      id,
      generation,
      width,
      height,
    );
  }

  Future<void> deleteSurface(int id, int generation) async {
    final surface = _surfaces[id];
    if (surface?.generation != generation) return;
    if (_atlasOwner == surface) await surface!.flush();
    await surface!.releaseVideos();
    _surfaces.remove(id)?.dispose();
  }

  /// One staging atlas and one upload buffer are reused across windows. Their
  /// sizes do not grow with frame rate, window resizing, or Dart GC cadence.
  Future<ui.Offset> stage(
    FlutterGraphicsSurface owner,
    ui.Rect rect,
    Uint8List pixels,
  ) async {
    if (_atlasOwner != owner) {
      await _atlasOwner?.flush();
      _atlasOwner = owner;
    }
    final width = rect.width.toInt(), height = rect.height.toInt();
    if (width > _atlasSize || height > _atlasSize) {
      throw ArgumentError('Split updates larger than the staging atlas');
    }
    if (_x + width > _atlasSize) {
      _x = 0;
      _y += _rowHeight;
      _rowHeight = 0;
    }
    if (_y + height > _atlasSize) {
      await owner.flush();
      _atlasOwner = owner;
    }
    final origin = ui.Offset(_x.toDouble(), _y.toDouble());
    _x += width;
    if (height > _rowHeight) _rowHeight = height;
    final atlas = _atlas ??= gpu.gpuContext.createTexture(
      gpu.StorageMode.devicePrivate,
      _atlasSize,
      _atlasSize,
      enableRenderTargetUsage: false,
    );
    final rowBytes = width * 4;
    final rowsPerUpload = _uploadBytes ~/ rowBytes;
    for (var y = 0; y < height; y += rowsPerUpload) {
      final rows = (height - y).clamp(1, rowsPerUpload);
      final bytes = ByteData.sublistView(
        pixels,
        y * rowBytes,
        (y + rows) * rowBytes,
      );
      if (!_upload.overwrite(bytes)) throw StateError('GPU upload failed');
      _upload.flush();
      final command = gpu.gpuContext.createCommandBuffer();
      command.copyBufferToTexture(
        gpu.BufferView(
          _upload,
          offsetInBytes: 0,
          lengthInBytes: bytes.lengthInBytes,
        ),
        gpu.TextureRegion(
          atlas,
          x: origin.dx.toInt(),
          y: origin.dy.toInt() + y,
          width: width,
          height: rows,
        ),
      );
      // Reusing a mapped upload buffer before its copy completes races the GPU.
      await complete(command);
    }
    return origin;
  }

  void _releaseAtlas(FlutterGraphicsSurface surface) {
    if (_atlasOwner == surface) {
      _atlasOwner = null;
      _x = _y = _rowHeight = 0;
    }
  }

  static Future<void> complete(gpu.CommandBuffer command) {
    final completion = Completer<void>();
    command.submit(
      completionCallback: (success) {
        if (success) {
          completion.complete();
        } else {
          completion.completeError(StateError('Flutter GPU submission failed'));
        }
      },
    );
    return completion.future;
  }

  Future<void> dispose() async {
    for (final surface in _surfaces.values) {
      await surface.releaseVideos();
      surface.dispose();
    }
    _surfaces.clear();
    _atlasOwner = null;
    _atlas = null;
  }
}

class _Update {
  const _Update(
    this.rect, {
    this.origin,
    this.texture,
    this.textureSize,
    this.alphaOnly = false,
  });
  final ui.Rect rect;
  final ui.Offset? origin;
  final int? texture;
  final ui.Size? textureSize;
  final bool alphaOnly;
}

/// Retains completed images, never a mutable texture already being displayed.
class FlutterGraphicsSurface {
  FlutterGraphicsSurface._(
    this.compositor,
    this.id,
    this.generation,
    this.width,
    this.height,
  );
  final FlutterSurfaceCompositor compositor;
  final int id, generation, width, height;
  final _updates = <_Update>[];
  final _videoReleases = <Future<void> Function()>[];
  ui.Image? _color, _alpha;
  ui.Image? _display;
  final _colorTiles = <int, ui.Image>{};
  final _alphaTiles = <int, ui.Image>{};
  final _displayTiles = <int, ui.Image>{};
  static const _tileSize = 256;
  int get _columns => (width + _tileSize - 1) ~/ _tileSize;
  bool _needsAlpha = false, _hasUI = false, _alphaDirty = false;
  int alphaSnapshots = 0, colorSnapshots = 0;

  Future<void> pixels(
    ui.Rect rect,
    Uint8List bytes, {
    required bool alphaOnly,
  }) async {
    if (_updates.length >= 128) await flush();
    final w = rect.width.toInt(), h = rect.height.toInt();
    if (bytes.length != w * h * 4 ||
        w <= 0 ||
        h <= 0 ||
        rect.left < 0 ||
        rect.top < 0 ||
        rect.right > width ||
        rect.bottom > height) {
      throw StateError('Invalid surface update');
    }
    // Very wide/tall surfaces still use the same fixed atlas. Only these rare
    // oversized updates need a tightly packed scratch tile on the Dart side.
    if (w > FlutterSurfaceCompositor._atlasSize ||
        h > FlutterSurfaceCompositor._atlasSize) {
      const size = FlutterSurfaceCompositor._atlasSize;
      for (var y = 0; y < h; y += size) {
        for (var x = 0; x < w; x += size) {
          final tw = (w - x).clamp(1, size), th = (h - y).clamp(1, size);
          final tile = Uint8List(tw * th * 4);
          for (var row = 0; row < th; ++row) {
            final start = ((y + row) * w + x) * 4;
            tile.setRange(row * tw * 4, (row + 1) * tw * 4, bytes, start);
          }
          await pixels(
            ui.Rect.fromLTWH(
              rect.left + x,
              rect.top + y,
              tw.toDouble(),
              th.toDouble(),
            ),
            tile,
            alphaOnly: alphaOnly,
          );
        }
      }
      return;
    }
    final origin = await compositor.stage(this, rect, bytes);
    for (var i = 3; i < bytes.length; i += 4) {
      if (bytes[i] != 255) {
        _needsAlpha = true;
        break;
      }
    }
    _updates.add(_Update(rect, origin: origin, alphaOnly: alphaOnly));
    _hasUI = true;
    _alphaDirty = true;
  }

  Future<void> video(
    ui.Rect rect,
    int texture,
    ui.Size textureSize,
    Future<void> Function() release,
  ) async {
    if (rect == ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble())) {
      // Full video replaces only RGB. Flatten pending coverage before retiring
      // its atlas; a later video may arrive without any new Alpha command.
      if (_hasUI && _needsAlpha) {
        final atlas = compositor._atlas!.asImage();
        try {
          final next = await _snapshot(false, atlas);
          _alpha?.dispose();
          _alpha = next;
          _clearTiles(_alphaTiles);
          await FlutterSurfaceCompositor.complete(
            gpu.gpuContext.createCommandBuffer(),
          );
        } finally {
          atlas.dispose();
        }
      }
      _updates.clear();
      _hasUI = false;
      _alphaDirty = false;
      compositor._releaseAtlas(this);
      await releaseVideos();
    }
    // Uploading a later UI update into the shared atlas must not change a UI
    // layer that precedes this video in the protocol's command order.
    if (_hasUI || _videoReleases.length >= 2) await flush();
    _updates.add(_Update(rect, texture: texture, textureSize: textureSize));
    _videoReleases.add(release);
  }

  ui.FragmentShader _copyShader(ui.Image atlas, _Update update, bool color) {
    final shader = compositor.copyProgram.fragmentShader();
    shader
      ..setFloat(0, FlutterSurfaceCompositor._atlasSize.toDouble())
      ..setFloat(1, FlutterSurfaceCompositor._atlasSize.toDouble())
      ..setFloat(2, update.origin!.dx - update.rect.left)
      ..setFloat(3, update.origin!.dy - update.rect.top)
      ..setFloat(4, color ? 1 : 0)
      ..setImageSampler(0, atlas);
    return shader;
  }

  Future<ui.Image> _snapshot(
    bool color,
    ui.Image? atlas, [
    ui.Rect? bounds,
  ]) async {
    if (color) {
      colorSnapshots++;
    } else {
      alphaSnapshots++;
    }
    final builder = ui.SceneBuilder();
    if (bounds != null) {
      builder.pushOffset(-bounds.left, -bounds.top);
    }
    final pictures = <ui.Picture>[];
    final shaders = <ui.FragmentShader>[];
    final paint = ui.Paint()
      ..blendMode = ui.BlendMode.src
      ..filterQuality = ui.FilterQuality.none;
    void picture(void Function(ui.Canvas) draw) {
      final recorder = ui.PictureRecorder();
      draw(ui.Canvas(recorder));
      final picture = recorder.endRecording();
      pictures.add(picture);
      builder.addPicture(ui.Offset.zero, picture);
    }

    final previous = color ? _color : _alpha;
    picture((canvas) {
      if (previous != null) {
        canvas.drawImage(previous, ui.Offset.zero, paint);
      } else {
        canvas.drawColor(
          color ? const ui.Color(0xff000000) : const ui.Color(0xffffffff),
          ui.BlendMode.src,
        );
      }
      for (final entry in (color ? _colorTiles : _alphaTiles).entries) {
        canvas.save();
        canvas.clipRect(_tileRect(entry.key), doAntiAlias: false);
        canvas.drawImage(
          entry.value,
          _tileSampleRect(entry.key).topLeft,
          paint,
        );
        canvas.restore();
      }
    });
    for (final update in _updates) {
      if (update.texture case final texture?) {
        if (color) {
          builder.pushClipRect(update.rect, clipBehavior: ui.Clip.hardEdge);
          builder.addTexture(
            texture,
            width: update.textureSize!.width,
            height: update.textureSize!.height,
            filterQuality: ui.FilterQuality.none,
          );
          builder.pop();
        }
      } else if (!color || !update.alphaOnly) {
        final shader = _copyShader(atlas!, update, color);
        shaders.add(shader);
        picture(
          (canvas) => canvas.drawRect(
            update.rect,
            ui.Paint()
              ..shader = shader
              ..blendMode = ui.BlendMode.src
              ..isAntiAlias = false,
          ),
        );
      }
    }
    final scene = builder.build();
    try {
      return await scene.toImage(
        bounds?.width.toInt() ?? width,
        bounds?.height.toInt() ?? height,
      );
    } finally {
      scene.dispose();
      for (final picture in pictures) {
        picture.dispose();
      }
      for (final shader in shaders) {
        shader.dispose();
      }
    }
  }

  Future<void> flush() async {
    if (_updates.isEmpty) return;
    final atlas = _hasUI ? compositor._atlas!.asImage() : null;
    try {
      final dirty = <int>{};
      for (final update in _updates) {
        // A changed edge also invalidates the adjacent tile's sampling gutter.
        // Without it fractional scaling exposes seams or stale edge pixels.
        final affected = update.rect
            .inflate(1)
            .intersect(
              ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
            );
        for (
          var y = affected.top.toInt() ~/ _tileSize;
          y < (affected.bottom.toInt() + _tileSize - 1) ~/ _tileSize;
          ++y
        ) {
          for (
            var x = affected.left.toInt() ~/ _tileSize;
            x < (affected.right.toInt() + _tileSize - 1) ~/ _tileSize;
            ++x
          ) {
            dirty.add(y * _columns + x);
          }
        }
      }
      final full =
          _color == null ||
          _videoReleases.isNotEmpty ||
          dirty.length * _tileSize * _tileSize > width * height / 3;
      if (full) {
        final next = await _snapshot(true, atlas);
        _color?.dispose();
        _color = next;
        _clearTiles(_colorTiles);
        if (_needsAlpha && (_alphaDirty || _alphaTiles.isNotEmpty)) {
          final next = await _snapshot(false, atlas);
          _alpha?.dispose();
          _alpha = next;
          _clearTiles(_alphaTiles);
        }
        final display = await _combine(_color!, _needsAlpha ? _alpha : null);
        _display?.dispose();
        _display = display;
        _clearTiles(_displayTiles);
      } else {
        for (final tile in dirty) {
          final bounds = _tileSampleRect(tile);
          final color = await _snapshot(true, atlas, bounds);
          ui.Image? alpha;
          if (_needsAlpha) alpha = await _snapshot(false, atlas, bounds);
          final display = await _combine(color, alpha);
          _colorTiles.remove(tile)?.dispose();
          _colorTiles[tile] = color;
          if (alpha != null) {
            _alphaTiles.remove(tile)?.dispose();
            _alphaTiles[tile] = alpha;
          }
          _displayTiles.remove(tile)?.dispose();
          _displayTiles[tile] = display;
        }
      }
      // Scene.toImage finishes raster submission. Waiting for this queue fence
      // also protects decoder leases and the atlas from premature reuse.
      await FlutterSurfaceCompositor.complete(
        gpu.gpuContext.createCommandBuffer(),
      );
    } finally {
      atlas?.dispose();
      _updates.clear();
      _hasUI = false;
      _alphaDirty = false;
      compositor._releaseAtlas(this);
      await releaseVideos();
    }
  }

  ui.Rect _tileRect(int tile) => ui.Rect.fromLTWH(
    (tile % _columns * _tileSize).toDouble(),
    (tile ~/ _columns * _tileSize).toDouble(),
    (width - tile % _columns * _tileSize).clamp(1, _tileSize).toDouble(),
    (height - tile ~/ _columns * _tileSize).clamp(1, _tileSize).toDouble(),
  );

  ui.Rect _tileSampleRect(int tile) => _tileRect(tile)
      .inflate(1)
      .intersect(ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()));

  void _clearTiles(Map<int, ui.Image> tiles) {
    for (final image in tiles.values) {
      image.dispose();
    }
    tiles.clear();
  }

  Future<GraphicsFrame?> presentFrame(int outputWidth, int outputHeight) async {
    await flush();
    if (_display == null) return null;
    return GraphicsFrame(
      outputWidth,
      outputHeight,
      _display,
      _displayTiles.entries.map((entry) {
        final rect = _tileRect(entry.key);
        return GraphicsTile(
          rect.topLeft,
          entry.value,
          sourceRect: rect.shift(-_tileSampleRect(entry.key).topLeft),
        );
      }),
    );
  }

  Future<ui.Image?> present(int outputWidth, int outputHeight) async {
    final frame = await presentFrame(outputWidth, outputHeight);
    if (frame == null) return null;
    try {
      return await frame.toImage();
    } finally {
      frame.dispose();
    }
  }

  Future<ui.Image> _combine(ui.Image color, ui.Image? alpha) async {
    if (alpha == null) return color.clone();
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final shader = compositor.alphaProgram.fragmentShader()
      ..setFloat(0, color.width.toDouble())
      ..setFloat(1, color.height.toDouble())
      ..setImageSampler(0, color)
      ..setImageSampler(1, alpha);
    canvas.drawRect(
      ui.Rect.fromLTWH(0, 0, color.width.toDouble(), color.height.toDouble()),
      ui.Paint()
        ..shader = shader
        ..blendMode = ui.BlendMode.src,
    );
    final picture = recorder.endRecording();
    try {
      return await picture.toImage(color.width, color.height);
    } finally {
      picture.dispose();
      shader.dispose();
    }
  }

  Future<void> releaseVideos() async {
    final releases = _videoReleases.toList();
    _videoReleases.clear();
    for (final release in releases) {
      await release();
    }
  }

  void dispose() {
    _color?.dispose();
    _alpha?.dispose();
    _color = _alpha = null;
    _display?.dispose();
    _display = null;
    _clearTiles(_colorTiles);
    _clearTiles(_alphaTiles);
    _clearTiles(_displayTiles);
    _updates.clear();
  }
}
