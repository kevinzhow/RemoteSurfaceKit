# remote_surface_kit

Reusable RemoteSurface RDP session engine, Flutter desktop view, and the macOS and iOS presentation plugin (`RdpTexturePlugin`; on macOS also `RdpDirectPresenter`, `RdpDesktopContainer`, `RdpSessionActivity`).

## Status

- Dart/FFI engine and `SessionView` widget are extracted and shared with `RemoteSurface`.
- The Flutter plugin for both Apple platforms is one Swift source tree in `darwin/` (`sharedDarwinSource`). It owns the `remote_surface/texture` channel: Flutter textures on both, and on macOS the `AVSampleBufferDisplayLayer` direct presenter below Flutter. iOS presents through Flutter only (the shared compositor when the app enables Flutter GPU, otherwise the compatibility texture).
- Linux, Windows, and Android still register the matching `remote_surface/texture` channel inside the host app runners until moved on those build hosts.
- Prebuilt native libraries are supplied by the embedding app, never built by the plugin:
  - macOS: `librdpbridge.dylib` and the runtime manifest from `native/build-macos.sh`, in the app bundle's `Frameworks/`, or configured via `RdpBindings.configure(libraryPath: ...)`.
  - iOS: the xcframeworks from `native/build-ios.sh` (`rdpbridge.framework` and the libraries it loads, iOS 18 or later), copied into `Runner.app/Frameworks` by an app build phase such as RemoteSurface's `ios/embed-native.sh`. The app's deployment target has to be 18.0 as well.
