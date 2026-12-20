import 'dart:async';

import 'package:flutter/foundation.dart';

import 'session_settings.dart';

/// The desktop's coded size, negotiated with the Host over the session
/// channel the way [VideoBitrateControl] negotiates the bitrate: a request
/// carries a revision, the Host's reply names the mode it is in, and only
/// the reply to the newest request counts. The Host's hello says whether it
/// understands the command; a saved choice is sent once it does.
class StreamSizeControl extends ChangeNotifier {
  StreamSizeControl(this.send);

  final bool Function(Map<String, Object?>) send;
  bool supported = false;
  StreamSize requested = StreamSize.dynamic;
  StreamSize? applied;
  String error = '';
  int _revision = 0;
  Timer? _timeout;
  bool get pending => _timeout != null;

  Map<String, Object?> get status => {
    'supported': supported,
    'requested': requested.name,
    'applied': applied?.name,
    'pending': pending,
    'error': error,
  };

  String get description {
    if (!supported) return 'This Host does not offer a choice of stream size.';
    if (error.isNotEmpty) return error;
    if (pending) return 'Waiting for the Host to switch to ${requested.name}…';
    return switch (applied) {
      null => 'Waiting for Host confirmation.',
      StreamSize.original =>
        'The Host codes every pixel of the desktop; the decoder and the link '
            'carry a 2x display in full.',
      StreamSize.dynamic =>
        'The Host shrinks the desktop to about 1080p before encoding.',
    };
  }

  void reset([StreamSize mode = StreamSize.dynamic]) {
    _timeout?.cancel();
    _timeout = null;
    _revision++;
    supported = false;
    requested = mode;
    applied = null;
    error = '';
  }

  void set(StreamSize mode) {
    if (!supported) {
      throw UnsupportedError('Host does not offer a choice of stream size');
    }
    requested = mode;
    _apply();
  }

  /// Consumes a `streamSize` block from the hello or a reply; false when the
  /// message carries none.
  bool receive(Map<dynamic, dynamic> message) {
    final value = message['streamSize'];
    if (value is! Map || value['supported'] != true) return false;
    final revision = value['revision'];
    if (revision != null && revision != _revision) return true;
    if (revision == null && supported) return true;
    final mode = StreamSize.values.asNameMap()[value['mode']];
    if (mode == null) return true;
    supported = true;
    _timeout?.cancel();
    _timeout = null;
    applied = mode;
    error = value['ok'] == false
        ? '${value['error'] ?? 'Host rejected the stream size.'}'
        : '';
    if (revision == null && requested != applied) {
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
      error = 'The stream size could not reach the Host.';
    } else {
      _timeout = Timer(const Duration(seconds: 8), () {
        _timeout = null;
        error = 'Host did not confirm the stream size. Reconnect to retry.';
        notifyListeners();
      });
    }
    notifyListeners();
  }

  bool _send() => send({
    'command': 'streamSize',
    'mode': requested.name,
    'revision': ++_revision,
  });

  @override
  void dispose() {
    _timeout?.cancel();
    super.dispose();
  }
}
