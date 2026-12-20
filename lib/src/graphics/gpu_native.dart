/// Flutter GPU on every platform the client ships to. The compositor imports
/// this through a conditional import so that the widget previewer, which
/// runs on the web, can compile the package: `flutter_gpu` reaches for
/// `dart:nativewrappers`, which the web has not got, and one import of it
/// anywhere in the graph stops the whole preview build. See `gpu_web.dart`.
library;

export 'package:flutter_gpu/gpu.dart';
