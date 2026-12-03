import 'dart:async';
import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:win32/win32.dart';

import 'package:type_the_clipboard/input_simulator.dart';

/// Runs [task] while containing any keystrokes it sends by mistake.
///
/// Problem: `SendInput` types into whatever window currently has focus. If the
/// target window is read-only, minimised, or fails to take focus, the
/// synthetic keystrokes land in the wrong window (often this app) and the rest
/// of the batch keeps "typing" into something that is not the target.
///
/// Solution: install a low-level keyboard hook for the duration of the task.
/// The hook discards injected key events **unless** they carry our own tag
/// ([InputSimulator.injectedTag]). Our own keystrokes therefore pass through to
/// the real target window, while everything else that suddenly appears (for
/// example a batch that keeps going after focus moved) is swallowed.
///
/// The hook is thread-affine: it is installed, used and removed inside a
/// single [scheduleMicrotask] callback so it stays on the same isolate.
///
/// **The abort hotkey must still work while this is installed.** The guard
/// only swallows events carrying `LLKHF_INJECTED`; a real keypress has that
/// flag clear and reaches `CallNextHookEx`, so `hotkey_manager` (its own
/// low-level hook) still sees it. Anything that changes the condition above to
/// "swallow everything" would silently disable the abort hotkey at the exact
/// moment it is needed.
class TypingGuard {
  static final List<Pointer<IntPtr>> _hooks = [];

  /// Nesting depth, so a guard inside a guard does not unhook too early.
  static int _depth = 0;

  /// Invoked when the abort combination is pressed while the guard is active.
  ///
  /// The guard watches for it itself instead of relying on `hotkey_manager`
  /// seeing the key through the hook chain: `SetWindowsHookEx` installs hooks
  /// at the *front* of the chain, so this (later) hook runs before
  /// `hotkey_manager`'s, and `CallNextHookEx(0, ...)` does not reliably hand
  /// the event on to it. Owning the check here is the only version that does
  /// not depend on that chain.
  static VoidCallback? onAbortPressed;

  /// The abort combination, as a set of modifier mask + virtual-key code.
  /// `null` disables the built-in check.
  static ({bool ctrl, bool alt, bool shift, int vk})? abortBinding;

  static Pointer<NativeFunction<HOOKPROC>>? _proc;

  static Pointer<NativeFunction<HOOKPROC>> _hookProc() {
    return _proc ??= Pointer.fromFunction<HOOKPROC>(_keyboardProc, 0);
  }

  static bool get isActive => _depth > 0;

  /// Runs [task] with foreign injected keyboard input suppressed.
  static Future<void> run(Future<void> Function() task) async {
    await _runReporting<bool>(() async {
      await task();
      return true;
    });
  }

  /// Like [run], but returns what [task] returned.
  ///
  /// Needed by callers that must distinguish "the target refused focus" from
  /// "the task ran", instead of inferring it from a side-channel flag.
  static Future<T?> _runReporting<T>(Future<T> Function() task) {
    final completer = Completer<T?>();

    scheduleMicrotask(() async {
      Pointer<IntPtr>? hookAddress;
      var hooked = false;
      try {
        if (_depth == 0) {
          final address = SetWindowsHookEx(
            WH_KEYBOARD_LL,
            _hookProc(),
            0,
            0,
          );
          if (address != 0) {
            hookAddress = calloc<IntPtr>();
            hookAddress.value = address;
            _hooks.add(hookAddress);
            hooked = true;
          } else {
            debugPrint(
              '[TypingGuard] SetWindowsHookEx failed: ${GetLastError()}',
            );
          }
        }
        _depth++;

        final value = await task();
        if (!completer.isCompleted) completer.complete(value);
      } catch (e, s) {
        debugPrint('[TypingGuard] task failed: $e\n$s');
        if (!completer.isCompleted) completer.complete(null);
      } finally {
        _depth--;
        if (hooked && hookAddress != null) {
          UnhookWindowsHookEx(hookAddress.value);
          _hooks.remove(hookAddress);
          free(hookAddress);
        }
        if (!completer.isCompleted) completer.complete(null);
      }
    });

    return completer.future;
  }

  /// Runs [task] and returns its result, or `null` if it threw.
  static Future<T?> runValue<T>(Future<T> Function() task) =>
      _runReporting<T>(task);
}

/// Discards injected key events unless we sent them ourselves, and reports the
/// abort combination so typing can be stopped without the hook chain.
///
/// `Alt` is swallowed while its own key is held **only if** it is part of the
/// abort combination and no other modifier was pressed first — otherwise a
/// loose `Alt` reaches the target and opens its menu bar (Notepad++'s "File"),
/// which is how the abort appeared to "open a dialog" instead of stopping.
/// `Ctrl` and `Shift` are left alone so ordinary shortcuts such as `Ctrl+C`
/// keep working in the target while typing runs.
int _keyboardProc(int nCode, int wParam, int lParam) {
  try {
    if (nCode >= 0 && lParam != 0) {
      final kb = Pointer<KBDLLHOOKSTRUCT>.fromAddress(lParam).ref;
      final isInjected = (kb.flags & LLKHF_INJECTED) != 0;
      if (isInjected && kb.dwExtraInfo != InputSimulator.injectedTag) {
        // Foreign synthetic input: swallow it.
        return 1;
      }

      final binding = TypingGuard.abortBinding;
      final callback = TypingGuard.onAbortPressed;
      if (!isInjected && binding != null && callback != null) {
        final isKeyDown = wParam == WM_KEYDOWN || wParam == WM_SYSKEYDOWN;
        final ctrlDown = (GetAsyncKeyState(VK_CONTROL) & 0x8000) != 0;
        final altDown = (GetAsyncKeyState(VK_MENU) & 0x8000) != 0;
        final shiftDown = (GetAsyncKeyState(VK_SHIFT) & 0x8000) != 0;

        if (isKeyDown && kb.vkCode == binding.vk) {
          if (ctrlDown == binding.ctrl &&
              altDown == binding.alt &&
              shiftDown == binding.shift) {
            callback();
            // Swallow the final key so the target does not also act on it.
            return 1;
          }
        }

        // Swallow Alt entirely when it is part of the abort combination: a
        // loose press would open the target's menu bar mid-typing (Notepad++'s
        // "File"), and the release must go too or the target still activates
        // its menu. Ctrl and Shift are left alone so Ctrl+C keeps working.
        if (binding.alt && kb.vkCode == VK_MENU) {
          return 1;
        }
      }
    }
  } catch (e) {
    debugPrint('[TypingGuard] hook error: $e');
  }
  return CallNextHookEx(0, nCode, wParam, lParam);
}
