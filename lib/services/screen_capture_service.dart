import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:win32/win32.dart';

/// A screenshot of a region in **physical** screen pixels.
class ScreenCapture {
  final Uint8List pngBytes;
  final int width;
  final int height;

  const ScreenCapture({
    required this.pngBytes,
    required this.width,
    required this.height,
  });
}

/// Captures a region of the screen with GDI and encodes it as a PNG.
///
/// Used by the AI tab to send an image of the selection area together with
/// the captured text.
class ScreenCaptureService {
  /// Makes screen coordinates and copied pixels use the same space.
  ///
  /// **Call once at startup, before the first capture.** A DPI-unaware process
  /// is told the screen is 2560×1440 on a desktop whose framebuffer is
  /// 3840×2160. `GetWindowRect` then returns rectangles in the smaller space
  /// while `BitBlt` copies from the larger one, so a captured window lands at
  /// 67% of the right position and size: the picture is of the wrong area, and
  /// of the right window only by accident.
  ///
  /// `windows/runner/main.cpp` sets `PerMonitorV2` before the window is created,
  /// which is the correct place. This repeats it from Dart because a manifest
  /// setting is silently ignored when the process was launched by something that
  /// already chose a context — and the symptom is not an error, it is a
  /// plausible screenshot of the wrong thing.
  ///
  /// Returns `true` when the context was set (or was already PerMonitorV2).
  static bool ensureDpiAware() {
    if (!Platform.isWindows) return false;
    try {
      // -4 is DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2.
      final ok = SetProcessDpiAwarenessContext(-4) != 0;
      if (!ok) {
        final err = GetLastError();
        // ERROR_ACCESS_DENIED: the context is already set, which is fine.
        debugPrint('[ScreenCapture] DPI context not set (err=$err); '
            'captures may be offset if the process is not DPI-aware');
      }
      return ok;
    } catch (e) {
      debugPrint('[ScreenCapture] could not set the DPI context: $e');
      return false;
    }
  }

  /// Which API produced the last window capture. Logged so a report of "the
  /// snip is wrong again" says whether the coordinate-free path ran or the
  /// screen-relative fallback did.
  static String _lastWindowMethod = 'none';

  /// Which API produced the last window capture, for the log.
  static String get lastWindowMethod => _lastWindowMethod;

  /// Screenshot of the whole window [hwnd].
  ///
  /// Deliberately **not** "photograph the screen where the window sits". Two
  /// APIs are tried, in this order:
  ///
  /// 1. [`PrintWindow`] with `PW_RENDERFULLCONTENT`. The window draws itself
  ///    into a bitmap sized from its **own** bounds and its **own** DPI, so no
  ///    screen coordinate is involved anywhere. That is the point: a monitor
  ///    change, a DPI change or a stale virtual-screen metric cannot offset it,
  ///    because nothing is offset. Whatever is in front of the window (this
  ///    app's panel, an "Action Blocked" notice) is not part of the window, so
  ///    it cannot appear in the picture either.
  ///
  /// 2. GDI `BitBlt` of the window's screen rectangle — the previous behaviour.
  ///    Kept because some windows refuse to render themselves: a few
  ///    Citrix / Java / older Win32 windows return success with a blank bitmap.
  ///    That case is detected and the screen copy used instead.
  static Future<ScreenCapture?> captureWindow(int hwnd) async {
    if (hwnd == 0) return null;

    final printed = await _captureWindowWithPrintWindow(hwnd);
    if (printed != null) {
      _lastWindowMethod = 'PrintWindow';
      return printed;
    }

    final rect = getWindowBounds(hwnd);
    if (rect == null) return null;
    debugPrint('[ScreenCapture] PrintWindow unavailable for $hwnd; '
        'copying the screen at $rect '
        '(virtual ${GetSystemMetrics(SM_CXVIRTUALSCREEN)}'
        'x${GetSystemMetrics(SM_CYVIRTUALSCREEN)})');
    final shot = await captureRegion(rect);
    if (shot != null) _lastWindowMethod = 'GDI';
    return shot;
  }

