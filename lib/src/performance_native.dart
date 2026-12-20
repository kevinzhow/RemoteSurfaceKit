import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'performance.dart';
import 'performance_bindings.g.dart';

/// Metadata only, once a second. Neither enabling nor sampling the overlay
/// changes capture, decoding, presentation, or the protocol polling cadence.
class NativePerformance {
  NativePerformance(DynamicLibrary library, this.performance)
    : _bindings = PerformanceBindings(library);
  final PerformanceBindings _bindings;
  final SessionPerformance performance;
  final _out = calloc<RdpPerformanceInfo>();
  final _clock = Stopwatch()..start();
  int _lastMs = -1000;

  void poll(Pointer<Void> session, Map<int, int> Function() frames) {
    final now = _clock.elapsedMilliseconds;
    if (now - _lastMs < 1000) return;
    _lastMs = now;
    if (_bindings.rdp_session_performance_info(session.cast(), _out) == 0) {
      performance.reset();
      return;
    }
    final info = _out.ref;
    performance.sample(
      PerformanceCounters(
        sampledNs: info.sampled_ns,
        receivedBytes: info.received_bytes,
        sentBytes: info.sent_bytes,
        connected: info.connected != 0,
        transport: switch (info.transport) {
          1 => 'TCP',
          2 => 'UDP',
          3 => 'UDP video + TCP',
          _ => null,
        },
        rttMs: info.rtt_valid != 0 ? info.rtt_us / 1000 : null,
        latencyKind: info.rtt_valid == 2
            ? LatencyKind.sessionRtt
            : LatencyKind.tcpRtt,
      ),
      frames(),
      frameSampledNs: _clock.elapsedMicroseconds * 1000,
    );
  }

  void reset() {
    _lastMs = -1000;
    performance.reset();
  }

  void dispose() => calloc.free(_out);
}
