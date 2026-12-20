# remote_surface_kit

Reusable RemoteSurface RDP session engine, Flutter desktop view, and macOS presentation plugin (`RdpTexturePlugin`, `RdpDirectPresenter`, `RdpDesktopContainer`, `RdpSessionActivity`).

## Status

- Dart/FFI engine and `SessionView` widget are extracted and shared with `RemoteSurface`.
- macOS Flutter plugin (`macos/`) owns the `remote_surface/texture` channel and `AVSampleBufferDisplayLayer` direct presenter.
- Linux, Windows, and Android still register the matching `remote_surface/texture` channel inside the host app runners until moved on those build hosts.
- Prebuilt native libraries (`librdpbridge.dylib` and runtime manifest from `native/build-macos.sh`) are supplied by the embedding app bundle's `Frameworks/` directory, or configured via `RdpBindings.configure(libraryPath: ...)`.