  /// Asks the window to draw itself; `null` when it will not.
  ///
  /// The bitmap is the size of the window in **its** pixels: reported bounds
  /// multiplied by its own DPI, because a per-monitor-aware process gets
  /// `GetWindowRect` in the *calling thread's* DPI context, which need not be
  /// the window's monitor after a monitor change.
  ///
  /// The GDI handles are released before the PNG encode starts: holding a
  /// window DC across a process launch blocks the target's own painting, and
  /// the target painting is exactly what the next capture needs.
  static Future<ScreenCapture?> _captureWindowWithPrintWindow(int hwnd) async {
    final _RawCapture? captured;
    try {
      captured = _printWindowToBmp(hwnd);
    } catch (e, s) {
      debugPrint('[ScreenCapture] PrintWindow failed: $e\n$s');
      return null;
    }
    if (captured == null) return null;
    debugPrint('[ScreenCapture] PrintWindow gave a '
        '${captured.width}x${captured.height} window picture');
    return _encode(captured);
  }

  /// The window's pixels as a BMP image, or `null` when it will not render.
  ///
  /// The bitmap is the part of the window that is **on screen**, not the raw
  /// `GetWindowRect`. A maximised window is positioned at `-8,-8` so its
  /// invisible resize borders hang off the edges; Chromium (Chrome, and every
  /// PWA built from it — Teams, Outlook, WhatsApp Web) paints through a child
  /// render window that stops at the screen edge. `PrintWindow` then reports
  /// success while leaving the off-screen strip untouched, and that strip is
  /// the "missing bottom of the window" at the exact height of the window
  /// frame. Clipping the bitmap to the screen means there is no unpainted
  /// strip to lose.
  static _RawCapture? _printWindowToBmp(int hwnd) {
    if (IsWindow(hwnd) == 0) return null;
    if (IsIconic(hwnd) != 0) return null; // Minimised: no layout to render.

    final rect = calloc<RECT>();
    final windowDc = GetWindowDC(hwnd);
    if (windowDc == 0) {
      free(rect);
      return null;
    }
    final memDc = CreateCompatibleDC(windowDc);
    var bitmap = 0;
    var old = 0;
    try {
      if (GetWindowRect(hwnd, rect) == 0) return null;
      final frameLeft = rect.ref.left;
      final frameTop = rect.ref.top;
      final frameWidth = rect.ref.right - frameLeft;
      final frameHeight = rect.ref.bottom - frameTop;
      if (frameWidth <= 0 || frameHeight <= 0) return null;
      if (frameWidth * frameHeight > 100000000) {
        // 100 MP: a window this large is a broken size, not a document.
        debugPrint('[ScreenCapture] refusing a ${frameWidth}x$frameHeight '
            'window');
        return null;
      }

      // How much of the frame is inside the visible desktop.
      final visible = visibleFrame(
        frameLeft,
        frameTop,
        frameWidth,
        frameHeight,
        screenLeft: GetSystemMetrics(SM_XVIRTUALSCREEN),
        screenTop: GetSystemMetrics(SM_YVIRTUALSCREEN),
        screenWidth: GetSystemMetrics(SM_CXVIRTUALSCREEN),
        screenHeight: GetSystemMetrics(SM_CYVIRTUALSCREEN),
      );
      if (visible.width <= 0 || visible.height <= 0) return null;

      bitmap = CreateCompatibleBitmap(windowDc, visible.width, visible.height);
      if (bitmap == 0) return null;
      old = SelectObject(memDc, bitmap);

      // Paint at the visible size. `PrintWindow` draws the window from its own
      // origin, so the off-screen part simply cannot appear; asking for a
      // bigger bitmap is what produced an unpainted strip.
      const pwRenderFullContent = 2;
      final printed = PrintWindow(hwnd, memDc, pwRenderFullContent);

      final pixels =
          _grabBitmap(memDc, bitmap, visible.width, visible.height);
      if (printed == 0) {
        debugPrint('[ScreenCapture] PrintWindow returned 0 for $hwnd');
        return null;
      }
      if (pixels == null) return null;
      if (looksBlank(pixels)) {
        // Success code, empty picture: the window declined to render.
        debugPrint('[ScreenCapture] PrintWindow produced a blank bitmap '
            'for $hwnd; falling back to the screen');
        return null;
      }
      return _RawCapture(
        _buildBmp(pixels, visible.width, visible.height),
        visible.width,
        visible.height,
      );
    } finally {
      if (bitmap != 0) SelectObject(memDc, old);
      if (bitmap != 0) DeleteObject(bitmap);
      DeleteDC(memDc);
      ReleaseDC(hwnd, windowDc);
      free(rect);
    }
  }

