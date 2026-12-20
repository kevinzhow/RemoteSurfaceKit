import 'dart:async';

import 'package:flutter/widgets.dart';

/// The rate this device's own display can show, told to the Host so the Host
/// can aim at it.
///
/// Every other number in the pipeline is reckoned in frame intervals -- how
/// many frames may be out at once, what the automatic bitrate is priced at,
/// how often the Host's compositor repaints -- and until now the Host chose
/// that interval from its own configuration file. A Host set to sixty sent a
/// hundred-and-twenty hertz tablet half the frames it could show, and sent a
/// sixty hertz phone frames it could only throw away.
///
/// The client is the only one that knows. Negotiated the way
/// [StreamSizeControl] negotiates the coded size: a request carries a
/// revision, the Host's reply names the rate it ended up at, and only the
/// reply to the newest request counts.
class DisplayRateControl extends ChangeNotifier {
  DisplayRateControl(this.send, {int Function()? readDisplay})
    : _readDisplay = readDisplay ?? deviceHertz;

  final bool Function(Map<String, Object?>) send;

  /// What this device's display reports. Injectable so a test can be a
  /// display rather than depend on the one the test binding invents.
  final int Function() _readDisplay;
  bool supported = false;

  /// What the Host says it is aiming at now.
  int? applied;

  /// What this display can show, as last measured.
  int requested = 0;
  String error = '';
  int _revision = 0;
  Timer? _timeout;
  bool get pending => _timeout != null;

  /// What the device reports for the view the session is shown in.
  ///
  /// A display that will not say (an emulator, a headless test) reads zero or
  /// something absurd; the Host is then left with its own setting rather than
  /// being told a lie.
  static int deviceHertz() {
    final view = WidgetsBinding.instance.platformDispatcher.views.firstOrNull;
    final rate = view?.display.refreshRate ?? 0;
    if (!rate.isFinite || rate < 24 || rate > 240) return 0;
    return rate.round();
  }

  Map<String, Object?> get status => {
    'supported': supported,
    'deviceHz': requested,
    'appliedHz': applied,
    'pending': pending,
    'error': error,
  };

  String get description {
    if (!supported) return 'This Host does not follow the display rate.';
    if (error.isNotEmpty) return error;
    if (requested == 0) return 'This display does not report a refresh rate.';
    if (pending) return 'Waiting for the Host to aim at $requested frames a second…';
    return applied == null
        ? 'Waiting for Host confirmation.'
        : 'The Host aims at $applied frames a second; this display shows $requested.';
  }

  void reset() {
    _timeout?.cancel();
    _timeout = null;
    _revision++;
    supported = false;
    applied = null;
    error = '';
  }

  /// The display changed, or the session moved to another screen.
  void deviceChanged() {
    final hertz = _readDisplay();
    if (hertz == requested || !supported) {
      requested = hertz;
      return;
    }
    requested = hertz;
    if (hertz > 0) _apply();
  }

  /// Consumes a `frameRate` block from the hello or a reply; false when the
  /// message carries none.
  bool receive(Map<dynamic, dynamic> message) {
    final value = message['frameRate'];
    if (value is! Map || value['supported'] != true) return false;
    final revision = value['revision'];
    // A reply is matched to a request by its revision, and requests start at
    // one: a Host that answers with a zero must not be taken for the reply to
    // a request this client never made.
    if (revision != null && (revision is! int || revision < 1 || revision != _revision)) {
      return true;
    }
    final hz = value['hz'];
    supported = true;
    _timeout?.cancel();
    _timeout = null;
    if (hz is int) applied = hz;
    error = value['ok'] == false
        ? '${value['error'] ?? 'Host rejected the display rate.'}'
        : '';
    // The hello carries no revision: it is the Host saying what it is aiming
    // at, which is the moment to tell it what this display can do.
    if (revision == null) {
      requested = _readDisplay();
      if (requested > 0 && requested != applied) {
        _apply();
        return true;
      }
    }
    notifyListeners();
    return true;
  }

  void _apply() {
    _timeout?.cancel();
    _timeout = null;
    error = '';
    if (!_send()) {
      error = 'The display rate could not reach the Host.';
    } else {
      _timeout = Timer(const Duration(seconds: 8), () {
        _timeout = null;
        error = 'Host did not confirm the display rate.';
        notifyListeners();
      });
    }
    notifyListeners();
  }

  bool _send() => send({
    'command': 'frameRate',
    'hz': requested,
    'revision': ++_revision,
  });

  @override
  void dispose() {
    _timeout?.cancel();
    super.dispose();
  }
}
