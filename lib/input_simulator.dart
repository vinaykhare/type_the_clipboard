import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'package:ffi/ffi.dart';
import 'package:flutter/material.dart';
import 'package:win32/win32.dart';

class InputSimulator {
  /// Magic value written to `dwExtraInfo` on every event we inject.
  ///
  /// `WH_KEYBOARD_LL` hooks report it back in `KBDLLHOOKSTRUCT.dwExtraInfo`,
  /// which lets [TypingGuard] tell our own keystrokes from any other synthetic
  /// input and swallow only the latter.
  static const int injectedTag = 0x54544350; // 'TTCP'

  /// Writes [injectedTag] into every event of [pInputs] and sends them.
  ///
  /// All synthetic input must go through here; otherwise the typing guard
  /// cannot recognise our own keystrokes and would discard them.
  static void _send(Pointer<INPUT> pInputs, int count) {
    for (var i = 0; i < count; i++) {
      pInputs[i].ki.dwExtraInfo = injectedTag;
    }
    SendInput(count, pInputs, sizeOf<INPUT>());
  }

  /// Types string character-by-character into the active window.
  /// If [chatMode] is true, newlines are sent as Shift+Enter.
  ///
  /// When [shouldContinue] returns false the typing stops immediately; this
  /// is how the AI tab cancels an approval and how typing is prevented from
  /// continuing into an unintended window.
  static Future<void> typeText(
    String text, {
    int delayMs = 12,
    bool chatMode = false,
    int newlineDelayMs = 0,
    bool Function()? shouldContinue,
  }) async {
    _releaseModifiers();
    await Future.delayed(const Duration(milliseconds: 60));

    // Handles \r\n, \r, and \n without swallowing or gluing lines
    final lines = const LineSplitter().convert(text);

    for (int i = 0; i < lines.length; i++) {
      if (shouldContinue != null && !shouldContinue()) return;
      final line = lines[i];

      // Send each character
      for (final codeUnit in line.codeUnits) {
        if (shouldContinue != null && !shouldContinue()) return;
        _sendChar(codeUnit);
        if (delayMs > 0) {
          await Future.delayed(Duration(milliseconds: delayMs));
        }
      }

      // Send newline between lines
      if (i < lines.length - 1) {
        if (shouldContinue != null && !shouldContinue()) return;
        if (chatMode) {
          _sendShiftEnter();
        } else {
          _sendEnter();
        }
        // A fixed 40 ms was not enough over a remote session: the guest has
        // not finished creating the new line, so the first characters of the
        // next line landed in the old buffer and were overwritten. Losses
        // clustered at line starts ("i" / " m" missing), hit-or-miss between
        // attempts, and only over Citrix — the signature of a race, not a
        // bad keystroke. The pause grows with [newlineDelayMs], which callers
        // set higher for remote targets.
        await Future.delayed(
          Duration(milliseconds: 40 + newlineDelayMs),
        );
        if (shouldContinue != null && !shouldContinue()) return;
      }
    }
  }

  /// Pastes text via synthetic Ctrl+V (bypasses editor auto-indent staircases)
  static Future<void> pasteViaShortcut() async {
    await _sendModifierShortcut(0x56); // 'V'
  }

  /// Copies the current selection via synthetic Ctrl+C.
  static Future<void> copyViaShortcut() async {
    await _sendModifierShortcut(0x43); // 'C'
  }

  /// Selects all text in the active window via synthetic Ctrl+A.
  static Future<void> selectAllViaShortcut() async {
    await _sendModifierShortcut(0x41); // 'A'
  }

