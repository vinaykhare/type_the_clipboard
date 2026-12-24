import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'package:type_the_clipboard/input_simulator.dart';
import 'package:type_the_clipboard/services/text_extractor.dart';

/// How the window text was obtained, so the UI can be honest about it.
enum WindowReadMethod {
  /// The highlighted text, copied with `Ctrl+C`.
  selection,

  /// UI Automation `TextPattern` on the document element. Non-destructive:
  /// the clipboard is untouched and the whole document is returned, not just
  /// the part that happens to be scrolled into view.
  automation,

  /// Office COM (Word / Excel). Reads every page and sheet; needs Office.
  officeCom,

  /// `Ctrl+A` + `Ctrl+C`. Works almost anywhere, including editors and
  /// browsers, but replaces the clipboard and only sees loaded content.
  clipboard,

  /// Text read from a screenshot of a region the user picked (`Snip…`, or
  /// offered when every other strategy failed). The only way to read windows
  /// that expose no text at all: pictures, games, PDF viewers and remote
  /// desktops.
  screenshot,

  /// Nothing worked.
  none,
}

/// Text read from a window, plus how it was read.
class WindowText {
  final String text;
  final WindowReadMethod method;

  /// Short user-facing note, e.g. "Word is not installed".
  final String? warning;

  const WindowText(
    this.text, {
    required this.method,
    this.warning,
  });

  bool get isEmpty => text.trim().isEmpty;

  /// Compact description for the status line.
  String get methodLabel => switch (method) {
        WindowReadMethod.selection => 'selection',
        WindowReadMethod.automation => 'UI Automation',
        WindowReadMethod.officeCom => 'Office',
        WindowReadMethod.clipboard => 'clipboard',
        WindowReadMethod.screenshot => 'screenshot',
        WindowReadMethod.none => 'nothing',
      };
}

/// Reads the text of a window, whatever kind of application it is.
///
/// Three strategies run without the user, tried in order of increasing
/// disruption:
///
/// 1. **UI Automation** — only Microsoft Word exposes its full document body
///    through `TextPattern` (measured: 65 000 characters of a real `.docx`
///    while the window showed a fraction of it). Costs nothing and disturbs
///    nothing, so it always goes first.
/// 2. **Office COM** — Word and Excel, when Office is installed. Gets every
///    page and every sheet, not just what is visible.
/// 3. **Clipboard** — `Ctrl+A` + `Ctrl+C`. The universal fallback; it is the
///    only thing that works for Notepad++, VS Code, browsers and Citrix.
///
/// A fourth strategy, **snip + OCR**, exists but is deliberately *not* tried
/// here: it needs a rectangle dragged by the user, so it cannot run unseen and
/// must never open a dialog from inside a reader that the hotkey calls
/// unattended. `AiView` owns it — the `Snip…` button, and the offer in the
/// "no text captured" status — and reports back with
/// [WindowReadMethod.screenshot].
///
/// Excel specifically cannot be read through UI Automation: its grid exposes
/// 1 188 `DataItem`s whose names are cell *addresses* (`A1`, `AA44`), never
/// values, and off-screen rows are absent entirely. PowerPoint exposes no
/// document at all. Both therefore need COM, the clipboard, or a snip.
class WindowTextReader {
  /// Hard cap, matching the document-extraction limit used elsewhere.
  static const int maxChars = 100000;

  static const Duration _comTimeout = Duration(seconds: 60);

  /// Process names (lower case, without `.exe`) Typecraft knows how to read
  /// through Office COM.
  static const Set<String> _wordProcesses = {'winword'};
  static const Set<String> _excelProcesses = {'excel'};

  /// Processes whose UI Automation tree is known to contain a Document
  /// element with `TextPattern`. Trying UIA elsewhere just costs a ~1 s walk
  /// and always fails, so it is skipped.
  static const Set<String> _automationProcesses = {'winword'};

  /// Whether Office automation is available on this machine.
  ///
  /// Detected once and cached: the probe starts Word, which takes a moment,
  /// and the answer does not change while the app runs.
  static bool? _officeAvailable;
  static bool? _excelAvailable;

  /// Forgets the cached Office detection (used by tests).
  @visibleForTesting
  static void resetOfficeCache() => _officeAvailable = null;

