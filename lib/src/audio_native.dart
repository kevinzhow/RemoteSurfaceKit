import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'agent/trace.dart';
import 'audio_bindings.g.dart';

/// Synchronous metadata readback; playback and its clock stay entirely native.
class NativeAudio {
  NativeAudio(DynamicLibrary library) : _bindings = AudioBindings(library);
  final AudioBindings _bindings;
  final _out = calloc<RdpAudioInfo>();
  final _output = calloc<RdpAudioOutputInfo>();
  final _codec = calloc<RdpAudioCodecInfo>();
  bool _available = true;
  bool _outputAvailable = true;
  bool _codecAvailable = true;
  final _codecClock = Stopwatch();
  late final int _contractVersion = _readContractVersion();

  int _readContractVersion() {
    try {
      return _bindings.rdp_audio_contract_version();
    } on ArgumentError {
      return 0;
    }
  }

  Map<String, Object?>? read(Pointer<Void>? session) {
    if (!_available || session == null) return null;
    try {
      if (_bindings.rdp_session_audio_info(session.cast(), _out) != 0) {
        final status = audioStatus(_out.ref, contractVersion: _contractVersion);
        status['output'] = null;
        if (_outputAvailable) {
          try {
            if (_bindings.rdp_session_audio_output_info(
                  session.cast(),
                  _output,
                ) !=
                0) {
              status['output'] = audioOutputStatus(_output.ref);
            }
          } on ArgumentError {
            _outputAvailable = false;
          }
        }
        status['codec'] = _readCodec(session);
        return status;
      }
    } on ArgumentError {
      // An older desktop bridge may still serve this shared Dart code.
      _available = false;
    }
    return null;
  }

  /// What rdpsnd carries; null from a bridge older than the codec ABI.
  Map<String, Object?>? _readCodec(Pointer<Void> session) {
    if (!_codecAvailable) return null;
    try {
      if (_bindings.rdp_session_audio_codec_info(session.cast(), _codec) == 0) {
        return null;
      }
    } on ArgumentError {
      _codecAvailable = false;
      return null;
    }
    final codec = audioCodecStatus(_codec.ref);
    if (codec != null) {
      // A trace entry whenever the negotiated format changes, polled or not.
      AgentTrace.logChange('audio.codec', 'audio.codec', {
        'codec': codec['codec'],
        'sampleRate': codec['sampleRate'],
        'channels': codec['channels'],
        'nominalBitrate': codec['nominalBitrate'],
        'offered': codec['offered'],
      });
    }
    return codec;
  }

  /// Called from a session's own timer, so the format reaches the trace
  /// whether or not anyone asks for status. At most once a second.
  void traceCodec(Pointer<Void>? session) {
    if (session == null || !_codecAvailable) return;
    if (_codecClock.isRunning && _codecClock.elapsedMilliseconds < 1000) return;
    _codecClock
      ..reset()
      ..start();
    _readCodec(session);
  }

  void dispose() {
    calloc.free(_out);
    calloc.free(_output);
    calloc.free(_codec);
  }
}

Map<String, Object?>? audioCodecStatus(RdpAudioCodecInfo info) {
  if (info.version != 1) return null;
  final payload = info.payload_bytes;
  final seconds = info.rate > 0 ? info.decoded_frames / info.rate : 0.0;
  return {
    'codec': switch (info.codec) {
      1 => 'pcm',
      2 => 'opus',
      _ => null,
    },
    // What this client answers a Host with.
    'offered': [
      if (info.decoders & 2 != 0) 'opus',
      if (info.decoders & 1 != 0) 'pcm',
    ],
    'sampleRate': info.rate,
    'channels': info.channels,
    'nominalBitrate': info.nominal_bitrate,
    'packets': info.packets,
    'payloadBytes': payload,
    'decodedFrames': info.decoded_frames,
    'decodeErrors': info.decode_errors,
    // Payload per second of sound delivered, not per wall-clock second.
    'payloadBitsPerSecond': seconds > 0
        ? (payload * 8 / seconds).round()
        : null,
  };
}

Map<String, Object?>? audioOutputStatus(RdpAudioOutputInfo info) {
  if (info.version != 1) return null;
  return {
    'version': info.version,
    'phase': switch (info.phase) {
      0 => 'idle',
      1 => 'opening',
      2 => 'awaitingCallback',
      3 => 'running',
      4 => 'retrying',
      5 => 'closed',
      _ => 'unknown',
    },
    'openAttempts': info.attempts,
    'openingElapsedMs': info.opening_elapsed_us / 1000,
    'lastOpenMs': info.attempts > 0 && info.phase != 1
        ? info.last_open_us / 1000
        : null,
    'maxOpenMs': info.max_open_us / 1000,
    'firstCallbackObservedMs': info.first_callback_observed_us > 0
        ? info.first_callback_observed_us / 1000
        : null,
    'preCallbackReceivedFrames': info.pre_callback_received_frames,
    'preCallbackDroppedFrames': info.pre_callback_dropped_frames,
  };
}

Map<String, Object?> audioStatus(RdpAudioInfo info, {int contractVersion = 0}) {
  double? milliseconds(int frames) =>
      info.rate > 0 ? frames * 1000 / info.rate : null;
  return {
    'core': contractVersion > 0 ? 'Swift ClientAudio' : 'legacy',
    'contractVersion': contractVersion,
    'contractCompatible': contractVersion == 1 || contractVersion == 2,
    'startupOverflowRecovery': contractVersion == 2,
    'measured': info.rate > 0 && info.backend >= 1 && info.backend <= 4,
    'backend': switch (info.backend) {
      1 => 'AAudio',
      2 => 'CoreAudio',
      3 => 'PulseAudio',
      4 => 'waveOut',
      _ => null,
    },
    'state': switch (info.state) {
      1 => 'buffering',
      2 => 'playing',
      3 => 'closed',
      4 => 'failed',
      _ => 'idle',
    },
    'sampleRate': info.rate,
    'channels': info.channels,
    'receivedFrames': info.received_frames,
    'renderedFrames': info.rendered_frames,
    'droppedFrames': info.dropped_frames,
    'underrunFrames': info.underrun_frames,
    'underruns': info.underruns,
    'primingFrames': info.priming_frames,
    'callbacks': info.callbacks,
    'packets': info.packets,
    'maxArrivalGapMs': info.max_arrival_gap_us / 1000,
    'queuedMs': milliseconds(info.queued_frames),
    'targetMs': milliseconds(info.target_frames),
    'capacityMs': milliseconds(info.capacity_frames),
    'deviceQueuedMs': info.device_measured != 0
        ? milliseconds(info.device_queued_frames)
        : null,
    'deviceBufferMs': milliseconds(info.device_buffer_frames),
    'deviceXruns': info.backend == 1 || info.backend == 3
        ? info.device_xruns
        : null,
    'restarts': info.restarts,
    'pcmChecksum': info.checksum,
    'errorCode': info.error,
  };
}
