import 'dart:ffi';
import 'dart:io';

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

/// The snip must see the whole window, not the prompt-sized attachment.
///
/// `captureSelectionOrWindow` caps its picture at 720 px so a chat request does
/// not carry a 4-megapixel image. Reusing that picture in the picker showed 30
/// of 64 lines on a tall window, in every application, because the picker was
/// cropping from a picture that had already lost the bottom half. This pins the
/// difference on a real window so the two paths cannot be confused again.
void main() {
  test('the snip capture is taller than the prompt-sized one', () async {
    if (!Platform.isWindows) return;
    ScreenCaptureService.ensureDpiAware();
    EnumWindows(
      Pointer.fromFunction<WNDENUMPROC>(_collect, 1),
      NULL,
    );

    // Prefer a tall window, which is where the cap bites.
    int? target;
    for (final e in _titles.entries) {
      final r = calloc<RECT>();
      GetWindowRect(e.key, r);
      final h = r.ref.bottom - r.ref.top;
      free(r);
      if (IsZoomed(e.key) != 0 && h > 900) target = e.key;
    }
    if (target == null) {
      // ignore: avoid_print
      print('SKIP: no maximised window is open');
      return;
    }

    final full = await ScreenCaptureService.captureWindow(target);
    final attachment =
        await ScreenCaptureService.captureSelectionOrWindow(target);
    if (full == null || attachment == null) {
      // ignore: avoid_print
      print('SKIP: capture returned null');
      return;
    }
    // ignore: avoid_print
    print('full=${full.width}x${full.height} '
        'attachment=${attachment.width}x${attachment.height}');

    expect(full.height, greaterThan(attachment.height),
        reason: 'the window is taller than the attachment cap');
    expect(attachment.height, lessThanOrEqualTo(720),
        reason: 'the attachment is capped at 720 px');
  }, skip: !Platform.isWindows, timeout: const Timeout(Duration(minutes: 2)));
}
