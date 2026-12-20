import 'host_capabilities.dart';

enum SessionClipboardAvailability {
  disconnected,
  unknown,
  unavailable,
  available,
}

/// Saved discovery is a fallback; a negotiated value belongs to one connection.
/// All in-session controls use this projection, never a second UI-side merge.
class SessionCapabilities {
  HostCapabilities _advertised = const HostCapabilities();
  bool? negotiatedClipboard;

  HostCapabilities get advertised => _advertised;
  bool? get clipboardAvailable =>
      negotiatedClipboard ?? _advertised.clipboardSync;

  SessionClipboardAvailability clipboardAvailability({
    required bool connected,
  }) {
    if (!connected) return SessionClipboardAvailability.disconnected;
    return switch (clipboardAvailable) {
      true => SessionClipboardAvailability.available,
      false => SessionClipboardAvailability.unavailable,
      null => SessionClipboardAvailability.unknown,
    };
  }

  void configure(HostCapabilities advertised) {
    _advertised = advertised;
    resetNegotiation();
  }

  void resetNegotiation() => negotiatedClipboard = null;

  HostCapabilities resolve({
    required bool connected,
    required bool displayControl,
    required bool videoBitrateControl,
    required bool streamSizeControl,
  }) {
    if (!connected) {
      return const HostCapabilities(
        desktopSize: false,
        desktopScale: false,
        desktopHiDpi: false,
        clipboardSync: false,
        videoBitrate: false,
        streamSize: false,
        frameRate: false,
        atomicScene: false,
      );
    }
    return _advertised.forSession(
      displayControl: displayControl,
      videoBitrateControl: videoBitrateControl,
      streamSizeControl: streamSizeControl,
      clipboardControl: clipboardAvailable,
    );
  }
}
