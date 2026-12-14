import 'package:flutter/foundation.dart';

import 'package:type_the_clipboard/input_simulator.dart';

/// The window Typecraft reads from and types into.
///
/// Every tab needs the same answer to "which window?", so it lives here rather
/// than in each view: the AI tab reads it, OTP types into it, the Credentials
/// tab matches against its title.
///
/// The target is **always explicit**. A window is recorded when a hotkey fires
/// (the hotkey knows what was in front at that instant) or when the user picks
/// one. It is never inferred from whatever happens to be focused later —
/// inferring it is how text ends up typed into the wrong document.
class TargetWindow extends ChangeNotifier {
  int _handle = 0;
  String _title = '';

  /// Window handle, or `0` when nothing is targeted.
  int get handle => _handle;

  /// Title as it was when chosen. Window titles change (an editor adds `*`),
  /// so this is a snapshot for display and matching, not a live value.
  String get title => _title;

  bool get hasTarget => _handle != 0;

  /// Records [hwnd] as the target, reading its title now.
  void set(int hwnd) {
    final title = hwnd == 0 ? '' : InputSimulator.getWindowText(hwnd);
    if (hwnd == _handle && title == _title) return;
    _handle = hwnd;
    _title = hwnd == 0 ? '' : title;
    notifyListeners();
  }

  /// Forgets the target.
  void clear() => set(0);
}
