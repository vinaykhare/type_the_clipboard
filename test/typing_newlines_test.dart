import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

/// The newline behaviour of the typing path, tested without any window.
///
/// The clipboard tab types multi-line text through `InputSimulator.typeText`,
/// which splits on `LineSplitter` and sends Enter between lines. A regression
/// here shows up as "I am awesomeI am awesome" in the target.
void main() {
  group('LineSplitter on typical clipboard content', () {
    test('splits LF-terminated lines', () {
      final lines = const LineSplitter().convert('a\nb\nc');
      expect(lines, ['a', 'b', 'c']);
    });

    test('splits CRLF-terminated lines', () {
      final lines = const LineSplitter().convert('a\r\nb\r\nc');
      expect(lines, ['a', 'b', 'c']);
    });

    test('drops a trailing newline instead of emitting a blank line', () {
      // Dart's LineSplitter does not return a trailing empty string, which is
      // what we want: "a\nb\n" is two lines, not two lines and a blank one.
      final lines = const LineSplitter().convert('a\nb\n');
      expect(lines, ['a', 'b']);
    });

    test('does not split a single line', () {
      final lines = const LineSplitter().convert('I am awesome');
      expect(lines, ['I am awesome']);
    });

    test('counts the separators a 9-line paste needs', () {
      final text = List.filled(9, 'I am awesome').join('\n');
      final lines = const LineSplitter().convert(text);
      expect(lines, hasLength(9));
      // 9 lines need 8 separators between them.
      expect(lines.length - 1, 8);
    });
  });
}
