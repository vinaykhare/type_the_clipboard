// Measures a window against what the capture produces. Run with:
//   dart run tool/measure_window.dart "Teams"
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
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

void main(List<String> args) {
  SetProcessDpiAwarenessContext(-4);
  EnumWindows(
    Pointer.fromFunction<EnumWindowsProc>(_collect, 1),
    NULL,
  );
  final needle = (args.isEmpty ? 'Teams' : args.first).toLowerCase();
  print('ALL ${_titles.length} windows:');
  for (final e in _titles.entries) {
    final r = calloc<RECT>();
    GetWindowRect(e.key, r);
    print('  ${e.key} "${e.value}" '
        '${r.ref.right - r.ref.left}x${r.ref.bottom - r.ref.top} '
        '@${r.ref.left},${r.ref.top}');
    free(r);
  }
  int? hwnd;
  for (final e in _titles.entries) {
    if (e.value.toLowerCase().contains(needle)) {
      print('WINDOW ${e.key} "${e.value}"');
      hwnd ??= e.key;
    }
  }
  if (hwnd == null) {
    print('no window');
    return;
  }

  final r = calloc<RECT>();
  GetWindowRect(hwnd, r);
  final wr = r.ref;
  print('WINDOWRECT L=${wr.left} T=${wr.top} '
      'W=${wr.right - wr.left} H=${wr.bottom - wr.top}');
  final windowW = wr.right - wr.left;
  final windowH = wr.bottom - wr.top;
  free(r);

  final p = calloc<RECT>();
  final dwmOk =
      DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, p, sizeOf<RECT>());
  final dr = p.ref;
  print('DWM(ok=$dwmOk) L=${dr.left} T=${dr.top} '
      'W=${dr.right - dr.left} H=${dr.bottom - dr.top}');
  free(p);

  final dpi = GetDpiForWindow(hwnd);
  final screenH = GetSystemMetrics(SM_CYVIRTUALSCREEN);
  final screenW = GetSystemMetrics(SM_CXVIRTUALSCREEN);
  print('DPI=$dpi SCREEN=${screenW}x$screenH');

  // What the window DC says it draws in.
  final dc = GetWindowDC(hwnd);
  final capW = GetDeviceCaps(dc, HORZRES);
  final capH = GetDeviceCaps(dc, VERTRES);
  print('WINDOWDC HORZRES=$capW VERTRES=$capH');
  ReleaseDC(hwnd, dc);

  // Does PrintWindow cover the window?
  final memDc = CreateCompatibleDC(0);
  final bitmap = CreateCompatibleBitmap(memDc, windowW, windowH);
  final old = SelectObject(memDc, bitmap);
  final ok = PrintWindow(hwnd, memDc, 2);
  print('PRINTWINDOW ok=$ok into ${windowW}x$windowH');
  SelectObject(memDc, old);
  DeleteObject(bitmap);
  DeleteDC(memDc);

  // A screen copy of exactly the window rectangle, for comparison.
  final screenDc = GetDC(NULL);
  final gdiMem = CreateCompatibleDC(screenDc);
  final gdiBmp = CreateCompatibleBitmap(screenDc, windowW, windowH);
  final gdiOld = SelectObject(gdiMem, gdiBmp);
  final copied = BitBlt(
      gdiMem, 0, 0, windowW, windowH, screenDc, wr.left, wr.top, SRCCOPY);
  print('BITBLT ok=$copied at ${wr.left},${wr.top} ${windowW}x$windowH');
  SelectObject(gdiMem, gdiOld);
  DeleteObject(gdiBmp);
  DeleteDC(gdiMem);
  ReleaseDC(NULL, screenDc);

  print('VERTICAL GAP: window bottom=${wr.top + windowH} '
      'screen=$screenH');
}
