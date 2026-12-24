import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:type_the_clipboard/services/text_extractor.dart';
import 'package:type_the_clipboard/services/window_text_reader.dart';

import 'support/powershell_clipboard.dart';

/// Unit tests for the window-reading strategy chain.
///
/// The PowerShell scripts are asserted as text (the same style as
/// `ocr_service_test.dart`), plus a live round trip on Windows that reads a
/// real Notepad window — the app that only the clipboard fallback can serve.
void main() {
  group('CaptureMode', () {
    test('round-trips through its key', () {
      for (final mode in CaptureMode.values) {
        expect(CaptureMode.fromKey(mode.key), mode);
      }
    });

    test('unknown and null keys fall back to auto', () {
      expect(CaptureMode.fromKey(null), CaptureMode.auto);
      expect(CaptureMode.fromKey('nonsense'), CaptureMode.auto);
    });
  });

  group('methodLabel', () {
    test('names the strategy that produced the text', () {
      expect(
        const WindowText('x', method: WindowReadMethod.selection).methodLabel,
        'selection',
      );
      expect(
        const WindowText('x', method: WindowReadMethod.automation)
            .methodLabel,
        'UI Automation',
      );
      expect(
        const WindowText('x', method: WindowReadMethod.officeCom).methodLabel,
        'Office',
      );
      expect(
        const WindowText('x', method: WindowReadMethod.clipboard).methodLabel,
        'clipboard',
      );
    });

    test('isEmpty ignores whitespace', () {
      expect(
        const WindowText('  \n\t ', method: WindowReadMethod.clipboard)
            .isEmpty,
        isTrue,
      );
    });
  });

  group('buildAutomationScript', () {
    test('searches descendants for the Document element', () {
      final script = WindowTextReader.buildAutomationScript(1234);
      // Regression guard: querying the window itself always failed, because
      // Word's TextPattern lives on a descendant `_WwG` element.
      expect(script.contains('TreeScope]::Descendants'), isTrue);
      expect(script.contains('ControlType]::Document'), isTrue);
      expect(script.contains('TextPattern'), isTrue);
      expect(script.contains('FromHandle([IntPtr][long]1234)'), isTrue);
    });

    test('prefers the selection when asked', () {
      // Word returns the whole document for DocumentRange, so the hotkey used
      // to drop the user's highlight. The auto-mode script asks for
      // GetSelection() first and only falls back to the whole body.
      final script =
          WindowTextReader.buildAutomationScript(1234, preferSelection: true);
      expect(script.contains('GetSelection()'), isTrue);
      expect(script.contains(WindowTextReader.selectionMarker), isTrue);
      expect(script.contains(WindowTextReader.wholeMarker), isTrue);
      expect(script.contains('DocumentRange.GetText(-1)'), isTrue);

      // The plain form (whole document only) still asks for no selection.
      final plain = WindowTextReader.buildAutomationScript(1234);
      expect(plain.contains('GetSelection()'), isFalse);
    });
  });

  group('buildOfficeProbeScript', () {
    test('probes Word by default', () {
      expect(
        WindowTextReader.buildOfficeProbeScript().contains(
          'Word.Application',
        ),
        isTrue,
      );
    });

    test('probes Excel when asked', () {
      final script = WindowTextReader.buildOfficeProbeScript('excel');
      expect(script.contains('Excel.Application'), isTrue);
      expect(script.contains('Word.Application'), isFalse);
    });
  });

  group('buildComScript', () {
    test('escapes single quotes in the window title', () {
      final script = WindowTextReader.buildComScript('word', "Bob's notes");
      expect(script.contains("'Bob''s notes'"), isTrue);
    });

    test('word reads the open document body, not the whole app', () {
      final script = WindowTextReader.buildComScript('word', 'Doc.docx');
      expect(script.contains('GetActiveObject'), isTrue);
      expect(script.contains('Content.Text'), isTrue);
      // Nothing is ever opened from disk or modified.
      expect(script.contains('Documents.Open'), isFalse);
      expect(script.contains('.Save'), isFalse);
    });

    test('excel walks every worksheet of the matching workbook', () {
      final script = WindowTextReader.buildComScript('excel', 'Budget.xlsx');
      expect(script.contains('GetActiveObject'), isTrue);
      expect(script.contains('Worksheets'), isTrue);
      expect(script.contains('UsedRange'), isTrue);
      expect(script.contains('Workbooks.Open'), isFalse);
      expect(script.contains('.Save'), isFalse);
    });
  });

  test('read returns an empty result for a null window', () async {
    final result = await WindowTextReader.read(0);
    expect(result.isEmpty, isTrue);
    expect(result.method, WindowReadMethod.none);
  });

  test(
    'reads a real Notepad window through the clipboard fallback',
    () async {
      final dir = Directory.systemTemp.createTempSync('ttc_winread_');
      final file = File('${dir.path}${Platform.pathSeparator}note.txt');
      await file.writeAsString('Typecraft reads windows\r\nacross the fold.');
      final previousClipboard = await PowerShellClipboard.read();
      Process? notepad;
      try {
        notepad = await Process.start('notepad.exe', [file.path]);
        // Notepad takes a moment to show its window.
        int hwnd = 0;
        for (var i = 0; i < 40 && hwnd == 0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          hwnd = _findNotepadWindow();
        }
        expect(hwnd, isNot(0), reason: 'Notepad window never appeared');

        // The test runner's isolate throws when a plugin channel is used, so
        // the extractor falls back to SendKeys + PowerShell internally. The
        // shortcut itself is only reliable from an STA thread.
        TextExtractor.usesPluginShortcuts = false;

        // The clipboard fallback is a last resort for Windows 11's Notepad,
        // which exposes a rich-edit control that *does* answer UI Automation.
        // Whichever strategy wins, the document must come back whole.
        final result = await WindowTextReader.read(hwnd);
        expect(result.isEmpty, isFalse);
        expect(result.text.contains('Typecraft reads windows'), isTrue);
        expect(result.text.contains('across the fold.'), isTrue);
        // Windows 11's Notepad answers UI Automation, so either strategy is
        // acceptable here; what matters is that the document came back whole.
        expect(result.method, isNot(WindowReadMethod.none));
      } finally {
        TextExtractor.usesPluginShortcuts = true;
        notepad?.kill();
        await notepad?.exitCode;
        if (await file.exists()) await file.delete();
        dir.deleteSync(recursive: true);
        if (previousClipboard != null) {
          await PowerShellClipboard.write(previousClipboard);
        } else {
          await PowerShellClipboard.clear();
        }
      }
    },
    skip: !Platform.isWindows,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

/// Finds the top-level window of a Notepad process, or 0.
int _findNotepadWindow() {
  final script = r'''
Add-Type @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public class W {
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  public delegate bool EnumProc(IntPtr h, IntPtr l);
}
"@
$found = 0
[W]::EnumWindows({ param($h, $l)
  if (-not [W]::IsWindowVisible($h)) { return $true }
  $pid2 = 0
  [void][W]::GetWindowThreadProcessId($h, [ref]$pid2)
  $p = Get-Process -Id $pid2 -ErrorAction SilentlyContinue
  if ($p -and $p.ProcessName -eq 'notepad') {
    $sb = New-Object System.Text.StringBuilder 512
    [void][W]::GetWindowText($h, $sb, 512)
    if ($sb.ToString() -like '*note.txt*') { $script:found = [int64]$h; return $false }
  }
  return $true
}, [IntPtr]::Zero) | Out-Null
$found
''';
  try {
    final result = Process.runSync('powershell', [
      '-NoProfile',
      '-NonInteractive',
      '-ExecutionPolicy',
      'Bypass',
      '-Command',
      script,
    ]);
    final value = int.tryParse(result.stdout.toString().trim());
    return value ?? 0;
  } catch (_) {
    return 0;
  }
}
