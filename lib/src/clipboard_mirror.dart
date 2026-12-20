import 'agent/trace.dart';

/// Clipboard items the native session dropped since it was last asked, instead
/// of failing the channel: FreeRDP ends the whole session on a channel error.
class ClipboardDrops {
  const ClipboardDrops({
    this.remote = 0,
    this.local = 0,
    this.reason = 0,
    this.bytes = 0,
    this.limit = 0,
  });

  /// Counts since the previous take.
  final int remote, local;

  /// The latest drop: `RdpClipboardDropInfo.last_reason`, the size it was
  /// decided from and the limit it was held to.
  final int reason, bytes, limit;

  String get reasonName => switch (reason) {
    1 => 'remoteTooLarge',
    2 => 'remoteMalformed',
    3 => 'localTooLarge',
    _ => 'none',
  };
}

/// Serialises native clipboard operations and retires asynchronous reads on
/// disconnect. Only changed plain text crosses; an empty string is a change.
/// An item over the limit is dropped and traced; the next one still crosses.
class ClipboardMirror {
  static const maximumBytes = 1048576;
  bool _busy = false;
  int _epoch = 0;
  String? _lastText;
  String? _pendingRemote;
  String? _rejectedLocal;
  int received = 0, offered = 0, rejected = 0, errors = 0;

  void reset() {
    _epoch++;
    _lastText = null;
    _pendingRemote = null;
    _rejectedLocal = null;
  }

  void didOffer(String text) {
    _lastText = text;
  }

  Map<String, Object?> get status => {
    'busy': _busy,
    'received': received,
    'offered': offered,
    'rejected': rejected,
    'errors': errors,
  };

  /// Whether an explicit paste may offer [text]. A refused one is counted and
  /// traced, and the caller sends nothing, not even the paste keys.
  bool admitOffer(String text) {
    if (_valid(text)) return true;
    _reject('local', text, source: 'paste');
    return false;
  }

  /// Counts and traces what the native session dropped.
  void recordDrops(ClipboardDrops drops) {
    final count = drops.remote + drops.local;
    if (count == 0) return;
    rejected += count;
    AgentTrace.log('clipboard.dropped', {
      'source': 'native',
      'remote': drops.remote,
      'local': drops.local,
      'reason': drops.reasonName,
      'bytes': drops.bytes,
      'limitBytes': drops.limit,
    });
  }

  Future<void> poll({
    required bool Function() isCurrent,
    required String? Function() takeRemote,
    required Future<String?> Function() readLocal,
    required Future<void> Function(String) writeLocal,
    required void Function(String) offer,
    ClipboardDrops? Function()? takeDrops,
  }) async {
    if (_busy || !isCurrent()) return;
    _busy = true;
    final epoch = _epoch;
    bool current() => epoch == _epoch && isCurrent();
    try {
      if (takeDrops?.call() case final drops?) recordDrops(drops);
      final remote = takeRemote();
      if (remote != null && remote != _lastText) {
        if (!_valid(remote)) {
          _reject('remote', remote);
          return;
        }
        _pendingRemote = remote;
      }
      if (_pendingRemote case final text?) {
        if (!current()) return;
        await writeLocal(text);
        if (current()) {
          _lastText = text;
          _pendingRemote = null;
          received++;
        }
        return;
      }
      final local = await readLocal();
      if (!current() || local == null || local == _lastText) return;
      // The same oversized selection is read on every poll until it changes;
      // it is one dropped item, not one per poll.
      if (local == _rejectedLocal) return;
      if (!_valid(local)) {
        _rejectedLocal = local;
        _reject('local', local);
        return;
      }
      _rejectedLocal = null;
      offer(local);
      _lastText = local;
      offered++;
    } catch (_) {
      if (current()) errors++;
    } finally {
      _busy = false;
    }
  }

  void _reject(String direction, String text, {String source = 'mirror'}) {
    rejected++;
    // Never the text itself: only what the decision was made from.
    AgentTrace.log('clipboard.dropped', {
      'source': source,
      'direction': direction,
      'reason': text.contains('\u0000') ? 'nul' : 'tooLarge',
      'utf16Length': text.length,
      'limitBytes': maximumBytes,
    });
  }

  // At most three UTF-8 bytes per UTF-16 code unit; count without allocating
  // a large encoded buffer for a clipboard that will be rejected anyway.
  bool _valid(String text) {
    if (text.length > maximumBytes || text.contains('\u0000')) return false;
    var bytes = 0;
    for (final scalar in text.runes) {
      bytes += scalar < 0x80
          ? 1
          : scalar < 0x800
          ? 2
          : scalar < 0x10000
          ? 3
          : 4;
      if (bytes > maximumBytes) return false;
    }
    return true;
  }
}
