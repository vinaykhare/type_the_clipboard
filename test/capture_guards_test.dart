import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:type_the_clipboard/services/screen_capture_service.dart';
import 'package:type_the_clipboard/services/text_extractor.dart';

/// The guards that stop a plausible-looking but wrong read.
void main() {
  group('isCopyResultValid', () {
    test('accepts text that replaced the old clipboard', () {
      expect(TextExtractor.isCopyResultValid('old', 'new'), isTrue);
    });

    test('accepts the first copy when the clipboard was empty', () {
      expect(TextExtractor.isCopyResultValid('', 'new'), isTrue);
      expect(TextExtractor.isCopyResultValid(null, 'new'), isTrue);
    });

    test('rejects an unchanged clipboard', () {
      // The window refused Ctrl+C. Its previous clipboard contents are not its
      // text, and must not be reported as if they were.
      expect(TextExtractor.isCopyResultValid('old', 'old'), isFalse);
    });

    test('rejects an empty or missing result', () {
      expect(TextExtractor.isCopyResultValid('old', ''), isFalse);
      expect(TextExtractor.isCopyResultValid('old', '   \n '), isFalse);
      expect(TextExtractor.isCopyResultValid('old', null), isFalse);
    });
  });

  group('looksBlank', () {
    Uint8List fill(int pixels, List<int> colour) {
      final bytes = Uint8List(pixels * 4);
      for (var i = 0; i < pixels; i++) {
        bytes[i * 4] = colour[0];
        bytes[i * 4 + 1] = colour[1];
        bytes[i * 4 + 2] = colour[2];
        bytes[i * 4 + 3] = max255;
      }
      return bytes;
    }

    test('detects a fully black or white bitmap', () {
      expect(ScreenCaptureService.looksBlank(fill(1000, [0, 0, 0])), isTrue);
      expect(ScreenCaptureService.looksBlank(fill(1000, [255, 255, 255])),
          isTrue);
    });

    test('accepts a bitmap with any variation', () {
      final bytes = fill(1000, [0, 0, 0]);
      bytes[4 * 500] = 200;
      expect(ScreenCaptureService.looksBlank(bytes), isFalse);
    });

    test('treats a buffer too small to hold a pixel as blank', () {
      expect(ScreenCaptureService.looksBlank(Uint8List(4)), isTrue);
    });
  });

}

const max255 = 255;
