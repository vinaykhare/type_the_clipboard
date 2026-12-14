import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:type_the_clipboard/views/ai_view.dart';

/// Sizing of the screenshot preview.
///
/// The preview once took the panel's width and was clipped at 110 px tall, so a
/// 16:9 screenshot showed only its top half. Two users read that as "the capture
/// is truncated", which sent them looking for a bug in the capture. The box must
/// therefore always have the image's shape, and never exceed the cap.
void main() {
  group('screenshotBox', () {
    test('a wide screenshot is capped by height and keeps its shape', () {
      final box = screenshotBox(
        image: const Size(1920, 1080),
        availableWidth: 328,
        maxHeight: 110,
      );
      expect(box.height, closeTo(110, 0.01));
      expect(
        box.width / box.height,
        closeTo(1920 / 1080, 0.001),
        reason: 'the preview must not be stretched or cropped',
      );
      expect(box.width, lessThan(328));
    });

    test('a tall screenshot is capped by height and keeps its shape', () {
      final box = screenshotBox(
        image: const Size(600, 1600),
        availableWidth: 328,
        maxHeight: 110,
      );
      expect(box.height, closeTo(110, 0.01));
      expect(
        box.width / box.height,
        closeTo(600 / 1600, 0.001),
        reason: 'contain fits the taller dimension; width follows from it',
      );
      expect(box.width, lessThan(328));
    });

    test('never exceeds the available width', () {
      final box = screenshotBox(
        image: const Size(4000, 100),
        availableWidth: 328,
        maxHeight: 110,
      );
      expect(box.width, lessThanOrEqualTo(328));
    });

    test('never exceeds the height cap', () {
      final box = screenshotBox(
        image: const Size(100, 4000),
        availableWidth: 328,
        maxHeight: 110,
      );
      expect(box.height, lessThanOrEqualTo(110));
    });

    test('a small image is not blown up', () {
      final box = screenshotBox(
        image: const Size(40, 20),
        availableWidth: 328,
        maxHeight: 110,
      );
      expect(box.width, 40);
      expect(box.height, 20);
    });

    test('a square image fits the smaller dimension', () {
      final box = screenshotBox(
        image: const Size(1000, 1000),
        availableWidth: 328,
        maxHeight: 110,
      );
      expect(box.width, closeTo(110, 0.01));
      expect(box.height, closeTo(110, 0.01));
    });

    test('degenerate sizes do not produce NaN or infinities', () {
      expect(
        screenshotBox(
          image: Size.zero,
          availableWidth: 328,
          maxHeight: 110,
        ),
        const Size(328, 110),
      );
      expect(
        screenshotBox(
          image: const Size(1920, 1080),
          availableWidth: 0,
          maxHeight: 110,
        ),
        const Size(0, 0),
      );
    });
  });
}
