import 'dart:async';

import 'package:flutter/foundation.dart';

import 'agent/trace.dart';
import 'session_settings.dart';

/// Saved preference is never evidence that the native video path is active.
class VideoTransportControl extends ChangeNotifier {
  VideoTransportControl(this.send);
  final bool Function(Map<String, Object?>) send;
  bool supported = false;
  VideoTransportMode requested = VideoTransportMode.tcp;
  String applied = 'tcp', reason = '', phase = 'tcp';
  bool pending = false;
  int _revision = 0;
  Timer? _timeout;
  Map<String, Object?> _counters = {};
  Map<String, Object?> get status => {
    ..._counters,
    'supported': supported,
    'requested': requested.name,
    'applied': applied,
    'pending': pending,
    'phase': phase,
    'reason': reason,
  };
  String get description {
    if (!supported) return 'This Host has not offered UDP video. Using TCP.';
    if (pending) return 'Switching video to ${requested.name.toUpperCase()}…';
    final loss = _counters['estimatedLossPercent'];
    final detail = applied == 'udp' && loss is num
        ? ' Estimated packet loss: ${loss.toStringAsFixed(2)}%.'
        : '';
    return 'Video: ${applied.toUpperCase()}. Input and control: TCP.$detail'
        '${reason.isEmpty ? '' : ' $reason'}';
  }

  void reset([VideoTransportMode mode = VideoTransportMode.tcp]) {
    _timeout?.cancel();
    _timeout = null;
    _revision++;
    supported = false;
    requested = mode;
    applied = 'tcp';
    reason = '';
    phase = 'tcp';
    pending = false;
    _counters = {};
  }

  void set(VideoTransportMode mode) {
    if (!supported) throw UnsupportedError('Host does not offer UDP video');
    requested = mode;
    _apply();
  }

  void _apply() {
    _timeout?.cancel();
    pending = true;
    reason = '';
    AgentTrace.log('transport.request', {
      'requested': requested.name,
      'previous': applied,
    });
    if (!send({
      'command': 'videoTransport',
      'mode': requested.name,
      'revision': ++_revision,
    })) {
      pending = false;
      reason = 'Transport request could not reach the Host.';
    } else {
      _timeout = Timer(const Duration(seconds: 10), () {
        pending = false;
        reason = 'Host did not confirm the transport change.';
        notifyListeners();
      });
    }
    notifyListeners();
  }

  bool receive(Map<dynamic, dynamic> message) {
    final value = message['videoTransport'];
    if (value is! Map || value['supported'] != true) return false;
    if (!supported) {
      supported = true;
      _apply();
      return true;
    }
    if (value['revision'] != _revision) return true;
    final next = value['applied'];
    if (next != 'tcp' && next != 'udp') return true;
    final nextPhase = '${value['phase'] ?? next}';
    final nextReason = '${value['reason'] ?? ''}';
    if (applied != next || phase != nextPhase || reason != nextReason) {
      AgentTrace.log('transport.applied', {
        'requested': requested.name,
        'previous': applied,
        'applied': next,
        'phase': nextPhase,
        'reason': nextReason,
      });
    }
    applied = next as String;
    phase = nextPhase;
    reason = nextReason;
    pending = value['pending'] == true;
    if (!pending) {
      _timeout?.cancel();
      _timeout = null;
    }
    _counters = {
      for (final e in value.entries)
        if (e.key is String && e.value is num) e.key as String: e.value as num,
    };
    notifyListeners();
    return true;
  }

  @override
  void dispose() {
    _timeout?.cancel();
    super.dispose();
  }
}
