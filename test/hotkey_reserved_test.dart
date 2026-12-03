import 'package:flutter_test/flutter_test.dart';
import 'package:type_the_clipboard/models/hotkey_binding.dart';

/// Windows claims some combinations before any low-level hook sees them.
///
/// Verified on Windows 11: `RegisterHotKey` refuses `ctrl+escape` and
/// `ctrl+shift+escape`. Using one as an abort hotkey is not merely useless —
/// the keys reach the focused application, which is how an "abort" ended up
/// typing into Notepad++ and opening its Save-As dialog.
void main() {
  group('HotkeyBinding.reservedCombinations', () {
    test('flags ctrl+escape', () {
      final binding = HotkeyBinding.parse('ctrl+escape');
      expect(binding, isNotNull);
      expect(
        HotkeyBinding.reservedCombinations([binding]),
        isNotNull,
      );
    });

    test('flags ctrl+shift+escape (Task Manager)', () {
      final binding = HotkeyBinding.parse('ctrl+shift+escape');
      expect(binding, isNotNull);
      expect(HotkeyBinding.reservedCombinations([binding]), isNotNull);
    });

    test('accepts a usable combination', () {
      final binding = HotkeyBinding.parse('ctrl+alt+a');
      expect(binding, isNotNull);
      expect(HotkeyBinding.reservedCombinations([binding]), isNull);
    });

    test('checks every binding, not just the first', () {
      final usable = HotkeyBinding.parse('ctrl+alt+a');
      final reserved = HotkeyBinding.parse('ctrl+escape');
      expect(
        HotkeyBinding.reservedCombinations([usable, reserved]),
        isNotNull,
      );
    });

    test('ignores unparseable entries', () {
      final good = HotkeyBinding.parse('ctrl+alt+a');
      expect(HotkeyBinding.reservedCombinations([null, good]), isNull);
    });

    test('the default abort hotkey is not a reserved one', () {
      // The default must never be something Windows swallows; the whole point
      // of the abort is that it reaches Typecraft.
      final fallback =
          HotkeyBinding.parse('ctrl+alt+escape');
      expect(fallback, isNotNull);
      expect(HotkeyBinding.reservedCombinations([fallback]), isNull);
    });
  });
}
