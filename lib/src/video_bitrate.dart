import 'dart:async';

import 'package:flutter/foundation.dart';

import 'session_settings.dart';

/// The saved request and the authenticated Host acknowledgement are separate.
/// Both desktop and RemoteApp use this state machine over their session channel.
class VideoBitrateControl extends ChangeNotifier {
  VideoBitrateControl(this.send);

  final bool Function(Map<String, Object?>) send;
  bool supported = false;
  int requestedKbps = 0;
  int? appliedKbps;
  String error = '';
  int _revision = 0;
  Timer? _timeout;
  bool get pending => _timeout != null;

  Map<String, Object?> get status => {
    'supported': supported,
    'requestedKbps': requestedKbps,
    'appliedKbps': appliedKbps,
    'pending': pending,
    'error': error,
  };

  String get description {
    if (!supported) return 'This Host does not offer video bitrate control.';
    if (error.isNotEmpty) return error;
    if (pending) {
      return 'Waiting for Host to apply ${describeVideoBitrate(requestedKbps)}…';
    }
    return appliedKbps == null
        ? 'Waiting for Host confirmation.'
        : 'Host target: ${describeVideoBitrate(appliedKbps!)}. Still regions use lossless updates.';
  }

  void reset([int kbps = 0]) {
    _timeout?.cancel();
    _timeout = null;
    _revision++;
    supported = false;
    requestedKbps = normalizeVideoBitrate(kbps);
    appliedKbps = null;
    error = '';
  }

  void set(int kbps) {
    if (normalizeVideoBitrate(kbps) != kbps) {
      throw ArgumentError('bitrateKbps: 0 (automatic) or 1000–100000');
    }
    if (!supported) {
      throw UnsupportedError('Host does not offer video bitrate control');
    }
    requestedKbps = kbps;
    _apply();
  }

  bool receive(Map<dynamic, dynamic> message) {
    final value = message['videoBitrate'];
    if (value is! Map || value['supported'] != true) return false;
    final revision = value['revision'];
    if (revision != null && revision != _revision) return true;
    if (revision == null && supported) return true;
    final target = value['targetKbps'];
    if (target is! int || normalizeVideoBitrate(target) != target) return true;
    supported = true;
    _timeout?.cancel();
    _timeout = null;
    appliedKbps = target;
    error = value['ok'] == false
        ? '${value['error'] ?? 'Host rejected video bitrate.'}'
        : '';
    if (revision == null && requestedKbps != appliedKbps) {
      _apply();
    } else {
      notifyListeners();
    }
    return true;
  }

  void _apply() {
    _timeout?.cancel();
    _timeout = null;
    error = '';
    if (!_send()) {
      error = 'Video bitrate could not reach the Host.';
    } else {
      _timeout = Timer(const Duration(seconds: 5), () {
        _timeout = null;
        error = 'Host did not confirm video bitrate. Reconnect to retry.';
        notifyListeners();
      });
    }
    notifyListeners();
  }

  /// Asks the Host to confirm the bitrate it already has, and calls
  /// [onSilent] if no answer comes within [timeout]. The request changes
  /// nothing, and the answer is the point: it is the cheapest round trip the
  /// session channel offers, so it is what tells a session coming back from
  /// the background whether its socket is still a socket -- a dead one
  /// answers nothing, and waiting for the transport to notice takes ten
  /// seconds the user spends looking at a stale desk.
  void probe({required Duration timeout, required void Function() onSilent}) {
    _timeout?.cancel();
    _timeout = null;
    if (!_send()) {
      onSilent();
      return;
    }
    _timeout = Timer(timeout, () {
      _timeout = null;
      onSilent();
    });
  }

  bool _send() => send({
    'command': 'videoBitrate',
    'bitrateKbps': requestedKbps,
    'revision': ++_revision,
  });

  @override
  void dispose() {
    _timeout?.cancel();
    super.dispose();
  }
}
