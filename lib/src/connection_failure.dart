/// A failed connection explained in terms of what the user can do about it.
///
/// The bridge reports FreeRDP's error as `connect failed: 0x00020014` or
/// `disconnected: ERRCONNECT_LOGON_FAILURE [0x00020014]`. Neither tells a
/// person whether to fix the address, the password, or wait. The code does,
/// so it is decoded here and the raw form kept for a bug report.
class ConnectionFailure {
  const ConnectionFailure({
    required this.title,
    required this.detail,
    this.canReconnectAutomatically = false,
    this.codeName,
    this.codeHex,
    this.savedFingerprint,
    this.presentedFingerprint,
  });

  /// Set only for [ConnectionFailure.identityChanged]: the certificate this
  /// device trusted and the one the Host presented instead, as SHA-256.
  final String? savedFingerprint;
  final String? presentedFingerprint;

  /// One line naming what went wrong, with the host in it.
  final String title;

  /// What that means and, where there is one, what to change.
  final String detail;

  /// Only network/startup failures can retry without overriding a server's
  /// explicit logout, local disconnect, or authentication policy.
  final bool canReconnectAutomatically;

  /// FreeRDP's name for the code, such as `ERRCONNECT_LOGON_FAILURE`, when
  /// it is one this client knows.
  final String? codeName;

  /// The code as `0x00020014`, or null when the failure did not come with one.
  final String? codeHex;

  /// Both parts joined for a bug report; null without a code.
  String? get code => switch ((codeName, codeHex)) {
    (final name?, final hex?) => '$name · $hex',
    (null, final hex?) => hex,
    _ => null,
  };

  /// Eight digits is FreeRDP's own form (`0x0002000D`); the native worker once
  /// wrote the code unpadded (`0x2000d`), and a code that does not match here
  /// is a failure the Dock will not retry, so both forms are read.
  static final _hex = RegExp(r'0x([0-9A-Fa-f]{1,8})');

  /// The Host presented another certificate than the one this device saved
  /// the first time it connected. The connection was refused during the TLS
  /// handshake, so nothing was signed in to; whoever answered may not be the
  /// computer the user meant. Never retried on its own.
  factory ConnectionFailure.identityChanged(
    String host, {
    required String saved,
    required String presented,
  }) => ConnectionFailure(
    title: 'The identity of $host has changed',
    detail:
        'It presented a different certificate from the one saved when this '
        'device first connected. Someone may be impersonating it, or it was '
        'reinstalled. Your password was not sent. Trust the new certificate '
        'only if you know why it changed.',
    savedFingerprint: saved,
    presentedFingerprint: presented,
  );

  /// The connection was open and then closed without an error from FreeRDP.
  factory ConnectionFailure.lost(String host) => ConnectionFailure(
    title: 'Connection to $host was lost',
    canReconnectAutomatically: true,
    detail:
        'The server closed the connection. Your session on it may still '
        'be running.',
  );

  factory ConnectionFailure.describe(
    String raw, {
    required String host,
    required int port,
    required String username,
  }) {
    final match = _hex.firstMatch(raw);
    if (match == null) {
      if (raw.trim().isEmpty) return ConnectionFailure.lost(host);
      return ConnectionFailure(title: 'Couldn’t connect to $host', detail: raw);
    }
    final value = int.parse(match.group(1)!, radix: 16);
    final klass = value >> 16;
    final type = value & 0xFFFF;
    final who = username.isEmpty ? 'this user' : username;
    final hex = '0x${value.toRadixString(16).padLeft(8, '0').toUpperCase()}';

    _Reason? reason;
    String? name;
    if (klass == 2) {
      name = _connectNames[type];
      reason = switch (type) {
        0x04 || 0x05 => _Reason(
          'Couldn’t find $host',
          'The name did not resolve. Check the address and that this device '
              'is on the right network.',
        ),
        // A refused port surfaces as a transport failure, not a connect one.
        0x06 || 0x0D => _Reason(
          'Couldn’t reach $host',
          'Nothing answered on port $port. Check that the machine is on and '
              'that its RDP server is running.',
        ),
        0x07 => _Reason(
          'The server refused the connection',
          '$host answered but did not accept the RDP handshake.',
        ),
        0x08 => _Reason(
          'Couldn’t secure the connection',
          'TLS negotiation with $host failed.',
        ),
        0x0C || 0x1E => _Reason(
          'Couldn’t agree on a security protocol',
          '$host did not accept any of the security methods this client '
              'offers.',
        ),
        0x09 || 0x14 || 0x15 => _Reason(
          'Couldn’t sign in to $host',
          'The server rejected the username or password for $who.',
        ),
        0x0A || 0x16 || 0x1A => _Reason(
          'Access denied',
          '$who is not allowed to sign in remotely on $host.',
        ),
        0x0B => _Reason(
          'Connection cancelled',
          'The connection to $host was cancelled before it completed.',
        ),
        0x0E || 0x0F || 0x13 => _Reason(
          'Password needs changing',
          'The password for $who has expired on $host. Change it on the '
              'machine itself, then connect again.',
        ),
        0x12 => _Reason('Account disabled', '$who is disabled on $host.'),
        0x18 => _Reason(
          'Account locked out',
          '$who is locked out on $host. Wait, or unlock it on the machine.',
        ),
        0x19 => _Reason('Account expired', '$who has expired on $host.'),
        0x1B => _Reason(
          'Credentials required',
          '$host needs a username and password.',
        ),
        0x1C => _Reason(
          'The server stopped responding',
          '$host did not finish setting up the session in time.',
        ),
        0x1D => _Reason(
          'The machine is still starting',
          '$host is booting. Try again in a moment.',
        ),
        0x03 => _Reason(
          'Couldn’t finish connecting to $host',
          'The server accepted the sign-in but the session could not be set '
              'up.',
        ),
        _ => null,
      };
    } else if (klass == 1) {
      name = _infoNames[type];
      reason = switch (type) {
        0x01 || 0x0B => _Reason(
          'Disconnected by the server',
          'An administrator or the server itself ended the connection.',
        ),
        0x02 ||
        0x0C => _Reason('Signed out', 'The session on $host was logged off.'),
        0x03 => _Reason(
          'Disconnected after being idle',
          '$host ended the session because nothing happened for a while.',
        ),
        0x04 => _Reason(
          'Sign-in timed out',
          '$host gave up waiting for the sign-in to complete.',
        ),
        0x05 => _Reason(
          'Another client took over',
          'Someone else connected to the same session on $host.',
        ),
        0x07 => _Reason(
          'The server denied the connection',
          '$host is not accepting remote sessions right now.',
        ),
        0x09 => _Reason(
          'Access denied',
          '$who does not have permission to use $host remotely.',
        ),
        0x0A => _Reason('Sign in again', '$host asked for fresh credentials.'),
        >= 0x100 && <= 0x10A => _Reason(
          'Licensing failed',
          '$host could not license the session.',
        ),
        _ => null,
      };
    }

    return ConnectionFailure(
      title: reason?.title ?? 'Couldn’t connect to $host',
      detail: reason?.detail ?? raw,
      codeName: name,
      codeHex: hex,
      canReconnectAutomatically:
          klass == 2 && {0x04, 0x05, 0x06, 0x0D, 0x1C, 0x1D}.contains(type),
    );
  }