  /// The part of a frame rectangle that lies on the virtual desktop.
  ///
  /// Pure so the clipping is testable without a window: this is the arithmetic
  /// that decides whether the picture covers the whole window or stops short
  /// of it.
  @visibleForTesting
  static math.Rectangle<int> visibleFrame(
    int left,
    int top,
    int width,
    int height, {
    required int screenLeft,
    required int screenTop,
    required int screenWidth,
    required int screenHeight,
  }) {
    final right = left + width;
    final bottom = top + height;
    final visibleLeft = left < screenLeft ? screenLeft : left;
    final visibleTop = top < screenTop ? screenTop : top;
    final visibleRight =
        right > screenLeft + screenWidth ? screenLeft + screenWidth : right;
    final visibleBottom =
        bottom > screenTop + screenHeight ? screenTop + screenHeight : bottom;
    final w = visibleRight - visibleLeft;
    final h = visibleBottom - visibleTop;
    if (w <= 0 || h <= 0) return math.Rectangle<int>(0, 0, 0, 0);
    return math.Rectangle<int>(visibleLeft, visibleTop, w, h);
  }

  /// The window's own pixels per logical unit on its own monitor.
  ///
  /// `GetSystemMetrics` answers for the whole desktop, which is wrong the
  /// moment two monitors differ — and wrong again after a resolution change
  /// that has not propagated yet. `GetDpiForWindow` asks the window.
  @visibleForTesting
  static double windowScale(int hwnd) {
    try {
      final dpi = GetDpiForWindow(hwnd);
      if (dpi > 0) return dpi / 96.0;
    } catch (e) {
      debugPrint('[ScreenCapture] GetDpiForWindow failed: $e');
    }
    return 1.0;
  }

  /// Whether a BGRA buffer holds one flat colour.
  ///
  /// A refused `PrintWindow` still returns a bitmap — entirely black or
  /// entirely transparent — so the copy has to be judged, not just numbered.
  /// A sampling grid is enough: real window content is never uniform, and the
  /// full check would walk millions of pixels on every capture.
  @visibleForTesting
  static bool looksBlank(Uint8List bgra) {
    if (bgra.length < 8) return true;
    const stride = 4;
    final first = bgra[0];
    final second = bgra[1];
    final third = bgra[2];
    final pixels = bgra.length ~/ stride;
    final step = math.max(1, pixels ~/ 4096);
    for (var p = 0; p < pixels; p += step) {
      final i = p * stride;
      if (bgra[i] != first || bgra[i + 1] != second || bgra[i + 2] != third) {
        return false;
      }
    }
    return true;
  }

  /// BGRA pixels of the bitmap selected into [memDc].
  static Uint8List? _grabBitmap(int memDc, int bitmap, int width, int height) {
    final bi = calloc<BITMAPINFOHEADER>();
    final pixelBytes = width * height * 4;
    final pixels = calloc<Uint8>(pixelBytes);
    try {
      bi.ref
        ..biSize = sizeOf<BITMAPINFOHEADER>()
        ..biWidth = width
        ..biHeight = -height // top-down
        ..biPlanes = 1
        ..biBitCount = 32
        ..biCompression = BI_RGB;
      final lines = GetDIBits(
        memDc,
        bitmap,
        0,
        height,
        pixels,
        bi.cast<BITMAPINFO>(),
        DIB_RGB_COLORS,
      );
      if (lines == 0) return null;
      return Uint8List.fromList(pixels.asTypedList(pixelBytes));
    } finally {
      free(pixels);
      free(bi);
    }
  }

