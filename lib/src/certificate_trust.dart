import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'agent/trace.dart';
import 'bindings.dart';

/// What the native session decided about the Host's TLS certificate.
///
/// Mirrors `rdp_session_certificate` and `CertificateOutcome` in
/// `native/ClientSession`, where the decision is made: a Host signs its own
/// certificate, so the client trusts it on first use and compares every later
/// one with the SHA-256 fingerprint it saved. A different certificate is
/// refused inside the TLS handshake, before the password is sent.
enum CertificateOutcome {
  /// Nothing presented yet.
  pending,

  /// Nothing was pinned: accepted, and the caller saves the fingerprint.
  firstUse,

  /// The pinned certificate.
  matched,

  /// Another certificate than the pinned one; the connection was refused.
  changed,

  /// Accepted without comparing, for a test fixture's explicit flag.
  unchecked,

  /// Could not be fingerprinted; refused.
  unreadable,
}

/// One certificate decision, with the fingerprint it was made from and the
/// one it was compared against.
class CertificateCheck {
  const CertificateCheck({
    required this.outcome,
    required this.presented,
    this.pinned,
  });

  final CertificateOutcome outcome;

  /// `AB:CD:…`, SHA-256 over the certificate the Host presented.
  final String presented;

  /// What this device trusted for the Host, or null on first use.
  final String? pinned;

  Map<String, Object?> toJson() => {
    'outcome': outcome.name,
    'presented': presented,
    'pinned': ?pinned,
  };
}

/// The fingerprint in the form the native side and the hosts file use --
/// uppercase hex pairs joined by colons, as `openssl x509 -fingerprint
/// -sha256` prints it -- or null when [text] is not a SHA-256 fingerprint.
/// The native side applies the same rule; this lets a page or an agent
/// argument be refused before a connection is made.
String? canonicalFingerprint(String text) {
  var body = text.trim();
  for (final prefix in ['sha256 fingerprint=', 'sha256:']) {
    if (body.toLowerCase().startsWith(prefix)) {
      body = body.substring(prefix.length);
    }
  }
  final hex = body.replaceAll(RegExp(r'[: ]'), '');
  if (!RegExp(r'^[0-9A-Fa-f]{64}$').hasMatch(hex)) return null;
  final upper = hex.toUpperCase();
  return [for (var i = 0; i < 64; i += 2) upper.substring(i, i + 2)].join(':');
}

/// Reads and pins certificates on a native session handle.
class CertificateBindings {
  CertificateBindings(DynamicLibrary library)
    : _pin = library
          .lookupFunction<
            Int32 Function(Pointer<RdpSession>, Pointer<Utf8>),
            int Function(Pointer<RdpSession>, Pointer<Utf8>)
          >('rdp_session_pin_certificate'),
      _read = library
          .lookupFunction<
            Int32 Function(Pointer<RdpSession>, Pointer<Utf8>, Size),
            int Function(Pointer<RdpSession>, Pointer<Utf8>, int)
          >('rdp_session_certificate');

  final int Function(Pointer<RdpSession>, Pointer<Utf8>) _pin;
  final int Function(Pointer<RdpSession>, Pointer<Utf8>, int) _read;

  /// Pins [fingerprint] before connecting; null pins nothing (first use).
  /// False means the handle refused it and must not be connected.
  bool pin(Pointer<RdpSession> session, String? fingerprint) {
    if (fingerprint == null || fingerprint.isEmpty) {
      return _pin(session, nullptr) == 1;
    }
    final text = fingerprint.toNativeUtf8();
    try {
      return _pin(session, text) == 1;
    } finally {
      calloc.free(text);
    }
  }

  /// The decision so far; null while nothing has been presented.
  CertificateCheck? read(Pointer<RdpSession> session, {String? pinned}) {
    final buffer = calloc<Uint8>(128);
    try {
      final raw = _read(session, buffer.cast(), 128);
      if (raw <= 0 || raw >= CertificateOutcome.values.length) return null;
      return CertificateCheck(
        outcome: CertificateOutcome.values[raw],
        presented: buffer.cast<Utf8>().toDartString(),
        pinned: pinned,
      );
    } finally {
      calloc.free(buffer);
    }
  }
}

/// Records a trust decision where an agent can read it back: `rsctl trace
/// --types certificate`. [decision] is what happened -- `firstUse`,
/// `matched`, `changed`, `trusted` (the user accepted a changed certificate)
/// or `declined` -- and [host]/[port] say for which saved Host.
void traceCertificate(
  String decision, {
  required String host,
  required int port,
  String? presented,
  String? pinned,
  String? source,
}) => AgentTrace.log('certificate.$decision', {
  'host': host,
  'port': port,
  'presented': ?presented,
  'pinned': ?pinned,
  'source': ?source,
});
