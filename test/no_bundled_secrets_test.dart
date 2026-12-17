import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Secrets must never reach a build.
///
/// A Flutter **asset is compiled into the app**. `.env` is deliberately
/// bundled so a fresh install has usable defaults — which means it is shipped
/// to every downloader, so it must never hold a real value. This guard asserts
/// the placeholders are still placeholders: the day someone pastes a real TOTP
/// seed or API key into `.env`, the test fails before a build can carry it.
///
/// It happened the other way round once: `.env` was an asset *and* held real
/// values, so every local build carried the TOTP seed, the LLM API key and the
/// other secrets. `.gitignore` kept the repository clean and did nothing for
/// the binary, which is why the leak stayed invisible.
void main() {
  /// Values that must never appear in a bundled `.env`.
  const placeholders = {'', 'CHANGEME'};

  /// A placeholder URL is fine: `.example` is reserved by RFC 2606 and can
  /// never resolve, so it cannot leak a real endpoint or be reached by accident.
  bool isPlaceholderUrl(String value) {
    return value.startsWith('https://') && value.contains('.example');
  }

  test('the bundled .env holds only placeholders', () {
    final env = File('.env');
    expect(env.existsSync(), isTrue,
        reason: '.env is declared as an asset; without the file the build '
            'fails in CI rather than here');

    final offenders = <String>[];
    for (final raw in env.readAsLinesSync()) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final eq = line.indexOf('=');
      if (eq <= 0) continue;
      final key = line.substring(0, eq).trim();
      final value = line.substring(eq + 1).trim();
      if (!placeholders.contains(value) && !isPlaceholderUrl(value)) {
        offenders.add(key);
      }
    }

    expect(offenders, isEmpty,
        reason: 'the bundled .env has real-looking values for $offenders. It is '
            'compiled into every build and handed to anyone who downloads the '
            'app. Keep placeholders here; put real values in Typecraft\'s '
            'Settings, which override these.');
  });

  test('pubspec does not bundle any other secret-bearing file', () {
    final pubspec = File('pubspec.yaml').readAsLinesSync();
    final start = pubspec.indexWhere((l) => l.trim() == 'assets:');
    expect(start, greaterThan(-1), reason: 'no assets section found');
    var end = pubspec.length;
    for (var i = start + 1; i < pubspec.length; i++) {
      final line = pubspec[i];
      if (line.trim().isEmpty) continue;
      final indent = line.length - line.trimLeft().length;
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
        .map((l) => l.split(' #').first.trim())
        .toList();

    // `.env` is expected and checked above. Everything else is forbidden.
    const forbidden = ['.kdbx', '.key', '.pem', '.pfx', '.env.local'];
    for (final entry in entries) {
      for (final bad in forbidden) {
        expect(entry.endsWith(bad), isFalse,
            reason: 'pubspec bundles "$entry": a Flutter asset is compiled '
                'into the app, so this ships its contents to every downloader.');
      }
    }
  });
}
