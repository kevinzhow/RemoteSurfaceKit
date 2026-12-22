import 'dart:ffi';
import 'dart:convert';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';

import 'bindings.dart';
import 'session_lifecycle_bindings.g.dart';
import 'window_policy.dart';

/// Register the app's Swift platform adapter before any connection starts,
/// including the image fallback. The native owner controls its full lifetime.
Future<void> prepareSessionPlatform({String? libraryPath}) async {
  if (!Platform.isMacOS && !Platform.isIOS) return;
  try {
    final resolved = libraryPath ?? RdpBindings.configuredLibraryPath;
    await const MethodChannel('remote_surface/texture').invokeMethod<void>(
      'prepareSession',
      resolved == null ? null : {'libraryPath': resolved},
    );
  } on MissingPluginException {
    // An older runner has no platform-activity contract.
  }
}

/// One snapshot from the shared owner, including global counts after teardown.
class NativeSessionLifecycle {
  NativeSessionLifecycle(DynamicLibrary library)
    : _bindings = SessionLifecycleBindings(library);

  final SessionLifecycleBindings _bindings;
  final _out = calloc<RdpSessionLifecycleInfo>();
  final _applications = calloc<RdpApplicationsLifecycleInfo>();
  final _graphics = calloc<RdpGraphicsLifecycleInfo>();
  final _pressure = calloc<RdpGraphicsPressureInfo>();
  final _linuxVideo = calloc<RdpLinuxVideoLifecycleInfo>();
  bool _available = true;
  bool _applicationsAvailable = true;
  bool _graphicsAvailable = true;
  bool _pressureAvailable = true;
  bool _linuxVideoAvailable = Platform.isLinux;
  bool _leasesAvailable = true;

  int? _leaseCount() {
    if (!_leasesAvailable) return null;
    try {
      return _bindings.rdp_session_lease_count();
    } on ArgumentError {
      _leasesAvailable = false;
      return null;
    }
  }

  Map<String, Object?>? read(Pointer<Void>? session) {
    if (!_available) return null;
    try {
      if (_bindings.rdp_session_lifecycle_info(
            session?.cast() ?? nullptr,
            _out,
          ) ==
          0) {
        return null;
      }
    } on ArgumentError {
      // An older installed bridge has no ownership diagnostic contract.
      _available = false;
      return null;
    }
    final info = _out.ref;
    return {
      'implementation': 'swift',
      'version': info.version,
      'sessionId': info.session_id == 0 ? null : info.session_id,
      'state': info.state,
      'attempted': info.attempted != 0,
      'stopRequested': info.stop_requested != 0,
      'workerJoinable': info.worker_joinable != 0,
      'contextAlive': info.context_alive != 0,
      'channels': {
        'clipboard': info.channels & 1 != 0,
        'display': info.channels & 2 != 0,
        'rail': info.channels & 4 != 0,
        'graphics': info.channels & 8 != 0,
      },
      'graphicsActive': info.graphics_active != 0,
      'protocolDiagnostics': _readProtocol(session),
      'liveSessions': info.live_sessions,
      'liveExternalLeases': _leaseCount(),
      'liveContexts': info.live_contexts,
      'runningWorkers': info.running_workers,
      'applications': _readApplications(session),
      'graphics': _readGraphics(session),
      'linuxVideo': _readLinuxVideo(session),
      'windowPolicy': SharedWindowPolicy.diagnostics,
    };
  }

  Map<String, Object?>? _readProtocol(Pointer<Void>? session) {
    final out = calloc<Char>(4096);
    try {
      if (_bindings.rdp_session_protocol_diagnostics(session?.cast() ?? nullptr, out, 4096) == 0) return null;
      return (jsonDecode(out.cast<Utf8>().toDartString()) as Map).cast<String, Object?>();
    } on ArgumentError {
      return null; // Older installed bridge.
    } finally {
      calloc.free(out);
    }
  }

  Map<String, Object?>? _readLinuxVideo(Pointer<Void>? session) {
    if (!_linuxVideoAvailable) return null;
    try {
      if (_bindings.rdp_session_linux_video_info(
            session?.cast() ?? nullptr,
            _linuxVideo,
          ) ==
          0) {
        return null;
      }
    } on ArgumentError {
      _linuxVideoAvailable = false;
      return null;
    }
    final info = _linuxVideo.ref;
    String? message(Array<Char> bytes) {
      final values = <int>[];
      for (var i = 0; i < 192 && bytes[i] != 0; i++) {
        values.add(bytes[i] & 255);
      }
      return values.isEmpty ? null : utf8.decode(values, allowMalformed: true);
    }

    String state(int value) => switch (value) {
      1 => 'ready',
      2 => 'unavailable',
      _ => 'notRequested',
    };
    return {
      'implementation': 'swift',
      'version': info.version,
      'compiled': info.compiled != 0,
      'hardwareDisabled': info.hardware_disabled != 0,
      'liveContexts': info.live_contexts,
      'liveImages': info.live_images,
      'liveTargets': info.live_targets,
      'liveDevices': info.live_devices,
      'liveStreams': info.live_streams,
      'liveLeases': info.live_leases,
      'releaseFailures': info.release_failures,
      'direct': {
        'state': state(info.direct_state),
        'lastError': message(info.direct_error),
      },
      'owned': {
        'state': state(info.owned_state),
        'lastError': message(info.owned_error),
      },
    };
  }