  /// Best-effort screen rectangle of the current text selection in [hwnd].
  ///
  /// Uses UI Automation, which reports bounding rectangles only for
  /// applications whose text pattern supports it (Word, RichEdit 8+, most
  /// WPF/UWP editors, Chromium). Returns `null` when unavailable, so callers
  /// must fall back to a window screenshot.
  static Future<math.Rectangle<int>?> getSelectionBounds(int hwnd) async {
    if (hwnd == 0 || !Platform.isWindows) return null;
    final script =
        'Add-Type -AssemblyName UIAutomationClient;'
        'Add-Type -AssemblyName UIAutomationTypes;'
        '\$hwnd = [IntPtr][long]$hwnd;'
        'try {'
        r'  $el = [System.Windows.Automation.AutomationElement]::FromHandle($hwnd);'
        '  if (\$null -eq \$el) { exit }'
        r'  $pattern = $null;'
        r'  if ($el.TryGetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern, [ref]$pattern)) {'
        r'    $ranges = $pattern.GetSelection();'
        r'    if ($ranges.Count -gt 0) {'
        r'      $rects = $ranges[0].GetBoundingRectangles();'
        r'      if ($rects.Count -ge 4) {'
        r'        $x1 = [double]::MaxValue; $y1 = [double]::MaxValue; $x2 = 0.0; $y2 = 0.0;'
        r'        for ($i = 0; $i + 3 -lt $rects.Count; $i += 4) {'
        r'          $x1 = [Math]::Min($x1, $rects[$i]);'
        r'          $y1 = [Math]::Min($y1, $rects[$i + 1]);'
        r'          $x2 = [Math]::Max($x2, $rects[$i] + $rects[$i + 2]);'
        r'          $y2 = [Math]::Max($y2, $rects[$i + 1] + $rects[$i + 3]);'
        '        }'
        '        if (\$x2 -gt \$x1 -and \$y2 -gt \$y1) {'
        '          "{0},{1},{2},{3}" -f [int]\$x1, [int]\$y1, [int]\$x2, [int]\$y2'
        '        }'
        '      }'
        '    }'
        '  }'
        '} catch { }';
    try {
      final result = await Process.run(
        'powershell',
        ['-NoProfile', '-NonInteractive', '-Command', script],
        stdoutEncoding: utf8,
      ).timeout(const Duration(seconds: 6));
      final parts = result.stdout.toString().trim().split(',');
      if (parts.length != 4) return null;
      final values = parts.map((p) => double.tryParse(p.trim())).toList();
      if (values.any((v) => v == null)) return null;
      final rect = math.Rectangle<int>(
        values[0]!.round(),
        values[1]!.round(),
        (values[2]! - values[0]!).round(),
        (values[3]! - values[1]!).round(),
      );
      return rect.width > 0 && rect.height > 0 ? rect : null;
    } catch (e) {
      debugPrint('[ScreenCapture] getSelectionBounds failed: $e');
      return null;
    }
  }

  /// Screenshot of the current selection in [hwnd] with a margin, falling
  /// back to the top of the window when the selection bounds are unknown.
  static Future<ScreenCapture?> captureSelectionOrWindow(int hwnd) async {
    final windowRect = getWindowBounds(hwnd);
    if (windowRect == null) return null;

    final selection = await getSelectionBounds(hwnd);
    if (selection == null) {
      return captureRegion(
        math.Rectangle<int>(
          windowRect.left,
          windowRect.top,
          windowRect.width,
          math.min(windowRect.height, 720),
        ),
      );
    }

    // Grow the selection by a margin so surrounding context is visible.
    final padX = math.max(48, (selection.width * 0.08).round());
    final padY = math.max(32, (selection.height * 0.5).round());
    final left = (selection.left - padX).clamp(windowRect.left, windowRect.right);
    final top = (selection.top - padY).clamp(windowRect.top, windowRect.bottom);
    final right =
        (selection.right + padX).clamp(windowRect.left, windowRect.right);
    final bottom =
        (selection.bottom + padY).clamp(windowRect.top, windowRect.bottom);
    return captureRegion(
      math.Rectangle<int>(left, top, right - left, bottom - top),
    );
  }

