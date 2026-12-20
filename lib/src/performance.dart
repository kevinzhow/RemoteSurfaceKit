import 'package:flutter/foundation.dart';

enum LatencyKind { tcpRtt, sessionRtt }

/// One monotonic native snapshot; rates are measured traffic, not preferences.
class PerformanceCounters {
  const PerformanceCounters({
    required this.sampledNs,
    required this.receivedBytes,
    required this.sentBytes,
    required this.connected,
    this.transport,
    this.rttMs,
    this.latencyKind = LatencyKind.tcpRtt,
  });
  final int sampledNs, receivedBytes, sentBytes;
  final bool connected;
  final String? transport;
  final double? rttMs;
  final LatencyKind latencyKind;
}

/// Shared desktop/RemoteApp statistics. A window's FPS counts decoded updates,
/// including frames between Dart polls; it is not the monitor's refresh rate.
class SessionPerformance extends ChangeNotifier {
  bool _shown = false;
  bool get shown => _shown;
  set shown(bool value) {
    if (_shown == value) return;
    _shown = value;
    notifyListeners();
  }

  PerformanceCounters? _previous;
  int? _previousFrameNs;
  Map<int, int> _previousFrames = const {};
  Map<int, double> frameRates = const {};
  double? receiveKbps, sendKbps, rttMs, sampleIntervalMs;
  String? transport;
  LatencyKind? latencyKind;
  bool get available => _previous != null;
  double? fps([int window = 0]) => frameRates[window];

  void sample(
    PerformanceCounters next,
    Map<int, int> frames, {
    int? frameSampledNs,
  }) {
    if (!next.connected || next.sampledNs == 0) {
      reset();
      return;
    }
    final previous = _previous;
    final frameNs = frameSampledNs ?? next.sampledNs;
    if (previous != null && next.sampledNs == previous.sampledNs) return;
    receiveKbps = sendKbps = sampleIntervalMs = null;
    frameRates = {};
    if (previous != null &&
        next.sampledNs > previous.sampledNs &&
        next.receivedBytes >= previous.receivedBytes &&
        next.sentBytes >= previous.sentBytes) {
      final seconds = (next.sampledNs - previous.sampledNs) / 1e9;
      sampleIntervalMs = seconds * 1000;
      receiveKbps =
          (next.receivedBytes - previous.receivedBytes) * 8 / seconds / 1000;
      sendKbps = (next.sentBytes - previous.sentBytes) * 8 / seconds / 1000;
      final frameSeconds = (frameNs - (_previousFrameNs ?? frameNs)) / 1e9;
      for (final entry in frames.entries) {
        final before = _previousFrames[entry.key];
        if (before != null && entry.value >= before && frameSeconds > 0) {
          frameRates[entry.key] = (entry.value - before) / frameSeconds;
        }
      }
    }
    _previous = next;
    _previousFrameNs = frameNs;
    _previousFrames = Map.of(frames);
    transport = next.transport;
    rttMs = next.rttMs;
    latencyKind = next.rttMs == null ? null : next.latencyKind;
    notifyListeners();
  }

  void reset() {
    if (_previous == null) return;
    _previous = null;
    _previousFrameNs = null;
    _previousFrames = const {};
    frameRates = const {};
    receiveKbps = sendKbps = rttMs = sampleIntervalMs = null;
    transport = null;
    latencyKind = null;
    notifyListeners();
  }

  Map<String, Object?> get status => {
    'shown': shown,
    'available': available,
    'receiveKbps': receiveKbps,
    'sendKbps': sendKbps,
    'bitrateKind': transport == 'UDP video + TCP'
        ? 'rdpAndVideoChannels'
        : 'rdpAllChannels',
    'rttMs': rttMs,
    'latencyKind': latencyKind?.name,
    'transport': transport,
    'fps': fps(),
    'frameRateKind': 'decodedUpdates',
    'windowFps': {
      for (final entry in frameRates.entries) '${entry.key}': entry.value,
    },
    'sampleIntervalMs': sampleIntervalMs,
    'receivedBytes': _previous?.receivedBytes,
    'sentBytes': _previous?.sentBytes,
  };
}
