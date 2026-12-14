import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:type_the_clipboard/input_simulator.dart';

/// Cheap, cancellable guard shared by [TextExtractor] and the AI view.
class CaptureToken {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() => _cancelled = true;
}

/// What the AI tab should read from the focused window.
///
/// Persisted as `CaptureMode.key` in Settings.
enum CaptureMode {
  /// Whatever Typecraft can get: whole document when possible, otherwise the
  /// highlighted text. Used by the global hotkey.
  auto('auto', 'Automatic'),

  /// Only the highlighted text. Nothing is typed into the window.
  selection('selection', 'Selected text only'),

  /// The whole document, ignoring any selection.
  window('window', 'Whole window');

  final String key;
  final String label;

  const CaptureMode(this.key, this.label);

  static CaptureMode fromKey(String? key) => values.firstWhere(
        (mode) => mode.key == key,
        orElse: () => CaptureMode.auto,
      );
}

/// Captures text from a target window using the clipboard as a transport.
///
/// 1. Tries to copy the current selection.
/// 2. If nothing is selected, falls back to Select All + Copy.
/// 3. Returns `null` if no text could be extracted.
///
/// Every step has a hard timeout, because some applications (Word, Citrix)
/// silently swallow synthetic `Ctrl+C`, which would otherwise leave the
/// caller waiting forever.
class TextExtractor {
  static const Duration _focusDelay = Duration(milliseconds: 150);
  static const Duration _copyDelay = Duration(milliseconds: 250);
  static const Duration _selectAllDelay = Duration(milliseconds: 300);
  static const Duration _clipboardTimeout = Duration(seconds: 2);

  /// Captures text from [hwnd] using the clipboard as a transport.
  ///
  /// 1. Tries to copy the current selection.
  /// 2. If nothing is selected, falls back to Select All + Copy.
  /// 3. Returns `null` if no text could be extracted.
  ///
  /// Whatever was copied is **left on the clipboard** — Typecraft does not
  /// restore the previous contents, so the text it read is also available to
  /// the user (and to the clipboard history tab).
  ///
  /// Every step has a hard timeout, because some applications (Word, Citrix)
  /// silently swallow synthetic `Ctrl+C`, which would otherwise leave the
  /// caller waiting forever.
  static Future<String?> captureFromWindow(
    int hwnd, {
    CaptureToken? token,
  }) async {
    if (hwnd == 0 || (token?.isCancelled ?? false)) return null;

    final originalText = await _readClipboard();
    if (token?.isCancelled ?? false) return null;

    // Try the current selection first.
    final selected = await _copyText(hwnd, token);
    if (token?.isCancelled ?? false) return null;
    if (isCopyResultValid(originalText, selected)) return selected;

    // Fall back to selecting all visible text.
    InputSimulator.focusWindow(hwnd);
    await Future<void>.delayed(_focusDelay);
    if (token?.isCancelled ?? false) return null;

    await _sendKeys(hwnd, InputSimulator.selectAllViaShortcut, token);
    await Future<void>.delayed(_selectAllDelay);
    if (token?.isCancelled ?? false) return null;

    final allText = await _copyText(hwnd, token);
    if (token?.isCancelled ?? false) return null;
    if (isCopyResultValid(originalText, allText)) return allText;

    return null;
  }

  /// Selects everything in [hwnd] and copies it, ignoring any selection.
  ///
  /// This is what "read the whole window" means for apps with no richer
  /// interface (editors, browsers, Excel, PowerPoint): `Ctrl+A`, `Ctrl+C`.
  static Future<String?> captureAll(
    int hwnd, {
    CaptureToken? token,
  }) async {
    if (hwnd == 0 || (token?.isCancelled ?? false)) return null;
    final originalText = await _readClipboard();
    if (token?.isCancelled ?? false) return null;

    InputSimulator.focusWindow(hwnd);
    await Future<void>.delayed(_focusDelay);
    if (token?.isCancelled ?? false) return null;

    await _sendKeys(hwnd, InputSimulator.selectAllViaShortcut, token);
    await Future<void>.delayed(_selectAllDelay);
    if (token?.isCancelled ?? false) return null;

    final allText = await _copyText(hwnd, token);
    if (token?.isCancelled ?? false) return null;
    if (!isCopyResultValid(originalText, allText)) return null;
    return allText;
  }