  /// Crops [region] out of an existing full-screen PNG of [screenBounds].
  ///
  /// Used by the snip: the desktop is captured once, frozen, and shown as the
  /// overlay background, so the crop must come from *that* image. Recapturing
  /// the screen after the drag would read whatever is there now — a clock, a
  /// video, a log that scrolled — and the text would no longer match the
  /// picture the user selected.
  /// Crops [region] out of an existing PNG.
  ///
  /// [screenBounds] maps absolute screen coordinates onto the image's own
  /// coordinates; pass `null` when [region] is already expressed in **image**
  /// pixels (the snip crops a window capture that way).
  static ScreenCapture? cropPng(
    Uint8List pngBytes,
    math.Rectangle<int>? screenBounds,
    math.Rectangle<int> region,
  ) {
    final originX = screenBounds?.left ?? 0;
    final originY = screenBounds?.top ?? 0;
    // Clamp to the image only when its size is known from the screen bounds;
    // otherwise the crop is trusted and the PowerShell step reports failure.
    final maxW = screenBounds?.width ?? region.right - originX;
    final maxH = screenBounds?.height ?? region.bottom - originY;
    final left = (region.left - originX).clamp(0, maxW);
    final top = (region.top - originY).clamp(0, maxH);
    final right = (region.right - originX).clamp(0, maxW);
    final bottom = (region.bottom - originY).clamp(0, maxH);
    final width = right - left;
    final height = bottom - top;
    if (width <= 0 || height <= 0) return null;

    final dir = Directory.systemTemp.createTempSync('ttc_crop_');
    final inFile = File('${dir.path}${Platform.pathSeparator}screen.png');
    final outPath = '${dir.path}${Platform.pathSeparator}crop.png';
    try {
      inFile.writeAsBytesSync(pngBytes, flush: true);
      String quote(String v) => "'${v.replaceAll("'", "''")}'";
      final script = 'Add-Type -AssemblyName System.Drawing\n'
          'try {\n'
          '  \$img = [System.Drawing.Image]::FromFile(${quote(inFile.path)})\n'
          '  try {\n'
          '    \$rect = New-Object System.Drawing.Rectangle($left, $top, '
          '$width, $height)\n'
          '    \$bmp = New-Object System.Drawing.Bitmap($width, $height)\n'
          '    try {\n'
          '      \$g = [System.Drawing.Graphics]::FromImage(\$bmp)\n'
          '      try {\n'
          '        # Copy pixels one for one: no smoothing.\n'
          '        \$g.InterpolationMode = '
          '[System.Drawing.Drawing2D.InterpolationMode]::NearestNeighbor\n'
          '        \$src = New-Object System.Drawing.Rectangle(0, 0, '
          '$width, $height)\n'
          '        \$g.DrawImage(\$img, \$src, \$rect, '
          '[System.Drawing.GraphicsUnit]::Pixel)\n'
          '      } finally { \$g.Dispose() }\n'
          '      \$bmp.Save(${quote(outPath)}, '
          '[System.Drawing.Imaging.ImageFormat]::Png)\n'
          '    } finally { \$bmp.Dispose() }\n'
          '  } finally { \$img.Dispose() }\n'
          '} catch { [Console]::Error.Write(\$_.Exception.Message); exit 1 }\n';
      final result = Process.runSync(
        'powershell',
        [
          '-NoProfile',
          '-NonInteractive',
          '-EncodedCommand',
          base64Encode(_utf16le(script)),
        ],
      );
      final outFile = File(outPath);
      if (result.exitCode != 0 || !outFile.existsSync()) {
        debugPrint('[ScreenCapture] crop failed: ${result.stderr}');
        return null;
      }
      final bytes = outFile.readAsBytesSync();
      return ScreenCapture(pngBytes: bytes, width: width, height: height);
    } catch (e) {
      debugPrint('[ScreenCapture] cropPng failed: $e');
      return null;
    } finally {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {
        // Temp cleanup is best-effort.
      }
    }
  }


  /// UTF-16LE bytes for `-EncodedCommand`, which avoids PowerShell's quoting
  /// rules mangling a script that contains paths and `$` variables.
  static Uint8List _utf16le(String script) {
    final units = script.codeUnits;
    final bytes = Uint8List(units.length * 2);
    for (var i = 0; i < units.length; i++) {
      bytes[i * 2] = units[i] & 0xFF;
      bytes[i * 2 + 1] = units[i] >> 8;
    }
    return bytes;
  }

  /// Screenshot of [hwnd] from its top-left corner down to [maxHeight]
  /// physical pixels (keeps prompts small for tall documents).
  static Future<ScreenCapture?> captureWindowTop(int hwnd, int maxHeight) async {
    final rect = getWindowBounds(hwnd);
    if (rect == null) return null;
    final clipped = math.Rectangle<int>(
      rect.left,
      rect.top,
      rect.width,
      math.min(rect.height, maxHeight),
    );
    return captureRegion(clipped);
  }

