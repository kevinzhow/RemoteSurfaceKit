import 'dart:ffi';

// Keep finalizers reachable independently of the objects they watch. Keeping
// one only on its resource/session can collect the finalizer with that graph.
final _finalizers = <int, NativeFinalizer>{};
NativeFinalizer nativeResourceFinalizer(
  Pointer<NativeFinalizerFunction> callback,
) => _finalizers.putIfAbsent(callback.address, () => NativeFinalizer(callback));

/// Explicit retirement on the normal path, native retirement on isolate exit.
/// Async consumers retain this object until their work completes, not only its
/// integer address. A finalizer never replaces a GPU completion acknowledgment.
final class NativeResource<T extends NativeType> implements Finalizable {
  NativeResource(this._pointer, this._release, this._finalizer) {
    _finalizer.attach(this, _pointer.cast(), detach: this);
  }

  Pointer<T> _pointer;
  final void Function(Pointer<T>) _release;
  final NativeFinalizer _finalizer;
  Pointer<T> get pointer => _pointer;
  int get address => _pointer.address;

  void release() {
    final pointer = _pointer;
    if (pointer == nullptr) return;
    _pointer = nullptr;
    _finalizer.detach(this);
    _release(pointer);
  }
}