  /// Copies only the current selection of [hwnd]; selects nothing else.
  ///
  /// Returns `null` when nothing is highlighted, which is exactly what the
  /// "Selected text only" mode needs to report.
  static Future<String?> captureSelection(
    int hwnd, {
    CaptureToken? token,
  }) async {
    if (hwnd == 0 || (token?.isCancelled ?? false)) return null;
    final originalText = await _readClipboard();
    if (token?.isCancelled ?? false) return null;

    final selected = await _copyText(hwnd, token);
    if (token?.isCancelled ?? false) return null;
    if (!isCopyResultValid(originalText, selected)) return null;
    return selected;
  }

  static Future<String?> _copyText(int hwnd, CaptureToken? token) async {
    InputSimulator.focusWindow(hwnd);
    await Future<void>.delayed(_focusDelay);
    if (token?.isCancelled ?? false) return null;

    return _sendKeys(hwnd, InputSimulator.copyViaShortcut, token);
  }

  /// Whether a copy produced new text, or simply left the clipboard alone.
  ///
  /// This is the "Action Blocked" guard. When a window refuses `Ctrl+C` it
  /// usually puts up a notice, or does nothing at all; neither changes the
  /// clipboard. Treating the *previous* clipboard contents as the window's
  /// text — or worse, capturing the refusal dialog as the picture — is how a
  /// read returns a confident answer about the wrong thing. No change means
  /// "this strategy failed", so the chain moves on to the picture.
  ///
  /// An empty clipboard counts as "nothing was copied" whatever arrives after
  /// it: a window that copies whitespace has nothing worth reading.
  @visibleForTesting
  static bool isCopyResultValid(String? before, String? after) {
    if (after == null) return false;
    if (after.trim().isEmpty) return false;
    return before == null || after != before;
  }

  /// Sends one clipboard shortcut.
  ///
  /// Returns what `Ctrl+C` left on the clipboard, or `null` for `Ctrl+A`,
  /// which copies nothing.
  static Future<String?> _sendKeys(
    int hwnd,
    Future<void> Function() shortcut,
    CaptureToken? token,
  ) async {
    final copies = shortcut == InputSimulator.copyViaShortcut;
    final keys = copies ? '^c' : '^a';

    if (_usesPluginShortcuts) {
      try {
        await shortcut();
      } catch (e) {
        // No plugin channel (the test runner): drive the window with
        // SendKeys instead.
        debugPrint('[TextExtractor] plugin shortcut failed ($e), '
            'using SendKeys');
        await _sendKeysScript(hwnd, keys);
      }
      await Future<void>.delayed(copies ? _copyDelay : _selectAllDelay);
      if (token?.isCancelled ?? false) return null;
      return copies ? _readClipboard() : null;
    }

    await _sendKeysScript(hwnd, keys);
    await Future<void>.delayed(copies ? _copyDelay : _selectAllDelay);
    if (token?.isCancelled ?? false) return null;
    return copies ? _readClipboard() : null;
  }

  /// Whether the Flutter plugin channel is available.
  static bool _usesPluginShortcuts = true;

  @visibleForTesting
  static set usesPluginShortcuts(bool value) => _usesPluginShortcuts = value;

