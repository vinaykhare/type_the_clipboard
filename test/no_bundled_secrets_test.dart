import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Secrets must never reach a build.
///
/// A Flutter **asset is compiled into the app**, so listing `.env` under
/// `assets:` shipped the TOTP seed, the LLM API key, the MSAuth secret and the
/// MobilePASS PIN inside every build — including one downloaded by a stranger.
/// `.gitignore` protects the repository and does nothing for the binary, which
/// is what made this invisible: the repo was clean and the release was not.
void main() {
  test('pubspec does not bundle secret-bearing files', () {
    final pubspec = File('pubspec.yaml').readAsLinesSync();

    // The `assets:` section only.
    final start = pubspec.indexWhere((l) => l.trim() == 'assets:');
    expect(start, greaterThan(-1), reason: 'no assets section found');
    var end = pubspec.length;
    for (var i = start + 1; i < pubspec.length; i++) {
      final line = pubspec[i];
      if (line.trim().isEmpty) continue;
      final indent = line.length - line.trimLeft().length;
      // A new top-level key ends the list.
      if (indent <= 2 && !line.trimLeft().startsWith('-')) {
        end = i;
        break;
      }
    }
    final entries = pubspec
        .sublist(start + 1, end)
        .map((l) => l.trim())
        .where((l) => l.startsWith('- '))
        .map((l) => l.substring(2).trim())
        // Strip a trailing inline comment.
        .map((l) => l.split(' #').first.trim())
        .toList();

    const forbidden = [
      '.env',
      '.kdbx',
      '.key',
      '.pem',
      '.pfx',
    ];
    for (final entry in entries) {
      for (final bad in forbidden) {
        expect(entry.endsWith(bad), isFalse,
            reason: 'pubspec bundles "$entry" as an asset. A Flutter asset is '
                'compiled into the app, so this ships its contents to every '
                'downloader. Keep it out of build/ and out of assets:.');
      }
    }
  });

  test('a .env file that exists is git-ignored', () {
    final gitignore = File('.gitignore').readAsLinesSync();
    expect(
      gitignore.map((l) => l.trim()).contains('.env'),
      isTrue,
      reason: '.env holds real secrets and must never be committed',
    );
  });
}
