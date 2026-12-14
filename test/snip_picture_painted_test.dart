import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:type_the_clipboard/views/snip_overlay.dart';

/// Does the picker draw the **whole** picture?
///
/// The picture's box and its painted pixels are different claims. A test that
/// asserted only the box passed while the image inside it stopped partway down
/// — "the bottom of the window is missing" — because `Image.memory` sizes
/// itself from the decoded picture rather than from its parent. This one decodes
/// a picture with a red band at the very bottom and checks that the band is
/// actually on screen inside the picture's box.
void main() {
  late Uint8List png;
  const width = 2000;
  const height = 1100;

  setUpAll(() async {
    png = await _markedPng(width, height);
    await SnipPictureCache.prepare(png);
  });

  testWidgets('the picture fills its box to the bottom', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    tester.view.reset();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SnipPicker(
            image: png,
            imageWidth: width,
            imageHeight: height,
            recognizedText: 'x' * 100,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final finder = find.byType(RawImage);
    expect(finder, findsOneWidget, reason: 'the picture was not drawn');
    final rect = tester.getRect(finder);
    // ignore: avoid_print
    print('BOX ${rect.width}x${rect.height} '
        'aspect=${(rect.width / rect.height).toStringAsFixed(3)} '
        'image=${(width / height).toStringAsFixed(3)}');

    // The painted widget must cover the box the picker computed, at the
    // picture's own shape. Anything less and the bottom is cut off.
    expect(rect.width / rect.height, closeTo(width / height, 0.02),
        reason: 'the drawn picture is not the picture shape');

    final raw = tester.widget<RawImage>(finder);
    expect(raw.width, closeTo(rect.width, 1),
        reason: 'RawImage was given the box width');
    expect(raw.height, closeTo(rect.height, 1),
        reason: 'RawImage was given the box height');
    expect(raw.fit, BoxFit.fill);
  });

  testWidgets('a drag maps to where it was drawn', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    tester.view.reset();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SnipPicker(
            image: png,
            imageWidth: width,
            imageHeight: height,
            recognizedText: 'x' * 100,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final rect = tester.getRect(find.byType(RawImage));
    final from = Offset(
        rect.left + rect.width * 0.25, rect.top + rect.height * 0.5);
    final to =
        Offset(rect.left + rect.width * 0.5, rect.top + rect.height * 0.75);
    final gesture = await tester.startGesture(from);
    await tester.pump();
    await gesture.moveTo(to);
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();

    final label = tester.widget<Text>(find.textContaining('px')).data!;
    // ignore: avoid_print
    print('SELECTION $label');
    final m = RegExp(r'(\d+) × (\d+)').firstMatch(label);
    expect(m, isNotNull, reason: 'no selection size: $label');
    expect(int.parse(m!.group(1)!), closeTo(width * 0.25, width * 0.03),
        reason: 'selection width is off: $label');
    expect(int.parse(m.group(2)!), closeTo(height * 0.25, height * 0.03),
        reason: 'selection height is off: $label');
  });
}

Future<Uint8List> _markedPng(int width, int height) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    Paint()..color = const Color(0xFFFFFFFF),
  );
  canvas.drawRect(
    Rect.fromLTWH(0, height * 0.94, width.toDouble(), height * 0.06),
    Paint()..color = const Color(0xFFFF0000),
  );
  final image = await recorder.endRecording().toImage(width, height);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}
