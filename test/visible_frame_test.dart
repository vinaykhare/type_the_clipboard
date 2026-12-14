import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:type_the_clipboard/services/screen_capture_service.dart';

/// The frame-clipping arithmetic that decides whether a picture covers the
/// whole window.
///
/// A maximised window sits at `-8,-8` with its invisible resize borders off
/// the screen, and Chromium (Chrome and every PWA built from it — Teams,
/// Outlook, WhatsApp Web) paints through a render child that stops at the
/// screen edge. Asking `PrintWindow` for the raw frame size left that strip
/// unpainted, and the bottom of the window was missing at exactly the frame
/// border's height.
void main() {
  group('visibleFrame', () {
    test('a maximised window is clipped to the desktop', () {
      // 2560x1440 desktop, frame at -9,-9 sized 2518x1458.
      final r = ScreenCaptureService.visibleFrame(
        -9,
        -9,
        2518,
        1458,
        screenLeft: 0,
        screenTop: 0,
        screenWidth: 2560,
        screenHeight: 1440,
      );
      expect(r.left, 0);
      expect(r.top, 0);
      // 2518 wide from -9 ends at 2509, still inside a 2560-wide screen.
      expect(r.width, 2509);
      expect(r.height, 1440,
          reason: 'the frame ran 18 px past the bottom edge');
    });

    test('a window fully on screen is unchanged', () {
      final r = ScreenCaptureService.visibleFrame(
        100,
        80,
        1200,
        800,
        screenLeft: 0,
        screenTop: 0,
        screenWidth: 2560,
        screenHeight: 1440,
      );
      expect(r, const math.Rectangle<int>(100, 80, 1200, 800));
    });

    test('a window hanging off the right edge keeps its on-screen part', () {
      final r = ScreenCaptureService.visibleFrame(
        2300,
        100,
        600,
        400,
        screenLeft: 0,
        screenTop: 0,
        screenWidth: 2560,
        screenHeight: 1440,
      );
      expect(r.left, 2300);
      expect(r.width, 260);
    });

    test('a second monitor offset is respected', () {
      final r = ScreenCaptureService.visibleFrame(
        -100,
        50,
        300,
        200,
        screenLeft: -1920,
        screenTop: 0,
        screenWidth: 4480,
        screenHeight: 1440,
      );
      expect(r.left, -100, reason: 'inside the virtual desktop');
      expect(r.width, 300);
    });

    test('a window entirely off screen has no area', () {
      final r = ScreenCaptureService.visibleFrame(
        -32000,
        -32000,
        199,
        34,
        screenLeft: 0,
        screenTop: 0,
        screenWidth: 2560,
        screenHeight: 1440,
      );
      expect(r.width, 0);
      expect(r.height, 0);
    });
  });
}
