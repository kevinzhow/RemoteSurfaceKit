import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

class GraphicsTile {
  const GraphicsTile(this.origin, this.image, {this.sourceRect});
  final ui.Offset origin;
  final ui.Image image;
  // The surrounding pixels belong to neighbours, but are needed when the
  // final view filters across a tile boundary at fractional display scales.
  final ui.Rect? sourceRect;
}

class GraphicsLayer {
  const GraphicsLayer(this.rect, this.frame);
  final ui.Rect rect;
  final GraphicsFrame frame;
}

/// An immutable presentation snapshot. Image handles are cloned, so retiring
/// compositor tiles cannot invalidate a frame retained by a Flutter view.
class GraphicsFrame {
  GraphicsFrame(
    this.width,
    this.height,
    ui.Image? base,
    Iterable<GraphicsTile> tiles,
  ) : base = base?.clone(),
      _composed = false,
      layers = const [],
      tiles = List.unmodifiable(
        tiles.map(
          (tile) => GraphicsTile(
            tile.origin,
            tile.image.clone(),
            sourceRect: tile.sourceRect,
          ),
        ),
      );
  final int width, height;
  final ui.Image? base;
  final List<GraphicsTile> tiles;
  final List<GraphicsLayer> layers;
  final bool _composed;

  GraphicsFrame.compose(this.width, this.height, Iterable<GraphicsLayer> layers)
    : base = null,
      _composed = true,
      tiles = const [],
      layers = List.unmodifiable(
        layers.map((layer) => GraphicsLayer(layer.rect, layer.frame.clone())),
      );

  GraphicsFrame clone() => _composed
      ? GraphicsFrame.compose(width, height, layers)
      : GraphicsFrame(width, height, base, tiles);

  void paint(
    ui.Canvas canvas,
    ui.Size size, {
    ui.FilterQuality filterQuality = ui.FilterQuality.none,
  }) {
    // The pieces of a frame replace one another exactly rather than blending,
    // so they are composed with `src`. That also replaces the destination's
    // alpha, which is only safe inside a layer of the frame's own: painted
    // straight onto a shared surface, a translucent window's edge would clear
    // the pixels behind it instead of compositing over them. A frame that is
    // one whole picture needs no layer, and composes with `srcOver`.
    final composite = tiles.isNotEmpty || _composed;
    canvas.save();
    canvas.scale(size.width / width, size.height / height);
    canvas.clipRect(
      ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
      // Coverage is already in the image. Applying a fractional AA clip to
      // both a tile layer and its parent attenuates the outside edge twice.
      doAntiAlias: false,
    );
    if (composite) {
      canvas.saveLayer(
        ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
        ui.Paint(),
      );
    }
    final paint = ui.Paint()
      ..blendMode = composite ? ui.BlendMode.src : ui.BlendMode.srcOver
      ..filterQuality = filterQuality;
    if (_composed) {
      canvas.drawColor(const ui.Color(0xff000000), ui.BlendMode.src);
    }
    // The picture and the frame can be different sizes. A frame is declared
    // at the size the Host mapped this surface to, and the picture is the
    // surface's own; the two agree until an application changes shape, when
    // one of them moves a frame before the other. Drawn at its own size
    // inside a larger frame the picture would sit in a corner with the rest
    // uncovered, which is a picture that scales inward with an undefined
    // edge around it. The map says what size to show this surface at, so the
    // picture is scaled to fill and nothing is ever left out.
    final content = base;
    final scaled =
        content != null && (content.width != width || content.height != height);
    if (scaled) {
      canvas.save();
      canvas.scale(width / content.width, height / content.height);
    }
    if (content != null) canvas.drawImage(content, ui.Offset.zero, paint);
    for (final tile in tiles) {
      final source = tile.sourceRect;
      if (source == null) {
        canvas.drawImage(tile.image, tile.origin, paint);
      } else {
        canvas.save();
        canvas.clipRect(tile.origin & source.size, doAntiAlias: false);
        canvas.drawImage(tile.image, tile.origin - source.topLeft, paint);
        canvas.restore();
      }
    }
    if (scaled) canvas.restore();
    for (final layer in layers) {
      canvas.save();
      canvas.translate(layer.rect.left, layer.rect.top);
      layer.frame.paint(canvas, layer.rect.size, filterQuality: filterQuality);
      canvas.restore();
    }
    if (composite) canvas.restore();
    canvas.restore();
  }

  /// Used by pixel probes and exports; live views paint the tiles directly.
  Future<ui.Image> toImage() async {
    final recorder = ui.PictureRecorder();
    paint(ui.Canvas(recorder), ui.Size(width.toDouble(), height.toDouble()));
    final picture = recorder.endRecording();
    try {
      return await picture.toImage(width, height);
    } finally {
      picture.dispose();
    }
  }

  void dispose() {
    base?.dispose();
    for (final tile in tiles) {
      tile.image.dispose();
    }
    for (final layer in layers) {
      layer.frame.dispose();
    }
  }
}

class GraphicsFramePainter extends CustomPainter {
  const GraphicsFramePainter(this.frame);
  final GraphicsFrame frame;
  @override
  void paint(ui.Canvas canvas, ui.Size size) => frame.paint(
    canvas,
    size,
    // Copies remain pixel exact; only final display scaling is filtered, like
    // the native Texture/RawImage path. Nearest sampling loses thin UI strokes.
    filterQuality: ui.FilterQuality.medium,
  );
  @override
  bool shouldRepaint(GraphicsFramePainter oldDelegate) =>
      oldDelegate.frame != frame;
}