  /// Fallback used when there is no plugin channel (tests only).
  ///
  /// The window is located by handle, because Win32 exposes UTF-16 window
  /// titles (`FindWindowW`) while `FindWindow` with a managed string may
  /// resolve to the ANSI entry point and never match.
  ///
  /// `SetForegroundWindow` alone is refused unless the calling process owns
  /// the foreground, so the input queues are attached first — without that
  /// the keystrokes went nowhere and every capture came back empty.
  static Future<void> _sendKeysScript(int hwnd, String keys) async {
    final script = '''
Add-Type -AssemblyName System.Windows.Forms
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class Fg {
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr SetFocus(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint a, uint b, bool f);
  [DllImport("user32.dll")] public static extern int GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("kernel32.dll")] public static extern int GetCurrentThreadId();
}
"@
\$h = [IntPtr][long]$hwnd
if (\$h -eq [IntPtr]::Zero) { exit 3 }
\$pid2 = 0
\$fgThread = [Fg]::GetWindowThreadProcessId([Fg]::GetForegroundWindow(), [ref]\$pid2)
\$self = [Fg]::GetCurrentThreadId()
if (\$fgThread -ne 0) { [void][Fg]::AttachThreadInput([uint32]\$fgThread, [uint32]\$self, \$true) }
[void][Fg]::ShowWindow(\$h, 9)      # SW_RESTORE
[void][Fg]::BringWindowToTop(\$h)
[void][Fg]::SetForegroundWindow(\$h)
[void][Fg]::SetFocus(\$h)
for (\$i = 0; \$i -lt 20; \$i++) {
  if ([Fg]::GetForegroundWindow() -eq \$h) { break }
  Start-Sleep -Milliseconds 100
  [void][Fg]::SetForegroundWindow(\$h)
}
\$ok = [Fg]::GetForegroundWindow() -eq \$h
if (\$fgThread -ne 0) { [void][Fg]::AttachThreadInput([uint32]\$fgThread, [uint32]\$self, \$false) }
if (-not \$ok) { exit 4 }
Start-Sleep -Milliseconds 150
[System.Windows.Forms.SendKeys]::SendWait('$keys')
''';
    try {
      final result = await Process.run('powershell', [
        '-NoProfile',
        '-NonInteractive',
        '-Sta',
        '-ExecutionPolicy',
        'Bypass',
        '-EncodedCommand',
        _utf16leBase64(script),
      ]).timeout(const Duration(seconds: 20));
      if (result.exitCode != 0) {
        debugPrint('[TextExtractor] SendKeys exit ${result.exitCode}: '
            '${result.stdout} ${result.stderr}');
      }
    } catch (e) {
      debugPrint('[TextExtractor] SendKeys failed: $e');
    }
  }

  static String _utf16leBase64(String script) {
    final units = script.codeUnits;
    final bytes = <int>[];
    for (final unit in units) {
      bytes
        ..add(unit & 0xFF)
        ..add(unit >> 8);
    }
    return base64Encode(bytes);
  }

  /// Reads plain text from the clipboard, giving up instead of waiting
  /// forever when another process holds the clipboard open.
  ///
  /// `null` is returned only when the clipboard channel itself failed. An
  /// empty clipboard is a meaningful answer (`''`), because the copy steps
  /// decide whether a `Ctrl+C` changed anything by comparing what is there
  /// before and after it.
  static Future<String?> _readClipboard() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain)
          .timeout(_clipboardTimeout);
      return data?.text;
    } on TimeoutException {
      return null;
    } catch (e) {
      debugPrint('[TextExtractor] Clipboard channel unavailable: $e');
    }
    // Without the Flutter channel (tests) PowerShell reads it instead.
    if (!_usesPluginShortcuts) {
      return _clipboardScript(
        'Add-Type -AssemblyName System.Windows.Forms;'
        r'$t = [System.Windows.Forms.Clipboard]::GetText();'
        r'if ($null -ne $t) { [Console]::Out.Write($t) }',
      );
    }
    return null;
  }

  /// Reads or writes the clipboard outside Flutter; tests only.
  static Future<String?> _clipboardScript(String script) async {
    try {
      final result = await Process.run('powershell', [
        '-NoProfile',
        '-NonInteractive',
        '-Sta',
        '-ExecutionPolicy',
        'Bypass',
        '-EncodedCommand',
        _utf16leBase64(script),
      ]).timeout(const Duration(seconds: 10));
      final text = result.stdout.toString();
      return text.isEmpty ? null : text;
    } catch (_) {
      return null;
    }
  }
}
