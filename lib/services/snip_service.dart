import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'package:type_the_clipboard/services/ocr_service.dart';
import 'package:type_the_clipboard/services/screen_capture_service.dart';
import 'package:type_the_clipboard/views/snip_overlay.dart';

/// What a snip produced.
class SnipResult {
  /// Text read from the picture. Empty when OCR found nothing.
  final String text;

  /// The picture that was read: the whole window, or a crop of it.
  final Uint8List pngBytes;

  const SnipResult({required this.text, required this.pngBytes});

  bool get isEmpty => text.trim().isEmpty;
}

/// Reads a window as a picture, and lets the user focus on part of it.
///
/// The order is deliberate: **read first, crop second**. The earlier flow made
/// the drag a prerequisite, so a slip of the mouse silently lost the heading
/// the model needed, and a window read as a whole never got a second chance.
/// Now the window's text is read before the user is asked anything, and the
/// crop is a correction to an answer that already exists.
///
/// Built only on the proven capture path (`ScreenCaptureService`) and an
/// ordinary dialog. Earlier revisions captured the desktop, grew the app to a
/// full-screen window and drew the picture in a frozen overlay; every one of
/// those steps failed on a real desktop while the plain window capture kept
/// working.
class SnipService {
  /// Captures [hwnd], reads it, and offers to crop.
  ///
  /// Returns `null` when the window cannot be captured or the user cancels.
  /// A `SnipResult` whose text is empty but whose picture is present is a
  /// valid outcome: the image is then the only thing worth sending.
  static Future<SnipResult?> snip(
    BuildContext context, {
    required int hwnd,
    String? title,
    Future<void> Function()? enlargeWindow,
    Future<void> Function()? restoreWindow,
  }) async {
    if (!Platform.isWindows || hwnd == 0) return null;

    // Always capture the **whole** window here, never the caller's
    // prompt-sized screenshot.
    //
    // `captureSelectionOrWindow` caps the picture at 720 px, which is right for
    // a model attachment and is half of a maximised window. Reusing that capped
    // picture is what showed 30 of 64 lines in the picker, for every
    // application: the snip exists to read what the attachment left out.
    final shot = await ScreenCaptureService.captureWindow(hwnd);
    if (shot == null || shot.pngBytes.isEmpty) {
      debugPrint('[Snip] could not capture window $hwnd');
      return null;
    }
    debugPrint('[Snip] captured ${shot.width}x${shot.height} '
        '${shot.pngBytes.length} bytes via '
        '${ScreenCaptureService.lastWindowMethod}');

    // Read before asking anything. This is what makes the crop optional: by
    // the time the dialog opens there is already text to show.
    final wholeText = await OcrService.readText(shot.pngBytes) ?? '';
    debugPrint('[Snip] read ${wholeText.length} characters from the window');

    if (!context.mounted) return null;
    await enlargeWindow?.call();
    if (!context.mounted) {
      await restoreWindow?.call();
      return null;
    }

    // Decode before the dialog opens: the picker paints the picture in its
    // build, and decoding there would show an empty frame on first paint.
    await SnipPictureCache.prepare(shot.pngBytes);
    if (!context.mounted) {
      await restoreWindow?.call();
      return null;
    }

    SnipChoice? choice;
    try {
      choice = await showDialog<SnipChoice?>(
        context: context,
        barrierDismissible: false,
        builder: (context) => SnipPicker(
          image: shot.pngBytes,
          imageWidth: shot.width,
          imageHeight: shot.height,
          title: title,
          recognizedText: wholeText,
        ),
      );
    } finally {
      // Give the panel its shape back whether the user picked, cancelled or
      // the dialog threw.
      await restoreWindow?.call();
    }
    if (choice == null) return null;

    final region = choice.region;
    if (region == null) {
      // Whole window: the read is already done.
      return SnipResult(text: wholeText, pngBytes: shot.pngBytes);
    }

    final crop = ScreenCaptureService.cropPng(shot.pngBytes, null, region);
    if (crop == null) {
      debugPrint('[Snip] crop failed for $region');
      return SnipResult(text: wholeText, pngBytes: shot.pngBytes);
    }

    final inside = await OcrService.readText(crop.pngBytes) ?? '';
    debugPrint('[Snip] read ${inside.length} characters from '
        '${crop.width}x${crop.height}');
    return SnipResult(text: inside, pngBytes: crop.pngBytes);
  }
}
