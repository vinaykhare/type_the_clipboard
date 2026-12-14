import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:type_the_clipboard/core/snip_geometry.dart';

/// The snip's drag arithmetic.
///
/// A wrong box returns a perfectly valid picture of the wrong area, with no
/// error anywhere. Both reported snip bugs were exactly this: the picture was
/// laid out at one size while the selection was mapped with another, so every
/// drag landed to the right of where it was drawn.
void main() {
  group('fitImageBox', () {
    test('keeps the image shape inside a wide window', () {
      // A 16:9 image in a 1200x700 area: the width limits it (1200/16*9=675).
      final box = fitImageBox(const Size(1200, 700), 3840, 2160);
      expect(box.width / box.height, closeTo(16 / 9, 0.001));
      expect(box.width, 1200);
      expect(box.height, closeTo(675, 0.01));
    });

    test('keeps the image shape inside a tall window', () {
      final box = fitImageBox(const Size(400, 900), 3840, 2160);
      expect(box.width, 400);
      expect(box.width / box.height, closeTo(16 / 9, 0.001));
    });

    test('has no area when there is no room', () {
      expect(fitImageBox(Size.zero, 100, 100), Size.zero);
      expect(fitImageBox(const Size(100, 100), 0, 100), Size.zero);
    });
  });

  group('drawnToImage', () {
    test('a drag at the top-left maps to the image top-left', () {
      const box = Size(800, 450);
      final r = drawnToImage(
        const Rect.fromLTWH(0, 0, 80, 45),
        box,
        1600,
        900,
      );
      expect(r.left, 0);
      expect(r.top, 0);
      expect(r.width, 160);
      expect(r.height, 90);
    });

    test('a drag on the right edge stays on the right edge', () {
      // The reported failure: a selection drawn at the right of the picture
      // came back further right than drawn, because the box was stretched.
      const box = Size(800, 450);
      final r = drawnToImage(
        const Rect.fromLTWH(700, 100, 100, 50),
        box,
        1600,
        900,
      );
      expect(r.right, 1600);
      expect(r.left, 1400);
    });

    test('a drag at the bottom maps inside the image', () {
      const box = Size(800, 450);
      final r = drawnToImage(
        const Rect.fromLTWH(0, 400, 800, 50),
        box,
        1600,
        900,
      );
      expect(r.bottom, 900,
          reason: 'bottom of the picture is the image bottom');
    });

    test('the mapping is the same whether the box is small or large', () {
      // Whatever size the dialog ends up at, the same relative drag must pick
      // the same relative area. This is the regression that caused the shift.
      const drag = Rect.fromLTWH(200, 100, 400, 200);
      final small = drawnToImage(drag, const Size(800, 450), 1600, 900);
      final large = drawnToImage(
        const Rect.fromLTWH(400, 200, 800, 400),
        const Size(1600, 900),
        1600,
        900,
      );
      expect(small.left, large.left);
      expect(small.top, large.top);
      expect(small.width, large.width);
      expect(small.height, large.height);
    });
  });
}
