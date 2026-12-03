import 'dart:convert';
import 'dart:io';

/// Minimal Windows clipboard access through PowerShell.
///
/// The Flutter `Clipboard` channel is not available in `flutter test`, so the
/// reader test cannot go through it. This helper covers the test only: read,
/// write and clear of CF_UNICODETEXT.
class PowerShellClipboard {
  static Future<String?> read() async {
    final result = await _run(
      r'''
Add-Type -AssemblyName System.Windows.Forms
$t = [System.Windows.Forms.Clipboard]::GetText()
if ($null -ne $t) { [Console]::Out.Write($t) }
''',
    );
    final text = result.stdout.toString();
    return text.isEmpty ? null : text;
  }

  static Future<void> write(String text) async {
    await _run(
      'Add-Type -AssemblyName System.Windows.Forms;'
      '\$t = @\'\n$text\n\'@;'
      r'[System.Windows.Forms.Clipboard]::SetText($t)',
    );
  }

  static Future<void> clear() async {
    await _run(
      'Add-Type -AssemblyName System.Windows.Forms;'
      r'[System.Windows.Forms.Clipboard]::Clear()',
    );
  }

  static Future<ProcessResult> _run(String script) {
    // STA is required: the Clipboard API throws on an MTA thread.
    return Process.run('powershell', [
      '-NoProfile',
      '-NonInteractive',
      '-Sta',
      '-ExecutionPolicy',
      'Bypass',
      '-EncodedCommand',
      _utf16leBase64(script),
    ]);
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
}
