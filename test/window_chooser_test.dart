import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:win32/win32.dart';

import 'package:type_the_clipboard/views/window_picker.dart';

/// The target chooser is a list of open windows, so the list has to be real.
///
/// A chooser that silently returns nothing, or returns untitled helper windows
/// ("Default IME", the tray overflow), is unusable in a way no screenshot test
/// would catch: the user just sees an empty dialog and concludes Typecraft is
/// broken. These checks are live, against whatever is open on this machine.
void main() {
  test(
    'lists named, visible windows and no Typecraft entries',
    () {
      final choices = listTargetWindows(selfHandle: 0);
      // ignore: avoid_print
      print('windows found: ${choices.length}');
      for (final c in choices.take(12)) {
        // ignore: avoid_print
        print('  ${c.process}: ${c.title}');
      }

      expect(choices, isNotEmpty,
          reason: 'no windows listed; the chooser would be empty');

      for (final c in choices) {
        expect(c.title.trim(), isNotEmpty);
        expect(c.handle, isNot(0));
        expect(c.process.toLowerCase(), isNot('typecraft'));
        // Windows that cannot be recognised are worse than missing entries.
        expect(c.title, isNot('Default IME'));
        expect(c.title, isNot('MSCTFIME UI'));
      }
    },
    skip: !Platform.isWindows,
    timeout: const Timeout(Duration(minutes: 1)),
  );

  test(
    'listed handles are real windows',
    () {
      final choices = listTargetWindows(selfHandle: 0);
      if (choices.isEmpty) {
        // ignore: avoid_print
        print('SKIP: no windows open');
        return;
      }
      // A window may close between listing and use; at least one must still be
      // a live window, or the chooser is offering handles that do not exist.
      var alive = 0;
      for (final c in choices) {
        if (IsWindow(c.handle) != 0) alive++;
      }
      expect(alive, greaterThan(0));
    },
    skip: !Platform.isWindows,
    timeout: const Timeout(Duration(minutes: 1)),
  );
}