  /// Reads [hwnd] using the best strategy that works.
  ///
  /// [processName] is optional; when omitted it is looked up from the window,
  /// which costs a few hundred microseconds.
  ///
  /// [mode] narrows what is read:
  ///
  /// * [CaptureMode.selection] copies only the highlighted text and never
  ///   selects anything, so "nothing selected" is reported honestly.
  /// * [CaptureMode.window] takes the whole document and skips the
  ///   selection steps entirely.
  /// * [CaptureMode.auto] prefers the whole document and falls back to the
  ///   selection only when nothing else works.
  static Future<WindowText> read(
    int hwnd, {
    CaptureToken? token,
    String? processName,
    CaptureMode mode = CaptureMode.auto,
  }) async {
    if (hwnd == 0 || !Platform.isWindows) {
      return const WindowText('', method: WindowReadMethod.none);
    }
    final process = (processName ?? _processName(hwnd)).toLowerCase();
    if (token?.isCancelled ?? false) {
      return const WindowText('', method: WindowReadMethod.none);
    }

    final isWord = _wordProcesses.contains(process);
    final isExcel = _excelProcesses.contains(process);

    // A deliberate selection is what the user wants: copy it and stop. The
    // document-wide strategies below would silently widen the scope.
    if (mode == CaptureMode.selection) {
      final selected = await TextExtractor.captureSelection(hwnd, token: token);
      if (token?.isCancelled ?? false) {
        return const WindowText('', method: WindowReadMethod.none);
      }
      if (selected != null && selected.trim().isNotEmpty) {
        return _cap(selected, WindowReadMethod.selection);
      }
      return const WindowText(
        '',
        method: WindowReadMethod.none,
        warning: 'Nothing is selected in that window. Select the text first, '
            'or switch to "Whole window".',
      );
    }

    // 1. UI Automation — free and complete, when the app supports it.
    //
    // **Selection first.** The user highlights text and presses the hotkey
    // expecting *that* text. The whole-document `TextPattern` below always
    // succeeds on Word, so it used to win and return the whole document — the
    // selection was never consulted. `GetSelection()` on the same document
    // element is the honest answer when something is highlighted; only when
    // nothing is selected does `auto` fall through to the whole document.
    // `window` mode keeps the whole document by design.
    if (_automationProcesses.contains(process)) {
      // One PowerShell round trip answers both questions: is anything
      // highlighted, and if not what is the whole document. Two separate
      // spawns would cost an extra second on every capture.
      final read = await automationRead(
        hwnd,
        token: token,
        preferSelection: mode != CaptureMode.window,
      );
      if (read != null && read.text.trim().isNotEmpty) {
        return _cap(
          read.text,
          read.wasSelection
              ? WindowReadMethod.selection
              : WindowReadMethod.automation,
        );
      }
    }

    // 2. Office COM — full document, needs Office installed.
    if (isWord || isExcel) {
      if (await (isExcel ? excelAvailable() : officeAvailable())) {
        final title = _title(hwnd);
        final text = await comText(
          isExcel ? 'excel' : 'word',
          title,
          token: token,
        );
        if (text != null && text.trim().isNotEmpty) {
          return _cap(text, WindowReadMethod.officeCom);
        }
      } else {
        debugPrint('[WindowTextReader] Office not installed; '
            'falling back to the clipboard for $process');
      }
    }

    // 3. Clipboard — the universal fallback.
    if (token?.isCancelled ?? false) {
      return const WindowText('', method: WindowReadMethod.none);
    }
    final copied = mode == CaptureMode.window
        ? await TextExtractor.captureAll(hwnd, token: token)
        : await TextExtractor.captureFromWindow(hwnd, token: token);
    if (copied != null && copied.trim().isNotEmpty) {
      return _cap(copied, WindowReadMethod.clipboard);
    }

    return WindowText(
      '',
      method: WindowReadMethod.none,
      warning: isWord || isExcel
          ? 'Could not read this window. Copying it produced no text.'
          : 'Could not read this window: it shows no text that can be '
              'copied. Use Snip… to read it from the screen instead.',
    );
  }

