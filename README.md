# remote_surface_kit

Reusable RemoteSurface RDP session engine, Flutter desktop view, and the macOS and iOS presentation plugin (`RdpTexturePlugin`; on macOS also `RdpDirectPresenter`, `RdpDesktopContainer`, `RdpSessionActivity`).

It comes from RemoteSurface (`packages/remote_surface_kit` up to RemoteSurface commit `b580591`, with its history). RemoteSurface itself, including the native engine, is not public.

## Use

```yaml
dependencies:
  remote_surface_kit:
    git:
      url: https://github.com/kevinzhow/RemoteSurfaceKit
      ref: <commit>
```

## Status

- Dart/FFI engine and `SessionView` widget are extracted and shared with `RemoteSurface`.
- The Flutter plugin for both Apple platforms is one Swift source tree in `darwin/` (`sharedDarwinSource`). It owns the `remote_surface/texture` channel: Flutter textures on both, and on macOS the `AVSampleBufferDisplayLayer` direct presenter below Flutter. iOS presents through Flutter only (the shared compositor when the app enables Flutter GPU, otherwise the compatibility texture).
- Linux, Windows, and Android still register the matching `remote_surface/texture` channel inside the host app runners until moved on those build hosts.
- The native engine is not in this repository. The package loads `librdpbridge` (and the libraries it loads: FreeRDP, OpenSSL, FFmpeg or OpenH264, Opus) at run time, and the embedding app supplies it; the plugin never builds it. Without it the package still builds and its tests run; only opening a session fails. The engine is built by RemoteSurface's `native/build-*.sh` at the commit this package's bindings come from (`b580591` so far):
  - macOS: `librdpbridge.dylib` and its runtime manifest, in the app bundle's `Frameworks/`, or configured via `RdpBindings.configure(libraryPath: ...)`.
  - iOS: one xcframework per library (`rdpbridge.framework` and the libraries it loads, iOS 18 or later), copied into `Runner.app/Frameworks` by an app build phase. The app's deployment target has to be 18.0 as well.

## Licence

MIT, see [LICENSE](LICENSE).