  /// Sends a modifier+key shortcut using virtual-key codes plus scancodes.
  ///
  /// The scancode matters for remote-desktop clients (Citrix/Vmware), which
  /// forward physical-keyboard scan codes and drop events that carry only `wVk`.
  static Future<void> _sendModifierShortcut(int keyVk,
      {int modifierVk = VK_CONTROL}) async {
    _releaseModifiers();
    await Future.delayed(const Duration(milliseconds: 50));

    final layout = _keyboardLayout;
    final keyScan = MapVirtualKeyEx(keyVk, 0 /* VT_TO_VSC */, layout) & 0xFF;
    final modScan =
        MapVirtualKeyEx(modifierVk, 0 /* VT_TO_VSC */, layout) & 0xFF;

    final pInputs = calloc<INPUT>(4);

    // Modifier Down
    pInputs[0].type = INPUT_KEYBOARD;
    pInputs[0].ki.wVk = modifierVk;
    pInputs[0].ki.wScan = modScan;

    // Key Down
    pInputs[1].type = INPUT_KEYBOARD;
    pInputs[1].ki.wVk = keyVk;
    pInputs[1].ki.wScan = keyScan;

    // Key Up
    pInputs[2].type = INPUT_KEYBOARD;
    pInputs[2].ki.wVk = keyVk;
    pInputs[2].ki.wScan = keyScan;
    pInputs[2].ki.dwFlags = KEYEVENTF_KEYUP;

    // Modifier Up
    pInputs[3].type = INPUT_KEYBOARD;
    pInputs[3].ki.wVk = modifierVk;
    pInputs[3].ki.wScan = modScan;
    pInputs[3].ki.dwFlags = KEYEVENTF_KEYUP;

    _send(pInputs, 4);
    free(pInputs);
  }

  /// Sends a single character.
  ///
  /// Prefers a **virtual-key** injection (`wVk` + scancode + Shift when the
  /// character needs it) because remote-desktop clients such as Citrix's ICA/
  /// HDX Desktop Viewer only forward keyboard *scancodes*, mirroring a physical
  /// keyboard. Pure `KEYEVENTF_UNICODE` events have no scancode and are dropped
  /// by those clients, which is why typing silently did nothing there while it
  /// worked in ordinary local apps and in KeePass (which types virtual keys).
  ///
  /// Characters with no key mapping on the active layout (e.g. CJK, emoji)
  /// still fall back to `KEYEVENTF_UNICODE`, which is what local apps need.
  static void _sendChar(int codeUnit) {
    final vkScan = VkKeyScan(codeUnit);
    final hasKey = vkScan != -1;

    if (!hasKey) {
      _sendUnicodeChar(codeUnit);
      return;
    }

    final vk = vkScan & 0xFF;
    final shiftState = (vkScan >> 8) & 0xFF;
    final scan = MapVirtualKeyEx(vk, 0 /* MAPVK_VK_TO_VSC */, _keyboardLayout) &
        0xFF;

    final needsShift = (shiftState & 1) != 0;
    final needsCtrl = (shiftState & 2) != 0;
    final needsAlt = (shiftState & 4) != 0;

    // Shift + key down, key up, Shift up: six events at most.
    final pInputs = calloc<INPUT>(6);
    var i = 0;

    void modifierKey(int keyVk, int flags) {
      pInputs[i].type = INPUT_KEYBOARD;
      pInputs[i].ki.wVk = keyVk;
      pInputs[i].ki.dwFlags = flags;
      i++;
    }

    if (needsShift) modifierKey(VK_SHIFT, 0);
    if (needsCtrl) modifierKey(VK_CONTROL, 0);
    if (needsAlt) modifierKey(VK_MENU, 0);

    // Key down (also carries the scancode so remote sessions accept it).
    pInputs[i].type = INPUT_KEYBOARD;
    pInputs[i].ki.wVk = vk;
    pInputs[i].ki.wScan = scan;
    i++;
    // Key up.
    pInputs[i].type = INPUT_KEYBOARD;
    pInputs[i].ki.wVk = vk;
    pInputs[i].ki.wScan = scan;
    pInputs[i].ki.dwFlags = KEYEVENTF_KEYUP;
    i++;

    // Release modifiers in reverse order. These MUST be included in the count
    // sent below, otherwise the key-down for Shift/Ctrl/Alt is never matched
    // and the modifier stays logically pressed, turning the next characters
    // into their shifted symbols (0 -> ')', 7 -> '&', ...).
    if (needsAlt) modifierKey(VK_MENU, KEYEVENTF_KEYUP);
    if (needsCtrl) modifierKey(VK_CONTROL, KEYEVENTF_KEYUP);
    if (needsShift) modifierKey(VK_SHIFT, KEYEVENTF_KEYUP);

    assert(i <= 6, 'input buffer must hold all six events');
    _send(pInputs, i);
    free(pInputs);
  }

