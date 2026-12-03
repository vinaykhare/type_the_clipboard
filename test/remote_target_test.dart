import 'package:flutter_test/flutter_test.dart';
import 'package:type_the_clipboard/services/target_typewriter.dart';

/// Which processes count as remote sessions.
///
/// A remote target gets a longer pause after each line break. That pause is a
/// mitigation for characters being lost at the start of a line over Citrix
/// (the guest had not finished creating the line yet), so the detection must
/// not report ordinary local applications as remote — that would slow every
/// paste, and must not miss the Citrix clients.
void main() {
  group('isRemoteTarget', () {
    test('reports false for an invalid window', () {
      // No window means no process name; it must not be treated as remote.
      expect(TargetTypewriter.isRemoteTarget(0), isFalse);
    });
  });

  group('long text threshold', () {
    test('is the value the UI documents', () {
      // The AI tab and Settings both say ">3 000 characters".
      expect(TargetTypewriter.longTextThreshold, 3000);
    });
  });
}
