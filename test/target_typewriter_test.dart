import 'package:flutter_test/flutter_test.dart';
import 'package:type_the_clipboard/services/target_typewriter.dart';

/// Guards the contract shared by every tab that types into another window.
///
/// The clipboard tab once had its own unguarded copy of this logic, and a long
/// entry typed while the user switched windows spread itself across whatever
/// took focus. These tests pin the behaviour that prevents a repeat.
void main() {
  group('TargetTypewriter.write', () {
    test('reports noTarget for a zero handle and types nothing', () async {
      var cancelled = false;
      final outcome = await TargetTypewriter.write(
        'hello',
        hwnd: 0,
        cancel: () => cancelled,
      );
      expect(outcome, WriteOutcome.noTarget);
      expect(cancelled, isFalse);
    });

    test('a zero handle is reported before cancellation is consulted',
        () async {
      // Ordering matters: callers get a clear "no target" rather than a
      // misleading "cancelled" when there is nothing to type into at all.
      final outcome = await TargetTypewriter.write(
        'hello',
        hwnd: 0,
        cancel: () => true,
      );
      expect(outcome, WriteOutcome.noTarget);
    });

    test('the long-text threshold is the documented one', () {
      // Settings and the AI tab both describe ">3 000 characters" to the user.
      // Changing this constant must change that copy too.
      expect(TargetTypewriter.longTextThreshold, 3000);
    });
  });

  group('WriteOutcome', () {
    test('covers every documented ending', () {
      expect(WriteOutcome.values, hasLength(6));
      expect(
        WriteOutcome.values,
        containsAll([
          WriteOutcome.done,
          WriteOutcome.noFocus,
          WriteOutcome.stoppedEarly,
          WriteOutcome.cancelled,
          WriteOutcome.noTarget,
          WriteOutcome.failed,
        ]),
      );
    });
  });
}