  static const _connectNames = <int, String>{
    0x01: 'ERRCONNECT_PRE_CONNECT_FAILED',
    0x02: 'ERRCONNECT_CONNECT_UNDEFINED',
    0x03: 'ERRCONNECT_POST_CONNECT_FAILED',
    0x04: 'ERRCONNECT_DNS_ERROR',
    0x05: 'ERRCONNECT_DNS_NAME_NOT_FOUND',
    0x06: 'ERRCONNECT_CONNECT_FAILED',
    0x07: 'ERRCONNECT_MCS_CONNECT_INITIAL_ERROR',
    0x08: 'ERRCONNECT_TLS_CONNECT_FAILED',
    0x09: 'ERRCONNECT_AUTHENTICATION_FAILED',
    0x0A: 'ERRCONNECT_INSUFFICIENT_PRIVILEGES',
    0x0B: 'ERRCONNECT_CONNECT_CANCELLED',
    0x0C: 'ERRCONNECT_SECURITY_NEGO_CONNECT_FAILED',
    0x0D: 'ERRCONNECT_CONNECT_TRANSPORT_FAILED',
    0x0E: 'ERRCONNECT_PASSWORD_EXPIRED',
    0x0F: 'ERRCONNECT_PASSWORD_CERTAINLY_EXPIRED',
    0x10: 'ERRCONNECT_CLIENT_REVOKED',
    0x11: 'ERRCONNECT_KDC_UNREACHABLE',
    0x12: 'ERRCONNECT_ACCOUNT_DISABLED',
    0x13: 'ERRCONNECT_PASSWORD_MUST_CHANGE',
    0x14: 'ERRCONNECT_LOGON_FAILURE',
    0x15: 'ERRCONNECT_WRONG_PASSWORD',
    0x16: 'ERRCONNECT_ACCESS_DENIED',
    0x17: 'ERRCONNECT_ACCOUNT_RESTRICTION',
    0x18: 'ERRCONNECT_ACCOUNT_LOCKED_OUT',
    0x19: 'ERRCONNECT_ACCOUNT_EXPIRED',
    0x1A: 'ERRCONNECT_LOGON_TYPE_NOT_GRANTED',
    0x1B: 'ERRCONNECT_NO_OR_MISSING_CREDENTIALS',
    0x1C: 'ERRCONNECT_ACTIVATION_TIMEOUT',
    0x1D: 'ERRCONNECT_TARGET_BOOTING',
    0x1E: 'ERRCONNECT_HYBRID_REQUIRED_BY_SERVER',
  };

  static const _infoNames = <int, String>{
    0x01: 'ERRINFO_RPC_INITIATED_DISCONNECT',
    0x02: 'ERRINFO_RPC_INITIATED_LOGOFF',
    0x03: 'ERRINFO_IDLE_TIMEOUT',
    0x04: 'ERRINFO_LOGON_TIMEOUT',
    0x05: 'ERRINFO_DISCONNECTED_BY_OTHER_CONNECTION',
    0x06: 'ERRINFO_OUT_OF_MEMORY',
    0x07: 'ERRINFO_SERVER_DENIED_CONNECTION',
    0x09: 'ERRINFO_SERVER_INSUFFICIENT_PRIVILEGES',
    0x0A: 'ERRINFO_SERVER_FRESH_CREDENTIALS_REQUIRED',
    0x0B: 'ERRINFO_RPC_INITIATED_DISCONNECT_BY_USER',
    0x0C: 'ERRINFO_LOGOFF_BY_USER',
    0x100: 'ERRINFO_LICENSE_INTERNAL',
    0x101: 'ERRINFO_LICENSE_NO_LICENSE_SERVER',
    0x102: 'ERRINFO_LICENSE_NO_LICENSE',
    0x10A: 'ERRINFO_LICENSE_NO_REMOTE_CONNECTIONS',
  };
}

class _Reason {
  const _Reason(this.title, this.detail);
  final String title;
  final String detail;
}
