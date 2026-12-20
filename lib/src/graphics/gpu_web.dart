/// The shape of Flutter GPU, for the web alone.
///
/// The widget previewer compiles the package for the browser, where
/// `flutter_gpu` cannot exist; this gives the compositor the names it uses
/// so the build goes through. Nothing here is ever called: no preview shows
/// a session, and a session on the web is not a thing. Every member throws
/// so that a use is a loud error rather than a blank picture.
library;

import 'dart:typed_data';
import 'dart:ui' as ui;

Never _unavailable() =>
    throw UnsupportedError('Flutter GPU is not available on the web');

enum StorageMode { hostVisible, devicePrivate, deviceTransient }

class DeviceBuffer {
  bool overwrite(ByteData bytes, {int destinationOffsetInBytes = 0}) =>
      _unavailable();
  void flush({int offsetInBytes = 0, int lengthInBytes = -1}) => _unavailable();
}

class Texture {
  ui.Image asImage() => _unavailable();
}

class BufferView {
  const BufferView(
    this.buffer, {
    required this.offsetInBytes,
    required this.lengthInBytes,
  });
  final DeviceBuffer buffer;
  final int offsetInBytes, lengthInBytes;
}

class TextureRegion {
  const TextureRegion(
    this.texture, {
    this.x = 0,
    this.y = 0,
    this.width = 0,
    this.height = 0,
  });
  final Texture texture;
  final int x, y, width, height;
}

class CommandBuffer {
  void copyBufferToTexture(BufferView source, TextureRegion destination) =>
      _unavailable();
  void submit({void Function(bool success)? completionCallback}) =>
      _unavailable();
}

class GpuContext {
  DeviceBuffer createDeviceBuffer(StorageMode mode, int size) => _unavailable();
  Texture createTexture(
    StorageMode mode,
    int width,
    int height, {
    bool enableRenderTargetUsage = true,
    bool enableShaderReadUsage = true,
  }) => _unavailable();
  CommandBuffer createCommandBuffer() => _unavailable();
}

GpuContext get gpuContext => _unavailable();
