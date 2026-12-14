import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:type_the_clipboard/services/screen_capture_service.dart';
import 'package:win32/win32.dart';

final _titles = <int, String>{};

int _collect(int hwnd, int lParam) {
  if (IsWindowVisible(hwnd) != 0) {
    final len = GetWindowTextLength(hwnd);
    if (len > 0) {
      final buf = wsalloc(len + 1);
      try {
        GetWindowText(hwnd, buf, len + 1);
        _titles[hwnd] = buf.toDartString();
      } finally {
        free(buf);
      }
    }
  }
  return 1;
}

Future<(int, int)> _pngSize(Uint8List bytes) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  final d = await ui.ImageDescriptor.encoded(buffer);
  final size = (d.width, d.height);
  d.dispose();
  buffer.dispose();
  return size;
}

/// The attached picture must be the whole window.
///
/// Reported as "the attachment shows to line 30 while the text reached line
/// 62". The cause was that the attachment reused `captureSelectionOrWindow`,
/// which caps its picture at 720 px — fine for the OCR hint, wrong for what the
/// user is shown and what the model receives. On a maximised window the cap is
/// exactly half the picture.
void main() {
  test('the attachment is the whole window, not the OCR hint', () async {
    if (!Platform.isWindows) return;
    ScreenCaptureService.ensureDpiAware();
    EnumWindows(
      Pointer.fromFunction<WNDENUMPROC>(_collect, 1),
      NULL,
    );

    int? target;
    for (final e in _titles.entries) {
      if (IsZoomed(e.key) != 0) target = e.key;
    }
    if (target == null) {
      // ignore: avoid_print
      print('SKIP: no maximised window is open');
      return;
    }

    // What the app now attaches, and what it uses as the OCR hint.
    final full = await ScreenCaptureService.captureWindow(target);
    final hint = await ScreenCaptureService.captureSelectionOrWindow(target);
    if (full == null || hint == null) {
      // ignore: avoid_print
      print('SKIP: capture returned null');
      return;
    }
    final fullSize = await _pngSize(full.pngBytes);
    final hintSize = await _pngSize(hint.pngBytes);
    // ignore: avoid_print
    print('attached=${fullSize.$1}x${fullSize.$2} '
        'hint=${hintSize.$1}x${hintSize.$2}');

    // The two must not be the same picture: if they are, the attachment is
    // still the capped one and the bottom of the window is missing.
    expect(fullSize.$2, greaterThan(hintSize.$2),
        reason: 'the attachment is capped like the OCR hint');
    expect(hintSize.$2, lessThanOrEqualTo(720),
        reason: 'the OCR hint is no longer capped; the assumption changed');
  }, skip: !Platform.isWindows, timeout: const Timeout(Duration(minutes: 2)));
}
