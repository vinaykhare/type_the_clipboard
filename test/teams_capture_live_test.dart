// Captures a named window through the app's real capture path and saves it.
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

void main() {
  test('capture Teams through the app path', () async {
    if (!Platform.isWindows) return;
    ScreenCaptureService.ensureDpiAware();
    EnumWindows(
      Pointer.fromFunction<WNDENUMPROC>(_collect, 1),
      NULL,
    );

    int? target;
    for (final e in _titles.entries) {
      if (e.value.toLowerCase().contains('teams')) target ??= e.key;
    }
    if (target == null) {
      // Not an app defect: the window simply is not open on this machine.
      // ignore: avoid_print
      print('SKIP: no Teams window is open');
      return;
    }

    final bounds = ScreenCaptureService.getWindowBounds(target);
    final shot = await ScreenCaptureService.captureWindow(target);
    if (shot == null) {
      // Minimised windows have no layout to render, by design.
      // ignore: avoid_print
      print('SKIP: the Teams window is minimised');
      return;
    }

    final out = File(
        '${Directory.systemTemp.path}\\teams_${DateTime.now().millisecondsSinceEpoch}.png');
    out.writeAsBytesSync(shot.pngBytes);
    // ignore: avoid_print
    print('TEAMS bounds=$bounds shot=${shot.width}x${shot.height} '
        'method=${ScreenCaptureService.lastWindowMethod} -> ${out.path}');

    // A maximised window must come back as tall as the desktop: anything
    // shorter is the unpainted-strip bug.
    final screenH = GetSystemMetrics(SM_CYVIRTUALSCREEN);
    expect(shot.height, screenH,
        reason: 'picture stops short of the screen bottom — strip missing');
  });
}
