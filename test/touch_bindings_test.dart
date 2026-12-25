import 'dart:ffi';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_surface_kit/remote_surface_kit.dart';
import 'package:remote_surface_kit/src/bindings.dart' show RdpTouchBindings;

void main() {
  group('TouchAction', () {
    test('wire values match native RdpTouchAction ABI', () {
      expect(TouchAction.down.wireValue, 0);
      expect(TouchAction.up.wireValue, 1);
      expect(TouchAction.move.wireValue, 2);
      expect(TouchAction.cancel.wireValue, 3);
    });
  });

  group('RdpTouchBindings optional symbol lookup', () {
    test(
      'DynamicLibrary without RDPEI symbols constructs safely, reports canTouch false, and sendTouch is a no-op',
      () {
        final bindings = RdpTouchBindings(DynamicLibrary.process());

        expect(bindings.canTouch(nullptr), isFalse);
        expect(
          () => bindings.sendTouch(nullptr, 1, TouchAction.down, 120, 240),
          returnsNormally,
        );
      },
    );

    test('partial symbol resolution enforces all-or-nothing pair', () {
      final onlyCan = RdpTouchBindings.fromFunctions(
        canTouch: (_) => 1,
        sendTouch: null,
      );
      expect(onlyCan.canTouch(nullptr), isFalse);
      expect(
        () => onlyCan.sendTouch(nullptr, 1, TouchAction.down, 100, 200),
        returnsNormally,
      );

      final recorded = <({int id, int action, int x, int y})>[];
      final onlySend = RdpTouchBindings.fromFunctions(
        canTouch: null,
        sendTouch: (_, id, action, x, y) =>
            recorded.add((id: id, action: action, x: x, y: y)),
      );
      expect(onlySend.canTouch(nullptr), isFalse);
      onlySend.sendTouch(nullptr, 1, TouchAction.down, 100, 200);
      expect(recorded, isEmpty);
    });

    test('canTouch and sendTouch forward native results and wire values', () {
      var supported = 0;
      final recorded = <({int id, int action, int x, int y})>[];
      final bindings = RdpTouchBindings.fromFunctions(
        canTouch: (_) => supported,
        sendTouch: (_, id, action, x, y) =>
            recorded.add((id: id, action: action, x: x, y: y)),
      );

      expect(bindings.canTouch(nullptr), isFalse);

      supported = 1;
      expect(bindings.canTouch(nullptr), isTrue);

      bindings.sendTouch(nullptr, 7, TouchAction.down, 100, 200);
      bindings.sendTouch(nullptr, 7, TouchAction.move, 150, 250);
      bindings.sendTouch(nullptr, 7, TouchAction.up, 150, 250);
      bindings.sendTouch(nullptr, 8, TouchAction.cancel, 300, 400);

      expect(recorded, [
        (id: 7, action: 0, x: 100, y: 200),
        (id: 7, action: 2, x: 150, y: 250),
        (id: 7, action: 1, x: 150, y: 250),
        (id: 8, action: 3, x: 300, y: 400),
      ]);
    });
  });
}
