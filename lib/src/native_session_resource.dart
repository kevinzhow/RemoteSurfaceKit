import 'dart:ffi';

import 'native_ownership_bindings.g.dart' as native;
import 'native_resource.dart';

/// The session address is borrowed from a Swift lease. Its monotonic identity
/// makes background retirement safe even if this isolate exits concurrently.
class NativeSessionResource implements Finalizable {
  NativeSessionResource(DynamicLibrary library, Pointer<Void> session) {
    final bindings = native.NativeOwnershipBindings(library);
    // Resolve the complete ABI before transferring the caller's retain. A
    // missing symbol must leave the session available for its caller to destroy.
    final release = bindings.rdp_session_lease_release;
    final finalizer = nativeResourceFinalizer(
      bindings.addresses.rdp_session_lease_release.cast(),
    );
    final lease = bindings.rdp_session_adopt(session.cast());
    if (lease == nullptr) throw StateError('Cannot adopt the native session');
    _lease = NativeResource(lease, release, finalizer);
  }

  late final NativeResource<native.RdpSessionLease> _lease;
  int get leaseAddress => _lease.address;
  void release() => _lease.release();

  /// The calling isolate retains its wrapper until this completes, but either
  /// side may close the same lease if the engine shuts down during the handoff.
  static void releaseLease(DynamicLibrary library, int address) {
    native.NativeOwnershipBindings(library)
        .rdp_session_lease_release(Pointer.fromAddress(address));
  }
}
