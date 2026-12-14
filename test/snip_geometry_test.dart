import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:type_the_clipboard/core/snip_geometry.dart';

/// Geometry for the snip overlay.
///
/// The runner is PerMonitorV2 DPI-aware, so the overlay's logical pixels are
/// not the physical pixels GDI captures. A mistake here captures an offset,
/// undersized image without any error, so the arithmetic is pinned.
void main() {
  group('physicalScaleFor', () {
    test('is 1 at 100% scaling', () {
      expect(
        physicalScaleFor(logicalWidth: 1920, viewWidth: 1920),
        closeTo(1.0, 1e-9),
      );
    });

    test('is 1.25 at 125% scaling', () {
      expect(
        physicalScaleFor(logicalWidth: 1536, viewWidth: 1920),
        closeTo(1.25, 1e-9),
      );
    });

    test('is 1.5 at 150% scaling', () {
      expect(
        physicalScaleFor(logicalWidth: 1280, viewWidth: 1920),
        closeTo(1.5, 1e-9),
      );
    });

    test('falls back to 1 rather than dividing by zero', () {
      expect(physicalScaleFor(logicalWidth: 0, viewWidth: 1920), 1);
      expect(physicalScaleFor(logicalWidth: 1920, viewWidth: 0), 1);
    });
  });

  group('toPhysical', () {
    test('passes a rect through unchanged at 100%', () {
      final r = toPhysical(const math.Rectangle<num>(10, 20, 100, 50), 1.0);
      expect(r.left, 10);
      expect(r.top, 20);
      expect(r.width, 100);
      expect(r.height, 50);
    });

    test('scales a rect at 125%', () {
      final r =
          toPhysical(const math.Rectangle<num>(100, 200, 400, 100), 1.25);
      expect(r.left, 125);
      expect(r.top, 250);
      expect(r.width, 500);
      expect(r.height, 125);
    });

    test('rounds outward so no edge pixel is lost', () {
      // 10.4 -> 10, 20.6 -> 21: a floor/ceil pair keeps every edge pixel.
      final r = toPhysical(
        const math.Rectangle<num>(10.4, 20.6, 5.4, 5.4),
        1.0,
      );
      expect(r.left, 10);
      expect(r.top, 20);
      // right = 15.8 -> 16, bottom = 26.0 -> 26
      expect(r.right, 16);
      expect(r.bottom, 26);
    });
  });

  group('normaliseDrag', () {
    test('keeps a forward drag as-is', () {
      final r = normaliseDrag(const Offset(10, 10), const Offset(60, 40));
      expect(r.left, 10);
      expect(r.top, 10);
      expect(r.width, 50);
      expect(r.height, 30);
    });

    test('turns an upward-left drag into a positive rect', () {
      final r = normaliseDrag(const Offset(60, 40), const Offset(10, 10));
      expect(r.left, 10);
      expect(r.top, 10);
      expect(r.width, 50);
      expect(r.height, 30);
    });

    test('handles a drag that crosses both axes', () {
      final r = normaliseDrag(const Offset(60, 10), const Offset(10, 40));
      expect(r.left, 10);
      expect(r.top, 10);
      expect(r.width, 50);
      expect(r.height, 30);
    });
  });

  group('clampTo', () {
    const bounds = math.Rectangle<num>(0, 0, 800, 600);

    test('leaves an inside rect alone', () {
      final r = clampTo(const math.Rectangle<num>(10, 10, 100, 100), bounds);
      expect(r, const math.Rectangle<num>(10, 10, 100, 100));
    });

    test('clips a rect that spills past the right and bottom', () {
      final r = clampTo(const math.Rectangle<num>(700, 500, 400, 400), bounds);
      expect(r.right, 800);
      expect(r.bottom, 600);
    });

    test('clips a rect that starts outside the top-left', () {
      final r = clampTo(const math.Rectangle<num>(-50, -50, 200, 200), bounds);
      expect(r.left, 0);
      expect(r.top, 0);
    });
  });

  group('isUsableRegion', () {
    test('rejects a stray click', () {
      expect(
        isUsableRegion(const math.Rectangle<num>(10, 10, 3, 3)),
        isFalse,
      );
    });

    test('rejects a zero-area drag', () {
      expect(
        isUsableRegion(const math.Rectangle<num>(10, 10, 0, 0)),
        isFalse,
      );
    });

    test('accepts a deliberate drag', () {
      expect(
        isUsableRegion(const math.Rectangle<num>(10, 10, 200, 100)),
        isTrue,
      );
    });
  });
}