  /// Window bounds in physical pixels (including the non-client frame),
  /// clamped to the virtual screen. Returns `null` if [hwnd] is invalid.
  ///
  /// **The physical pixels are the caller's.** A per-monitor-aware process
  /// receives `DwmGetWindowAttribute` / `GetWindowRect` in the DPI context of
  /// *the calling thread*, which is not the target's monitor when the target
  /// sits elsewhere. `BitBlt` from the desktop DC always copies in the
  /// primary monitor's pixels. When those two disagree the copy lands offset
  /// and undersized — the failure that returned after a resolution change.
  ///
  /// The bounds are therefore scaled by the ratio of the two DPIs before they
  /// are used as a source rectangle. `null` is returned when no conversion
  /// keeps them on the desktop, because a region outside it captures the
  /// wrong place rather than failing.
  static math.Rectangle<int>? getWindowBounds(int hwnd) {
    if (hwnd == 0) return null;
    final p = calloc<RECT>();
    try {
      // DWM extended bounds include the invisible frame on Win10/11.
      var ok = DwmGetWindowAttribute(
        hwnd,
        DWMWA_EXTENDED_FRAME_BOUNDS,
        p,
        sizeOf<RECT>(),
      );
      if (ok != 0 || GetWindowRect(hwnd, p) == 0) {
        if (GetWindowRect(hwnd, p) == 0) return null;
      }
      final r = p.ref;
      // Already physical pixels on a per-monitor-aware thread. Multiplying by
      // the DPI scale here (as an earlier revision did) double-counted it and
      // pushed the region off the window.
      final left = r.left;
      final top = r.top;
      final right = r.right;
      final bottom = r.bottom;

      final screenW = GetSystemMetrics(SM_CXVIRTUALSCREEN);
      final screenH = GetSystemMetrics(SM_CYVIRTUALSCREEN);
      final originX = GetSystemMetrics(SM_XVIRTUALSCREEN);
      final originY = GetSystemMetrics(SM_YVIRTUALSCREEN);

      final clampedLeft = left.clamp(originX, originX + screenW);
      final clampedTop = top.clamp(originY, originY + screenH);
      final clampedRight = right.clamp(originX, originX + screenW);
      final clampedBottom = bottom.clamp(originY, originY + screenH);
      final w = clampedRight - clampedLeft;
      final h = clampedBottom - clampedTop;
      if (w <= 0 || h <= 0) return null;
      return math.Rectangle<int>(clampedLeft, clampedTop, w, h);
    } finally {
      free(p);
    }
  }

  /// Captures [region] and returns it as PNG bytes.
  static Future<ScreenCapture?> captureRegion(
    math.Rectangle<int> region,
  ) async {
    final capture = _captureWithGdi(region);
    if (capture == null) return null;
    return _encode(capture);
  }

