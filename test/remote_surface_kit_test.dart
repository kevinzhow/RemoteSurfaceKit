import 'package:flutter_test/flutter_test.dart';
import 'package:remote_surface_kit/remote_surface_kit.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    AgentTrace.onEvent = null;
    AgentTrace.clear();
    RdpBindings.configure();
  });

  test('AgentTrace.onEvent receives recorded events without AgentServer', () {
    final seen = <Map<String, Object?>>[];
    AgentTrace.onEvent = seen.add;

    AgentTrace.log('kit.probe', {'ok': true});

    expect(seen, hasLength(1));
    expect(seen.single['type'], 'kit.probe');
    expect(seen.single['ok'], isTrue);
    expect(AgentTrace.read(types: const ['kit.']).single['ok'], isTrue);
  });

  test('RdpBindings.configure stores and clears explicit library path', () {
    expect(RdpBindings.configuredLibraryPath, isNull);
    RdpBindings.configure(libraryPath: '/tmp/nonexistent/librdpbridge.dylib');
    expect(
      RdpBindings.configuredLibraryPath,
      '/tmp/nonexistent/librdpbridge.dylib',
    );
    RdpBindings.configure();
    expect(RdpBindings.configuredLibraryPath, isNull);
  });
}
