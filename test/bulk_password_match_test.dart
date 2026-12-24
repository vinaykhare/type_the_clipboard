import 'package:flutter_test/flutter_test.dart';
import 'package:type_the_clipboard/services/keepass_service.dart';

/// Minimal ref: the matching logic only reads these fields, so no native
/// `Entry` is needed (which is why [KeePassEntryRef.entry] is nullable).
KeePassEntryRef _ref({
  required String uuid,
  required String username,
  required String password,
  String title = '',
}) {
  return KeePassEntryRef(
    entry: null,
    groupUuid: 'g',
    groupName: 'g',
    uuid: uuid,
    title: title.isEmpty ? 'Entry $uuid' : title,
    username: username,
    password: password,
    url: '',
    notes: '',
  );
}

void main() {
  final entries = [
    _ref(uuid: '1', username: 'svc-api', password: 'old-1'),
    _ref(uuid: '2', username: 'svc-api', password: 'old-2'),
    _ref(uuid: '3', username: 'SVC-API', password: 'old-3'),
    _ref(uuid: '4', username: 'other', password: 'old-1'),
    _ref(uuid: '5', username: 'other', password: 'new-pw'),
  ];

  group('matchingForBulk', () {
    test('username mode matches exactly, not case-folded', () {
      final targets = KeePassService.matchingForBulk(
        entries,
        mode: BulkMatchMode.username,
        matchValue: 'svc-api',
        newPassword: 'new-pw',
      );
      expect(targets.map((e) => e.uuid), ['1', '2']);
    });

    test('password mode matches entries carrying the old value', () {
      final targets = KeePassService.matchingForBulk(
        entries,
        mode: BulkMatchMode.password,
        matchValue: 'old-1',
        newPassword: 'new-pw',
      );
      expect(targets.map((e) => e.uuid), ['1', '4']);
    });

    test('entries that already carry the new password are excluded', () {
      // Both "other" entries match, but entry 5 already has new-pw, so only
      // entry 4 is rewritten.
      final targets = KeePassService.matchingForBulk(
        entries,
        mode: BulkMatchMode.username,
        matchValue: 'other',
        newPassword: 'new-pw',
      );
      expect(targets.map((e) => e.uuid), ['4']);
    });

    test('selected mode only touches ticked uuids', () {
      final targets = KeePassService.matchingForBulk(
        entries,
        mode: BulkMatchMode.selected,
        matchValue: '',
        newPassword: 'new-pw',
        selectedUuids: {'2', '4'},
      );
      expect(targets.map((e) => e.uuid), ['2', '4']);
    });

    test('empty new password matches nothing', () {
      expect(
        KeePassService.matchingForBulk(
          entries,
          mode: BulkMatchMode.username,
          matchValue: 'svc-api',
          newPassword: '',
        ),
        isEmpty,
      );
    });
  });
}
