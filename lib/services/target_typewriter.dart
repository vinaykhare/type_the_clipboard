import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:type_the_clipboard/core/typing_guard.dart';
import 'package:type_the_clipboard/input_simulator.dart';

/// The single, guarded way to put text into another window.
///
/// Every tab that types into the target (AI result, clipboard entry, OTP,
/// credentials) goes through [TargetTypewriter.write]. Keeping one
/// implementation matters: the clipboard tab once had its own unguarded copy
/// and a long entry, typed while the user switched windows, scattered itself
/// across every window that took focus.
///
/// The contract:
///
/// * the target is brought to the front first, and **nothing is typed** if it
///   refuses focus;
/// * every character re-checks the target is still focused, so switching away
///   stops typing at the next character;
/// * the global abort hotkey stops it at any point;
/// * long text is pasted when allowed, falling back to typing if the clipboard
///   cannot be written.
class TargetTypewriter {
  /// Above this many characters, typing per character is too slow to be
  /// useful, so a paste is used when [pasteLong] allows it.
  static const int longTextThreshold = 3000;

  /// Writes [text] into [hwnd].
  ///
  /// [cancel] is polled before every character and every line break.
  /// [onStopped] fires once if typing ends early, with a reason suitable for
  /// the UI.
  ///
  /// Returns a [WriteOutcome] describing what happened, so callers can show an
  /// honest status rather than assuming success.
  static Future<WriteOutcome> write(
    String text, {
    required int hwnd,
    bool chatMode = false,
    int delayMs = 8,
    bool pasteLong = true,
    bool Function()? cancel,
    void Function(String reason)? onStopped,
  }) async {
    if (hwnd == 0) return WriteOutcome.noTarget;

    var stoppedReason = 'Typing stopped.';
    var earlyStop = false;

    bool cancelled() => cancel?.call() ?? false;

    try {
      final focused = await TypingGuard.runValue<bool>(
        () async {
          final ok = await InputSimulator.activateWindow(hwnd);
          if (!ok) return false;

          // A focus switch is not the same as the target being ready to take
          // keystrokes: remote sessions (Citrix, VMware, RDP) acknowledge the
          // window before their input pipe accepts synthetic keys, and the
          // first characters are dropped. Six digits typed 10 ms apart lost
          // all but the last two; the result looked like a truncated code.
          // Wait for focus to hold still before typing anything.
          await _waitForStableFocus(hwnd);

          if (text.length > longTextThreshold && pasteLong) {
            if (cancelled()) return true;
            try {
              await Clipboard.setData(ClipboardData(text: text));
            } catch (e) {
              // A blocked clipboard must not mean "nothing typed": fall back.
              debugPrint('[TargetTypewriter] clipboard write failed: $e');
              await _typeAll(text, hwnd, chatMode, delayMs, cancelled,
                  onEarlyStop: (reason) {
                earlyStop = true;
                stoppedReason = reason;
              });
              return true;
            }
            await Future<void>.delayed(const Duration(milliseconds: 80));
            if (cancelled()) return true;
            await InputSimulator.pasteViaShortcut();
            return true;
          }

          await _typeAll(text, hwnd, chatMode, delayMs, cancelled,
              onEarlyStop: (reason) {
            earlyStop = true;
            stoppedReason = reason;
          });
          return true;
        },
      );

      if (focused == false) return WriteOutcome.noFocus;
      if (earlyStop) {
        onStopped?.call(stoppedReason);
        return WriteOutcome.stoppedEarly;
      }
      if (cancelled()) {
        onStopped?.call(stoppedReason);
        return WriteOutcome.cancelled;
      }
      return WriteOutcome.done;
    } catch (e) {
      debugPrint('[TargetTypewriter] write failed: $e');
      return WriteOutcome.failed;
    }
  }

  /// Waits until the target has held focus for a short settle period.
  ///
  /// Returns as soon as focus is stable; gives up after [maxWait] so a target
  /// that never settles cannot hang typing. Remote-desktop clients need this:
  /// they report focus before their guest input path is ready.
  static Future<void> _waitForStableFocus(
    int hwnd, {
    Duration settle = const Duration(milliseconds: 250),
    Duration maxWait = const Duration(milliseconds: 1200),
  }) async {
    final deadline = DateTime.now().add(maxWait);
    var stableSince = DateTime.now();
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (!InputSimulator.isFocusTarget(hwnd)) {
        // Lost it again; restart the settle clock rather than typing mid-switch.
        stableSince = DateTime.now();
        continue;
      }
      if (DateTime.now().difference(stableSince) >= settle) return;
    }
  }

  /// Processes that render a **remote session** rather than a local one.
  ///
  /// Keys sent to these travel over a virtual channel, so the guest can be a
  /// frame or two behind: characters arrive before the new line exists and
  /// the first ones of the line are lost. Detection only picks a longer pause;
  /// it never changes what is typed.
  static const Set<String> _remoteProcesses = {
    'wfica32', // Citrix ICA/HDX client
    'cdviewer', // Citrix Workspace Desktop Viewer
    'receiver', // Citrix Workspace app
    'vmware-vmx',
    'vmware-view', // VMware Horizon
    'vmconnect', // Hyper-V
    'mstsc', // RDP
    'rdcman',
  };

  static bool isRemoteTarget(int hwnd) {
    final name = InputSimulator.getProcessName(hwnd).toLowerCase();
    if (name.isEmpty) return false;
    final base = name.endsWith('.exe')
        ? name.substring(0, name.length - 4)
        : name;
    return _remoteProcesses.contains(base) ||
        _remoteProcesses.contains(name);
  }

  static Future<void> _typeAll(
    String text,
    int hwnd,
    bool chatMode,
    int delayMs,
    bool Function() cancelled, {
    required void Function(String) onEarlyStop,
  }) {
    // A remote session needs longer between lines; see the comment in
    // `InputSimulator.typeText`. Local targets keep the snappy default.
    final newlineDelay = isRemoteTarget(hwnd) ? 120 : 0;
    return InputSimulator.typeText(
      text,
      delayMs: delayMs,
      chatMode: chatMode,
      newlineDelayMs: newlineDelay,
      shouldContinue: () {
        if (cancelled()) return false;
        if (!InputSimulator.isFocusTarget(hwnd)) {
          onEarlyStop('Typing stopped: the target window lost focus.');
          return false;
        }
        return true;
      },
    );
  }
}

/// How a [TargetTypewriter.write] call ended.
enum WriteOutcome {
  /// Everything was written.
  done,

  /// The target refused focus; nothing was written.
  noFocus,

  /// The target lost focus part-way; part of the text was written.
  stoppedEarly,

  /// The user aborted.
  cancelled,

  /// There was no target window at all.
  noTarget,

  /// An unexpected error occurred.
  failed,
}