  /// Character with no key mapping: inject it as a Unicode code point.
  static void _sendUnicodeChar(int codeUnit) {
    final pInputs = calloc<INPUT>(2);

    pInputs[0].type = INPUT_KEYBOARD;
    pInputs[0].ki.wScan = codeUnit;
    pInputs[0].ki.dwFlags = KEYEVENTF_UNICODE;

    pInputs[1].type = INPUT_KEYBOARD;
    pInputs[1].ki.wScan = codeUnit;
    pInputs[1].ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;

    _send(pInputs, 2);
    free(pInputs);
  }

  /// Keyboard layout of the foreground thread, used to map characters to
  /// virtual keys/scancodes for the user's active layout.
  static int get _keyboardLayout => GetKeyboardLayout(0);

  /// Sends Enter via atomic KeyDown + KeyUp.
  ///
  /// **Reverted to `wScan = 0`.** Supplying a scancode here was a change made
  /// on the theory that remote sessions need one for every key — but `_sendChar`
  /// needs scancodes for *characters*, and Enter is delivered correctly with
  /// only `wVk`. The change fixed nothing locally and produced missing or
  /// misplaced line breaks inside Citrix (the guest re-interprets a synthetic
  /// scancode for Return differently). `_sendShiftEnter`, which never set a
  /// scancode, kept working throughout.
  static void _sendEnter() {
    final pInputs = calloc<INPUT>(2);

    // Enter Down
    pInputs[0].type = INPUT_KEYBOARD;
    pInputs[0].ki.wVk = VK_RETURN;
    pInputs[0].ki.wScan = 0;
    pInputs[0].ki.dwFlags = 0;

    // Enter Up
    pInputs[1].type = INPUT_KEYBOARD;
    pInputs[1].ki.wVk = VK_RETURN;
    pInputs[1].ki.wScan = 0;
    pInputs[1].ki.dwFlags = KEYEVENTF_KEYUP;

    _send(pInputs, 2);
    free(pInputs);
  }

  /// Sends Shift + Enter via atomic 4-key sequence
  static void _sendShiftEnter() {
    final pInputs = calloc<INPUT>(4);

    // Shift Down
    pInputs[0].type = INPUT_KEYBOARD;
    pInputs[0].ki.wVk = VK_SHIFT;

    // Enter Down
    pInputs[1].type = INPUT_KEYBOARD;
    pInputs[1].ki.wVk = VK_RETURN;

    // Enter Up
    pInputs[2].type = INPUT_KEYBOARD;
    pInputs[2].ki.wVk = VK_RETURN;
    pInputs[2].ki.dwFlags = KEYEVENTF_KEYUP;

    // Shift Up
    pInputs[3].type = INPUT_KEYBOARD;
    pInputs[3].ki.wVk = VK_SHIFT;
    pInputs[3].ki.dwFlags = KEYEVENTF_KEYUP;

    _send(pInputs, 4);
    free(pInputs);
  }

  /// Releases modifier keys so they don't corrupt the incoming strokes.
  ///
  /// Public so sequence execution can clear a stuck Shift/Ctrl/Alt before a
  /// control key (TAB, ENTER) is pressed.
  static void releaseModifiers() => _releaseModifiers();