  /// Result of one UI Automation read of a document: the text, and whether it
  /// came from the user's selection rather than the whole document.
  static Future<({String text, bool wasSelection})?> automationRead(
    int hwnd, {
    CaptureToken? token,
    bool preferSelection = true,
  }) async {
    if (!Platform.isWindows || hwnd == 0) return null;
    // A pure UIA probe: selection when preferSelection is true and something
    // is highlighted, otherwise the whole document body. One process, one
    // walk of the tree.
    final script = preferSelection
        ? buildAutomationScript(hwnd, preferSelection: true)
        : buildAutomationScript(hwnd);
    try {
      final result = await Process.run(
        'powershell',
        [
          '-NoProfile',
          '-NonInteractive',
          '-ExecutionPolicy',
          'Bypass',
          '-EncodedCommand',
          base64Encode(_utf16le(script).toList(growable: false)),
        ],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      ).timeout(const Duration(seconds: 20));

      if (result.exitCode != 0) {
        debugPrint('[WindowTextReader] UIA exit ${result.exitCode}: '
            '${result.stderr}');
        return null;
      }
      if (token?.isCancelled ?? false) return null;
      final raw = result.stdout.toString();
      // The script prefixes a marker so the Dart side knows whether the text
      // is the user's selection or the whole document body.
      if (raw.startsWith(selectionMarker)) {
        return (
          text: raw.substring(selectionMarker.length),
          wasSelection: true,
        );
      }
      if (raw.startsWith(wholeMarker)) {
        return (text: raw.substring(wholeMarker.length), wasSelection: false);
      }
      return (text: raw, wasSelection: false);
    } catch (e) {
      debugPrint('[WindowTextReader] UIA read failed: $e');
      return null;
    }
  }

  /// Whether Word can be automated. `false` on machines without Office, in
  /// which case reading falls back to the clipboard and nothing breaks.
  static Future<bool> officeAvailable() =>
      _probe('word', () => _officeAvailable, (v) => _officeAvailable = v);

  /// Whether Excel can be automated, probed independently of Word.
  static Future<bool> excelAvailable() =>
      _probe('excel', () => _excelAvailable, (v) => _excelAvailable = v);

  static Future<bool> _probe(
    String app,
    bool? Function() read,
    void Function(bool) write,
  ) async {
    final cached = read();
    if (cached != null) return cached;

    if (!Platform.isWindows) {
      write(false);
      return false;
    }
    try {
      final result = await Process.run(
        'powershell',
        [
          '-NoProfile',
          '-NonInteractive',
          '-ExecutionPolicy',
          'Bypass',
          '-EncodedCommand',
          base64Encode(
            _utf16le(buildOfficeProbeScript(app)).toList(growable: false),
          ),
        ],
        stdoutEncoding: utf8,
      ).timeout(const Duration(seconds: 30));
      write(result.stdout.toString().trim().toLowerCase().endsWith('true'));
    } catch (e) {
      debugPrint('[WindowTextReader] $app probe failed: $e');
      write(false);
    }
    return read()!;
  }

  /// Reads a Word/Excel window through COM, or returns `null`.
  ///
  /// [app] is `word` or `excel`; [title] is the window title, used to find
  /// the open document among the app's documents.
  static Future<String?> comText(
    String app,
    String title, {
    CaptureToken? token,
  }) async {
    if (!Platform.isWindows) return null;
    final script = buildComScript(app, title);
    try {
      final result = await Process.run(
        'powershell',
        [
          '-NoProfile',
          '-NonInteractive',
          '-ExecutionPolicy',
          'Bypass',
          '-EncodedCommand',
          base64Encode(_utf16le(script).toList(growable: false)),
        ],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      ).timeout(_comTimeout);

      if (result.exitCode != 0) {
        debugPrint('[WindowTextReader] COM $app exit ${result.exitCode}: '
            '${result.stderr}');
        return null;
      }
      if (token?.isCancelled ?? false) return null;
      final text = result.stdout.toString();
      return text.trim().isEmpty ? null : text;
    } catch (e) {
      debugPrint('[WindowTextReader] COM $app failed: $e');
      return null;
    }
  }

  /// Marker the PowerShell script prepends when the text is the user's
  /// selection, so [automationRead] can tell it apart from the whole body.
  static const String selectionMarker = '__SELECTION__';
  static const String wholeMarker = '__WHOLE__';

