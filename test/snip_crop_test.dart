import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:type_the_clipboard/services/screen_capture_service.dart';

/// Live test of the crop the snip depends on.
///
/// The snip shows the captured window and crops the rectangle the user dragged
/// out of it, **in image coordinates**. A wrong offset still yields a perfectly
/// valid PNG of the wrong place, so the text would be plausible and unrelated.
/// The picture here is drawn by the test — left half red, right half blue — so
/// the cropped colour proves which pixels came back.
void main() {
  late Uint8List image;
  const width = 400;
  const height = 200;

  setUpAll(() async {
    image = await _twoTonePng(width, height);
  });

  test(
    'crops by image coordinates, not screen coordinates',
    () async {
      final crop = ScreenCaptureService.cropPng(
        image,
        null,
        const math.Rectangle<int>(0, 0, 100, 100),
      );
      expect(crop, isNotNull, reason: 'crop of an image failed');
      expect(crop!.width, 100);
      expect(crop.height, 100);

      // Red: the left half. Had a screen origin been subtracted, the crop would
      // have come from elsewhere — or been empty.
      final c = await _centreColour(crop.pngBytes);
      expect(c.r, greaterThan(200), reason: 'expected red, got $c');
      expect(c.b, lessThan(60), reason: 'expected red, got $c');
    },
    skip: !Platform.isWindows,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'crops the region that was asked for',
    () async {
      final crop = ScreenCaptureService.cropPng(
        image,
        null,
        const math.Rectangle<int>(300, 0, 100, 100),
      );
      expect(crop, isNotNull);
      final c = await _centreColour(crop!.pngBytes);
      expect(c.b, greaterThan(200), reason: 'expected blue, got $c');
      expect(c.r, lessThan(60), reason: 'expected blue, got $c');
    },
    skip: !Platform.isWindows,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'refuses a zero-area crop',
    () {
      expect(
        ScreenCaptureService.cropPng(
          image,
          null,
          const math.Rectangle<int>(10, 10, 0, 0),
        ),
        isNull,
      );
    },
    skip: !Platform.isWindows,
  );
}

class _Colour {
  final int r;
  final int b;
  const _Colour(this.r, this.b);
  @override
  String toString() => 'r=$r b=$b';
}

/// Builds a PNG split vertically: red on the left, blue on the right.
Future<Uint8List> _twoTonePng(int width, int height) async {
  final pixels = Uint8List(width * height * 4);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      final i = (y * width + x) * 4;
      final leftSide = x < width ~/ 2;
      pixels[i] = leftSide ? 255 : 0;
      pixels[i + 1] = 0;
      pixels[i + 2] = leftSide ? 0 : 255;
      pixels[i + 3] = 255;
    }
  }
  final buffer = await ui.ImmutableBuffer.fromUint8List(pixels);
  final descriptor = ui.ImageDescriptor.raw(
    buffer,
    width: width,
    height: height,
    pixelFormat: ui.PixelFormat.rgba8888,
  );
  final codec = await descriptor.instantiateCodec();
  final frame = await codec.getNextFrame();
  final png = await frame.image.toByteData(format: ui.ImageByteFormat.png);
  final bytes = png!.buffer.asUint8List();
  frame.image.dispose();
  codec.dispose();
  descriptor.dispose();
  return bytes;
}

/// Colour at the centre of an encoded PNG.
Future<_Colour> _centreColour(Uint8List png) async {
  final codec = await ui.instantiateImageCodec(png);
  final frame = await codec.getNextFrame();
  final image = frame.image;
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  final bytes = data!.buffer.asUint8List();
  final x = image.width ~/ 2;
  final y = image.height ~/ 2;
  final i = (y * image.width + x) * 4;
  final colour = _Colour(bytes[i], bytes[i + 2]);
  image.dispose();
  codec.dispose();
  return colour;
}