  Map<String, Object?>? _readApplications(Pointer<Void>? session) {
    if (!_applicationsAvailable) return null;
    try {
      if (_bindings.rdp_session_applications_info(
            session?.cast() ?? nullptr,
            _applications,
          ) ==
          0) {
        return null;
      }
    } on ArgumentError {
      _applicationsAvailable = false;
      return null;
    }
    final info = _applications.ref;
    return {
      'implementation': 'swift',
      'version': info.version,
      'liveOwners': info.live_owners,
      'liveBindings': info.live_bindings,
      'livePlugins': info.live_plugins,
      'liveRegistries': info.live_registries,
      'liveWindows': info.live_windows,
      'liveSurfaces': info.live_surfaces,
      'windows': info.window_count,
      'surfaces': info.surface_count,
      'events': info.event_count,
      'commands': info.command_count,
      'channelOpen': info.channel_open != 0,
      'failed': info.failed != 0,
      'staleCallbacks': info.stale_callbacks,
      'staleCommands': info.stale_commands,
      'rejectedCommands': info.rejected_commands,
    };
  }

  void dispose() {
    _available = false;
    calloc.free(_out);
    _applicationsAvailable = false;
    calloc.free(_applications);
    _graphicsAvailable = false;
    calloc.free(_graphics);
    _pressureAvailable = false;
    calloc.free(_pressure);
    _linuxVideoAvailable = false;
    calloc.free(_linuxVideo);
  }

  Map<String, Object?>? _readGraphics(Pointer<Void>? session) {
    if (!_graphicsAvailable) return null;
    try {
      if (_bindings.rdp_session_graphics_info(
            session?.cast() ?? nullptr,
            _graphics,
          ) ==
          0) {
        return null;
      }
    } on ArgumentError {
      _graphicsAvailable = false;
      return null;
    }
    final info = _graphics.ref;
    return {
      'implementation': 'swift',
      'version': info.version,
      'liveOwners': info.live_owners,
      'liveBindings': info.live_bindings,
      'liveSurfaces': info.live_surfaces,
      'liveLeases': info.live_leases,
      'liveVideoFrames': info.live_video_frames,
      'active': info.active != 0,
      'stopped': info.stopped != 0,
      'queueItems': info.queue_items,
      'queueBytes': info.queue_bytes,
      'waitingProducers': info.waiting_producers,
      'surfaces': info.surface_count,
      'allocatedPixels': info.allocated_pixels,
      'shadowItems': info.shadow_items,
      'shadowBytes': info.shadow_bytes,
      'queuedPresentations': info.queued_presentations,
      'takenPresentations': info.taken_presentations,
      'discardedPresentations': info.discarded_presentations,
      'staleCallbacks': info.stale_callbacks,
      'generatedSurfaces': info.generated_surfaces,
      'queueHead': info.head_kind == 0
          ? null
          : {
              'kind': info.head_kind,
              'surface': info.head_surface,
              'generation': info.head_generation,
              'videoReady': info.head_video_ready != 0,
            },
      'retiredUpdates': info.retired_updates,
      'retiredPendingVideoFrames': info.retired_video_frames,
      'videoPressure': _readPressure(session),
    };
  }

  Map<String, Object?>? _readPressure(Pointer<Void>? session) {
    if (!_pressureAvailable) return null;
    try {
      if (_bindings.rdp_session_graphics_pressure_info(
            session?.cast() ?? nullptr,
            _pressure,
          ) ==
          0) {
        return null;
      }
    } on ArgumentError {
      _pressureAvailable = false;
      return null;
    }
    final info = _pressure.ref;
    return {
      'version': info.version,
      'capacity': info.capacity,
      'scope': switch (info.scope) {
        1 => 'stream',
        2 => 'device',
        _ => 'notRequested',
      },
      'waitingProducers': info.waiting_producers,
      'waits': info.waits,
      'journalReadbacks': info.journal_readbacks,
    };
  }
}