  /// Releases modifier keys so they don't corrupt the incoming strokes
  static void _releaseModifiers() {
    final pInputs = calloc<INPUT>(4);
    final keys = [VK_CONTROL, VK_SHIFT, VK_MENU, VK_LWIN];
    final layout = _keyboardLayout;

    for (int i = 0; i < 4; i++) {
      pInputs[i].type = INPUT_KEYBOARD;
      pInputs[i].ki.wVk = keys[i];
      // A scancode is required for remote-desktop clients to clear a modifier
      // that got stuck on their side.
      pInputs[i].ki.wScan = MapVirtualKeyEx(keys[i], 0, layout) & 0xFF;
      pInputs[i].ki.dwFlags = KEYEVENTF_KEYUP;
    }

    _send(pInputs, 4);
    free(pInputs);
  }

  /// Presses a single virtual-key code (e.g. [VK_TAB], [VK_RETURN]).
  static void pressKey(int virtualKey, {bool release = true}) {
    final count = release ? 2 : 1;
    final pInputs = calloc<INPUT>(count);
    // Carry the scancode so remote-desktop clients (Citrix/Vmware) forward it.
    final scan = MapVirtualKeyEx(virtualKey, 0 /* VT_TO_VSC */, _keyboardLayout) &
        0xFF;

    pInputs[0].type = INPUT_KEYBOARD;
    pInputs[0].ki.wVk = virtualKey;
    pInputs[0].ki.wScan = scan;

    if (release) {
      pInputs[1].type = INPUT_KEYBOARD;
      pInputs[1].ki.wVk = virtualKey;
      pInputs[1].ki.wScan = scan;
      pInputs[1].ki.dwFlags = KEYEVENTF_KEYUP;
    }

    _send(pInputs, count);
    free(pInputs);
  }

  /// Presses the Tab key.
  static void pressTab() => pressKey(VK_TAB);

  /// Presses the Enter/Return key.
  static void pressEnter() => pressKey(VK_RETURN);

  static int getActiveWindow() => GetForegroundWindow();

  static String getActiveWindowTitle() {
    final hwnd = GetForegroundWindow();
    final length = GetWindowTextLength(hwnd);
    if (length == 0) return '';
    final buffer = wsalloc(length + 1);
    GetWindowText(hwnd, buffer, length + 1);
    final title = buffer.toDartString();
    free(buffer);
    return title;
  }

  static void focusWindow(int hwnd) {
    SetForegroundWindow(hwnd);
  }

  /// Whether [hwnd] (or one of its child/owned windows) currently has focus.
  ///
  /// Used to stop typing as soon as the target loses focus, so keystrokes
  /// never spill into another window.
  ///
  /// A window also counts as focused when the foreground window belongs to the
  /// **same process** as [hwnd]. Remote-desktop clients (Citrix's Desktop
  /// Viewer, VMware Horizon) render the session in one window but show secure
  /// login / password prompts in a *sibling* top-level window of the same
  /// process; keyboard input still reaches the session, so treating those as
  /// "lost focus" would abort typing exactly where it is needed.
  static bool isFocused(int hwnd) {
    if (hwnd == 0) return false;
    final fg = GetForegroundWindow();
    if (fg == hwnd) return true;
    if (fg == 0) return false;
    // Dialogs and some apps put a child/owned window in the foreground.
    if (GetAncestor(fg, GA_ROOT) == hwnd) return true;
    if (GetAncestor(fg, GA_ROOTOWNER) == hwnd) return true;
    // Same-process sibling windows (remote-desktop secure prompts, etc.).
    return _sameProcess(fg, hwnd);
  }

  /// Whether [hwnd] is focused for the purpose of **typing into it**.
  ///
  /// Stricter than [isFocused]: while an approval is typing, another window of
  /// the *same process* must not count as the target. Notepad++ with two
  /// windows open, or a browser with several, would otherwise keep the check
  /// passing after the user clicked elsewhere and the text would continue into
  /// the wrong window — which is exactly what happened.
  static bool isFocusTarget(int hwnd) {
    if (hwnd == 0) return false;
    final fg = GetForegroundWindow();
    if (fg == 0) return false;
    if (fg == hwnd) return true;
    final root = GetAncestor(fg, GA_ROOT);
    if (root == hwnd) return true;
    return GetAncestor(fg, GA_ROOTOWNER) == hwnd;
  }

