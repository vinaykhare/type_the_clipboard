import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:type_the_clipboard/core/target_window.dart';
import 'package:type_the_clipboard/input_simulator.dart';

/// The target window is what every tab reads from and types into, so the rules
/// that keep it honest are pinned here.
///
/// A target is only ever set explicitly — by a hotkey, or by the user clicking a
/// window. If Typecraft ever inferred it from "whatever is focused now", text
/// would land in the wrong document, which has happened before and is why the
/// hotkey records the target *before* showing the panel.
void main() {
  test('starts with no target', () {
    final target = TargetWindow();
    expect(target.hasTarget, isFalse);
    expect(target.handle, 0);
    expect(target.title, '');
  });

  test(
    'records a real window and its title',
    () {
      // The test process has no windows of its own, so a visible top-level
      // window is used; skip when there is none (headless session).
      final hwnd = InputSimulator.findWindow((title, process) {
        return title.trim().isNotEmpty && process != 'typecraft';
      });
      if (hwnd == 0) {
        // ignore: avoid_print
        print('SKIP: no window to target');
        return;
      }
      final target = TargetWindow();
      var notifications = 0;
      target.addListener(() => notifications++);

      target.set(hwnd);
      expect(target.handle, hwnd);
      expect(target.hasTarget, isTrue);
      expect(target.title, InputSimulator.getWindowText(hwnd));
      expect(notifications, 1);
    },
    skip: !Platform.isWindows,
    timeout: const Timeout(Duration(minutes: 1)),
  );

  test('setting the same window again notifies nothing', () {
    final target = TargetWindow();
    var notifications = 0;
    target.addListener(() => notifications++);
    target.set(0);
    // Already 0: no change, no notification.
    expect(notifications, 0);
  });

  test('clear forgets the target', () {
    final target = TargetWindow();
    target.clear();
    expect(target.handle, 0);
    expect(target.hasTarget, isFalse);
    expect(target.title, '');
  });
}
