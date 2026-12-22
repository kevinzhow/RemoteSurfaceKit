import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// One variable of this process's environment, or null when it is not set.
///
/// Dart's `Platform.environment` is always empty on iOS: the VM never wired it
/// up there. The process has an environment all the same. `simctl launch`
/// hands `SIMCTL_CHILD_NAME=value` on to a simulator app as `NAME`, and
/// `devicectl device process launch --environment-variables` does it for a
/// device. Reading it with `getenv` keeps the agent endpoint and the
/// presentation comparison switches reachable on iOS the way they are on a
/// desktop; every other platform keeps asking Dart.
String? environmentVariable(String name) {
  if (!Platform.isIOS) return Platform.environment[name];
  final key = name.toNativeUtf8();
  try {
    final value = _getenv(key);
    return value == nullptr ? null : value.toDartString();
  } finally {
    malloc.free(key);
  }
}

final Pointer<Utf8> Function(Pointer<Utf8>) _getenv = DynamicLibrary.process()
    .lookupFunction<
      Pointer<Utf8> Function(Pointer<Utf8>),
      Pointer<Utf8> Function(Pointer<Utf8>)
    >('getenv');