  /// Writes [capture] as a BMP, asks PowerShell for a PNG, and returns the PNG.
  ///
  /// Shared by the screen copy and the window copy so both produce the same
  /// kind of file: the GPT vision path, the OCR bridge and `cropPng` all
  /// expect a PNG, and a second encoder would drift from this one.
  static Future<ScreenCapture?> _encode(_RawCapture capture) async {
    try {
      final temp = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}'
        'ttc_capture_${DateTime.now().microsecondsSinceEpoch}.bmp',
      );
      try {
        await temp.writeAsBytes(capture.bmpBytes, flush: true);
        final pngPath = '${temp.path}.png';
        final png = await Process.run(
          'powershell',
          ['-NoProfile', '-NonInteractive', '-Command', _encodeScript(temp, pngPath)],
        );
        if (png.exitCode != 0) {
          debugPrint('[ScreenCapture] PNG encode failed: ${png.stderr}');
          return null;
        }
        final pngFile = File(pngPath);
        final bytes = await pngFile.readAsBytes();
        await pngFile.delete();
        return ScreenCapture(
          pngBytes: bytes,
          width: capture.width,
          height: capture.height,
        );
      } finally {
        if (await temp.exists()) await temp.delete();
      }
    } catch (e, s) {
      debugPrint('[ScreenCapture] capture failed: $e\n$s');
      return null;
    }
  }

  /// The captured region's bitmap, or `null` when the screen cannot be read.
  ///
  /// [region] is in **physical** pixels and is used as given: the caller has
  /// already converted it. Converting again here is how the original offset
  /// bug worked — `GetWindowRect` in one space, `BitBlt` source in another.
  /// Builds the PowerShell one-liner that converts [bmp] into [png].
  ///
  /// Paths are interpolated into the script as literals because
  /// `powershell -Command` treats everything after the script as commands
  /// rather than as `$args`.
  static String _encodeScript(File bmp, String png) {
    String q(String value) => "'${value.replaceAll("'", "''")}'";
    return 'Add-Type -AssemblyName System.Drawing;'
        '\$img = [System.Drawing.Image]::FromFile(${q(bmp.path)});'
        '\$img.Save(${q(png)}, [System.Drawing.Imaging.ImageFormat]::Png);'
        '\$img.Dispose();';
  }

  /// Grabs the pixels into a 32-bit BMP file image. Returns `null` on
  /// failure (e.g. a secure desktop or a locked session).
  static _RawCapture? _captureWithGdi(math.Rectangle<int> region) {
    final screenDc = GetDC(NULL);
    if (screenDc == 0) return null;
    final memDc = CreateCompatibleDC(screenDc);
    final bitmap = CreateCompatibleBitmap(screenDc, region.width, region.height);
    final old = SelectObject(memDc, bitmap);

    try {
      final copied = BitBlt(
        memDc,
        0,
        0,
        region.width,
        region.height,
        screenDc,
        region.left,
        region.top,
        SRCCOPY,
      );
      if (copied == 0) return null;

      final headerSize = sizeOf<BITMAPINFOHEADER>();
      final bi = calloc<BITMAPINFOHEADER>();
      final pixelBytes = region.width * region.height * 4;
      final pixels = calloc<Uint8>(pixelBytes);
      try {
        bi.ref
          ..biSize = headerSize
          ..biWidth = region.width
          ..biHeight = -region.height // top-down
          ..biPlanes = 1
          ..biBitCount = 32
          ..biCompression = BI_RGB;

        final lines = GetDIBits(
          memDc,
          bitmap,
          0,
          region.height,
          pixels,
          bi.cast<BITMAPINFO>(),
          DIB_RGB_COLORS,
        );
        if (lines == 0) return null;

        // GDI gives BGRA; BMP stores the same order, so copy as-is.
        final bmp = _buildBmp(
          Uint8List.fromList(pixels.asTypedList(pixelBytes)),
          region.width,
          region.height,
        );
        return _RawCapture(bmp, region.width, region.height);
      } finally {
        free(pixels);
        free(bi);
      }
    } finally {
      SelectObject(memDc, old);
      DeleteObject(bitmap);
      DeleteDC(memDc);
      ReleaseDC(NULL, screenDc);
    }
  }

  /// Builds a bottom-up 32-bit BMP with an alpha mask so it opens anywhere.
  static Uint8List _buildBmp(Uint8List bgra, int width, int height) {
    const fileHeaderSize = 14;
    const infoHeaderSize = 40;
    final stride = width * 4;
    final pixelSize = stride * height;
    final total = fileHeaderSize + infoHeaderSize + pixelSize;

    final bytes = Uint8List(total);
    final view = ByteData.view(bytes.buffer);

    // BITMAPFILEHEADER
    bytes[0] = 0x42; // 'B'
    bytes[1] = 0x4D; // 'M'
    view.setUint32(2, total, Endian.little);
    view.setUint32(10, fileHeaderSize + infoHeaderSize, Endian.little);

    // BITMAPINFOHEADER
    view.setUint32(14, infoHeaderSize, Endian.little);
    view.setInt32(18, width, Endian.little);
    view.setInt32(22, height, Endian.little); // positive = bottom-up
    view.setUint16(26, 1, Endian.little);
    view.setUint16(28, 32, Endian.little);
    view.setUint32(34, pixelSize, Endian.little);

    // Flip rows and force alpha to opaque.
    final offset = fileHeaderSize + infoHeaderSize;
    for (var y = 0; y < height; y++) {
      final srcRow = y * stride;
      final dstRow = offset + (height - 1 - y) * stride;
      for (var x = 0; x < width; x++) {
        final s = srcRow + x * 4;
        final d = dstRow + x * 4;
        bytes[d] = bgra[s];
        bytes[d + 1] = bgra[s + 1];
        bytes[d + 2] = bgra[s + 2];
        bytes[d + 3] = 255;
      }
    }
    return bytes;
  }
}

class _RawCapture {
  final Uint8List bmpBytes;
  final int width;
  final int height;

  _RawCapture(this.bmpBytes, this.width, this.height);
}