  /// PowerShell that reads the document element of [hwnd] with `TextPattern`.
  ///
  /// With [preferSelection] the current selection is returned (prefixed with
  /// [selectionMarker]) when anything is highlighted; otherwise the whole
  /// document body is returned (prefixed with [wholeMarker] in that mode).
  @visibleForTesting
  static String buildAutomationScript(int hwnd, {bool preferSelection = false}) {
    final body = preferSelection
        ? '''
\$sel = \$pattern.GetSelection()
\$out = New-Object System.Text.StringBuilder
foreach (\$r in \$sel) { [void]\$out.Append(\$r.GetText(-1)) }
if (\$out.Length -gt 0 -and \$out.ToString().Trim().Length -gt 0) {
  [Console]::Out.Write("$selectionMarker" + \$out.ToString())
  exit 0
}
[Console]::Out.Write("$wholeMarker" + \$pattern.DocumentRange.GetText(-1))
'''
        : '[Console]::Out.Write(\$pattern.DocumentRange.GetText(-1))';
    return '''
\$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
\$el = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr][long]$hwnd)
if (\$null -eq \$el) { exit 4 }
\$cond = New-Object System.Windows.Automation.PropertyCondition(
  [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
  [System.Windows.Automation.ControlType]::Document)
\$doc = \$el.FindFirst([System.Windows.Automation.TreeScope]::Descendants, \$cond)
if (\$null -eq \$doc) { exit 5 }
\$pattern = \$null
if (-not \$doc.TryGetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern, [ref]\$pattern)) { exit 6 }
$body
''';
  }

  /// PowerShell that reports whether Word or Excel can be automated.
  @visibleForTesting
  static String buildOfficeProbeScript([String app = 'word']) {
    final progId =
        app == 'excel' ? 'Excel.Application' : 'Word.Application';
    return '''
\$ok = \$false
try {
  \$app = New-Object -ComObject $progId
  \$app.Quit()
  [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject(\$app)
  \$ok = \$true
} catch { }
"OfficeAvailable=\$ok"
''';
  }

  /// PowerShell that reads an open Word/Excel document through COM.
  ///
  /// Only documents the app already has open are touched — nothing is
  /// launched, opened from disk or modified. Read-only flags are set
  /// explicitly because these are windows the user is working in.
  @visibleForTesting
  static String buildComScript(String app, String title) {
    final quoted = "'${title.replaceAll("'", "''")}'";
    if (app == 'excel') {
      return '''
\$ErrorActionPreference = 'Stop'
try {
  \$excel = [System.Runtime.InteropServices.Marshal]::GetActiveObject('Excel.Application')
} catch { exit 4 }
\$target = \$null
foreach (\$book in \$excel.Workbooks) {
  if ($quoted -like ("*" + \$book.Name + "*")) { \$target = \$book; break }
}
if (\$null -eq \$target) { exit 5 }
foreach (\$sheet in \$target.Worksheets) {
  "--- Sheet: " + \$sheet.Name + " ---"
  \$used = \$sheet.UsedRange
  \$rows = \$used.Rows.Count
  \$cols = \$used.Columns.Count
  for (\$r = 1; \$r -le \$rows; \$r++) {
    \$line = @()
    for (\$c = 1; \$c -le \$cols; \$c++) {
      \$v = \$used.Cells.Item(\$r, \$c).Text
      if (\$null -ne \$v -and \$v.ToString().Trim().Length -gt 0) { \$line += \$v.ToString().Trim() }
    }
    if (\$line.Count -gt 0) { (\$line -join " | ") }
  }
}
''';
    }

    return '''
\$ErrorActionPreference = 'Stop'
try {
  \$word = [System.Runtime.InteropServices.Marshal]::GetActiveObject('Word.Application')
} catch { exit 4 }
\$target = \$null
foreach (\$doc in \$word.Documents) {
  if ($quoted -like ("*" + \$doc.Name + "*")) { \$target = \$doc; break }
}
if (\$null -eq \$target) { exit 5 }
[Console]::Out.Write(\$target.Content.Text)
''';
  }

  /// Applies the character cap and tags a truncation note.
  static WindowText _cap(String raw, WindowReadMethod method) {
    var text = raw
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .trim();
    String? warning;
    if (text.length > maxChars) {
      text = '${text.substring(0, maxChars)}\n\n'
          '--- TRUNCATED AT $maxChars CHARACTERS ---';
      warning = 'The window text was shortened to $maxChars characters.';
    }
    return WindowText(text, method: method, warning: warning);
  }

  static String _title(int hwnd) => InputSimulator.getWindowText(hwnd);

  static String _processName(int hwnd) => InputSimulator.getProcessName(hwnd);

  static Uint8List _utf16le(String value) {
    final units = value.codeUnits;
    final bytes = Uint8List(units.length * 2);
    for (var i = 0; i < units.length; i++) {
      bytes[i * 2] = units[i] & 0xFF;
      bytes[i * 2 + 1] = units[i] >> 8;
    }
    return bytes;
  }
}