  /// Whether both windows belong to the same process id.
  static bool _sameProcess(int a, int b) {
    final pA = calloc<Uint32>();
    final pB = calloc<Uint32>();
    try {
      GetWindowThreadProcessId(a, pA);
      GetWindowThreadProcessId(b, pB);
      return pA.value != 0 && pA.value == pB.value;
    } finally {
      free(pA);
      free(pB);
    }
  }

  /// Whether [hwnd] is a real, visible, focusable top-level window.
  ///
  /// The desktop (`Progman` / `WorkerW`) and dead handles report as valid
  /// window handles but can never take focus, which used to make Auto-Type
  /// silently do nothing.
  static bool isUsableTarget(int hwnd) {
    if (hwnd == 0 || IsWindow(hwnd) == 0) return false;
    if (IsWindowVisible(hwnd) == 0) return false;
    if (GetWindow(hwnd, GW_OWNER) == hwnd) return false;
    // Shell desktop windows are visible but can never take focus.
    final className = getClassName(hwnd);
    if (className == 'Progman' || className == 'WorkerW') return false;
    return true;
  }

  /// Window text for [hwnd], or an empty string.
  static String getWindowText(int hwnd) {
    if (hwnd == 0) return '';
    final length = GetWindowTextLength(hwnd);
    if (length == 0) return '';
    final buffer = wsalloc(length + 1);
    try {
      GetWindowText(hwnd, buffer, length + 1);
      return buffer.toDartString();
    } finally {
      free(buffer);
    }
  }

  /// Window class name for [hwnd], or an empty string.
  static String getClassName(int hwnd) {
    if (hwnd == 0) return '';
    final buffer = wsalloc(256);
    try {
      final length = GetClassName(hwnd, buffer, 256);
      return length == 0 ? '' : buffer.toDartString();
    } finally {
      free(buffer);
    }
  }

  /// Executable name (without `.exe`) of the process that owns [hwnd], or an
  /// empty string when it cannot be determined.
  ///
  /// Used to detect remote-desktop clients (Citrix, Horizon, RDP), whose
  /// windows need different handling than ordinary applications.
  static String getProcessName(int hwnd) {
    if (hwnd == 0) return '';
    final pid = calloc<Uint32>();
    try {
      GetWindowThreadProcessId(hwnd, pid);
      if (pid.value == 0) return '';
      final process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid.value);
      if (process == 0) return '';
      try {
        final buffer = wsalloc(260);
        try {
          final size = calloc<Uint32>()..value = 260;
          try {
            if (QueryFullProcessImageName(process, 0, buffer, size) == 0) {
              return '';
            }
            final path = buffer.toDartString();
            final name = path.split(RegExp(r'[\\/]')).last;
            return name.toLowerCase().replaceFirst(RegExp(r'\.exe$'), '');
          } finally {
            free(size);
          }
        } finally {
          free(buffer);
        }
      } finally {
        CloseHandle(process);
      }
    } finally {
      free(pid);
    }
  }

  /// Handle of this process's own visible top-level window, or `null`.
  ///
  /// Used to own native dialogs: an owner window in another process (for
  /// example a remote-desktop client that happens to be in the foreground)
  /// makes `GetOpenFileName` / `GetSaveFileName` fail to show.
  static int? findOwnWindow() {
    final myPid = GetCurrentProcessId();
    var hwnd = GetTopWindow(0);
    while (hwnd != 0) {
      final windowPid = calloc<Uint32>();
      try {
        GetWindowThreadProcessId(hwnd, windowPid);
        if (windowPid.value == myPid &&
            IsWindowVisible(hwnd) != 0 &&
            GetWindowTextLength(hwnd) > 0) {
          return hwnd;
        }
      } finally {
        free(windowPid);
      }
      hwnd = GetWindow(hwnd, GW_HWNDNEXT);
    }
    return null;
  }

  /// Brings [hwnd] to the foreground and waits until it really has focus.
  ///
  /// Returns `false` if the OS refused to switch focus (some elevated or
  /// modal windows), in which case the caller must not type anything.
  static Future<bool> activateWindow(
    int hwnd, {
    Duration timeout = const Duration(milliseconds: 900),
  }) async {
    if (hwnd == 0) return false;
    if (IsWindow(hwnd) == 0) {
      debugPrint('[InputSimulator] activateWindow: $hwnd is not a window');
      return false;
    }
    _releaseModifiers();

    if (!isFocused(hwnd)) {
      SetForegroundWindow(hwnd);
      await Future.delayed(const Duration(milliseconds: 120));
      if (!isFocused(hwnd)) {
        // Second attempt: attach to the foreground thread's input queue.
        final fg = GetForegroundWindow();
        if (fg != 0) {
          final fgThread = GetWindowThreadProcessId(fg, nullptr);
          final thisThread = GetCurrentThreadId();
          AttachThreadInput(thisThread, fgThread, 1);
          try {
            BringWindowToTop(hwnd);
            SetActiveWindow(hwnd);
            SetForegroundWindow(hwnd);
          } finally {
            AttachThreadInput(thisThread, fgThread, 0);
          }
        }
      }
    }
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (isFocused(hwnd)) return true;
      await Future.delayed(const Duration(milliseconds: 30));
    }
    return isFocused(hwnd);
  }

  /// Best-effort check for selected text in the foreground window.
  ///
  /// The selection lives in a *descendant* element, never on the window
  /// itself: Word's document body is a `Document` child of the `OpusApp`
  /// window, and an edit control is a sibling of the frame. Querying the
  /// window directly therefore always reported "no selection". This walks the
  /// whole subtree instead and also accepts `ValuePattern` for plain edit
  /// controls, whose `TextPattern` is often unsupported.
  ///
  /// Returns `false` when the information is unavailable, so callers should
  /// treat it as a hint only.
  static Future<bool> hasSelectedText(int hwnd) async {
    if (hwnd == 0 || !Platform.isWindows) return false;
    final script =
        'Add-Type -AssemblyName UIAutomationClient;'
        'Add-Type -AssemblyName UIAutomationTypes;'
        '\$hwnd = [IntPtr][long]$hwnd;'
        'try {'
        r'  $root = [System.Windows.Automation.AutomationElement]::FromHandle($hwnd);'
        '  if (\$null -eq \$root) { "false"; exit }'
        r'  $all = $root.FindAll('
        r'    [System.Windows.Automation.TreeScope]::Descendants,'
        r'    [System.Windows.Automation.Condition]::TrueCondition);'
        r'  foreach ($e in $all) {'
        r'    $tp = $null;'
        r'    if ($e.TryGetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern, [ref]$tp)) {'
        r'      $ranges = $tp.GetSelection();'
        r'      if ($ranges.Count -gt 0 -and $ranges[0].GetText(-1).Trim().Length -gt 0) {'
        '        "true"; exit'
        '      }'
        '    }'
        r'    $vp = $null;'
        r'    if ($e.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$vp)) {'
        r'      if ($vp.Current.IsReadOnly -eq $false -and $vp.Current.Value.Trim().Length -gt 0) {'
        r'        $sel = $null;'
        r'        if ($e.TryGetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern, [ref]$sel)) {'
        r'          if ($sel.Current.GetSelection().Length -gt 0) { "true"; exit }'
        '        }'
        '      }'
        '    }'
        '  }'
        '} catch { }'
        '"false"';
    try {
      final result = await Process.run(
        'powershell',
        ['-NoProfile', '-NonInteractive', '-Command', script],
        stdoutEncoding: utf8,
      ).timeout(const Duration(seconds: 15));
      return result.stdout.toString().trim().toLowerCase() == 'true';
    } catch (e) {
      debugPrint('[InputSimulator] hasSelectedText failed: $e');
      return false;
    }
  }

  static Offset getPhysicalCursorPosition() {
    final lpPoint = calloc<POINT>();
    GetCursorPos(lpPoint);
    final offset = Offset(lpPoint.ref.x.toDouble(), lpPoint.ref.y.toDouble());
    free(lpPoint);
    return offset;
  }

  /// Finds the first top-level window whose title contains [substring].
  /// Returns `0` if no match is found.
  static int findWindowByTitle(String substring) {
    final lower = substring.toLowerCase();
    final desktop = GetDesktopWindow();
    final buffer = wsalloc(256);
    var hwnd = GetWindow(desktop, GW_CHILD);
    while (hwnd != 0) {
      final len = GetWindowText(hwnd, buffer, 256);
      if (len > 0) {
        final title = buffer.toDartString().toLowerCase();
        if (title.contains(lower)) {
          free(buffer);
          return hwnd;
        }
      }
      hwnd = GetWindow(hwnd, GW_HWNDNEXT);
    }
    free(buffer);
    return 0;
  }

  /// First top-level window with a title for which [matches] returns true.
  ///
  /// [matches] receives the window title and its process name (lower case,
  /// without `.exe`). Used by tests to find a window of a given application
  /// without hard-coding a title.
  static int findWindow(bool Function(String title, String process) matches) {
    final desktop = GetDesktopWindow();
    final buffer = wsalloc(256);
    var hwnd = GetWindow(desktop, GW_CHILD);
    while (hwnd != 0) {
      final len = GetWindowText(hwnd, buffer, 256);
      if (len > 0) {
        final title = buffer.toDartString();
        if (matches(title, getProcessName(hwnd).toLowerCase())) {
          free(buffer);
          return hwnd;
        }
      }
      hwnd = GetWindow(hwnd, GW_HWNDNEXT);
    }
    free(buffer);
    return 0;
  }

  /// Top-level window under the screen point ([x], [y]) in physical pixels.
  ///
  /// Returns `0` when there is nothing there. The point is resolved through
  /// `GetAncestor(..., GA_ROOT)` so the result is the application's real window
  /// rather than an inner control — reading or typing into an inner control of
  /// a different process is not something Typecraft supports.
  static int windowAtPoint(int x, int y) {
    final point = calloc<POINT>();
    try {
      point.ref.x = x;
      point.ref.y = y;
      final hit = WindowFromPoint(point.ref);
      if (hit == 0) return 0;
      final root = GetAncestor(hit, GA_ROOT);
      return root == 0 ? hit : root;
    } finally {
      free(point);
    }
  }

  /// Visible top-level windows, in no particular order.
  ///
  /// Used by the target chooser. Filters out windows the user cannot see, so
  /// the list is what is on the taskbar rather than every hidden helper window
  /// the applications keep around.
  static List<int> listTopLevelWindows() {
    final result = <int>[];
    final desktop = GetDesktopWindow();
    var hwnd = GetWindow(desktop, GW_CHILD);
    while (hwnd != 0) {
      final style = GetWindowLongPtr(hwnd, GWL_STYLE);
      const wsVisible = 0x10000000;
      if ((style & wsVisible) != 0) {
        result.add(hwnd);
      }
      hwnd = GetWindow(hwnd, GW_HWNDNEXT);
    }
    return result;
  }

  /// Collects visible text from all child windows of [hwnd] recursively.
  static List<String> collectChildWindowTexts(int hwnd) {
    final texts = <String>[];
    final buffer = wsalloc(256);
    _collectChildWindowTextsRecursive(hwnd, buffer, texts);
    free(buffer);
    return texts;
  }

  static void _collectChildWindowTextsRecursive(
    int hwnd,
    Pointer<Utf16> buffer,
    List<String> texts,
  ) {
    var child = GetWindow(hwnd, GW_CHILD);
    while (child != 0) {
      final len = GetWindowText(child, buffer, 256);
      if (len > 0) texts.add(buffer.toDartString());
      _collectChildWindowTextsRecursive(child, buffer, texts);
      child = GetWindow(child, GW_HWNDNEXT);
    }
  }
}
