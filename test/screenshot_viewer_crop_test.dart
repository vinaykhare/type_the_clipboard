import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:type_the_clipboard/views/screenshot_viewer.dart';

/// Crop-in-the-viewer behaviour.
///
/// The viewer's job is to let the user narrow the picture **without going back
/// to the window**. A drag has to map to the picture's own pixels, and the
/// dialog must not report a crop when the user only looked at the picture —
/// either mistake replaces the user's source text with text from the wrong
/// area, and nothing reports an error.
void main() {
  late Uint8List png;
  const width = 1600;
  const height = 800;

  setUpAll(() async {
    png = await _solidPng(width, height);
  });

  Future<ViewerResult?> pumpViewer(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    tester.view.reset();

    ViewerResult? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await showDialog<ViewerResult>(
                context: context,
                builder: (_) => ScreenshotViewer(
                  image: png,
                  imageWidth: width,
                  imageHeight: height,
                  willSend: true,
                ),
              );
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return result;
  }

  testWidgets('closing without cropping reports no crop', (tester) async {
    await pumpViewer(tester);
    expect(find.textContaining('Double-click'), findsOneWidget,
        reason: 'the hint should tell the user cropping exists');

    await tester.tap(find.byTooltip('Close (Esc)'));
    await tester.pumpAndSettle();
    // Nothing was cropped, so no crop may be reported.
    expect(find.byType(ScreenshotViewer), findsNothing);
  });

  testWidgets('a double-click starts cropping', (tester) async {
    await pumpViewer(tester);
    final picture = find.byType(Image).first;
    await tester.tap(picture);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(picture);
    await tester.pumpAndSettle();

    expect(find.textContaining('Drag over'), findsWidgets,
        reason: 'crop mode should invite a drag');
    expect(find.text('Crop and read'), findsOneWidget);
  });

  testWidgets('a crop reports the region the user drew', (tester) async {
    ViewerResult? result;
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    tester.view.reset();

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await showDialog<ViewerResult>(
                context: context,
                builder: (_) => ScreenshotViewer(
                  image: png,
                  imageWidth: width,
                  imageHeight: height,
                  willSend: true,
                ),
              );
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    final picture = find.byType(Image).first;
    await tester.tap(picture);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(picture);
    await tester.pumpAndSettle();

    // Drag a quarter of the picture, top-left.
    final box = tester.getRect(find.byType(Image).last);
    final gesture = await tester.startGesture(
        Offset(box.left + box.width * 0.1, box.top + box.height * 0.1));
    await tester.pump();
    await gesture.moveTo(
        Offset(box.left + box.width * 0.6, box.top + box.height * 0.6));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();

    await tester.tap(find.text('Crop and read'));
    await tester.pumpAndSettle();

    expect(result, isNotNull, reason: 'no viewer result was returned');
    final region = result!.region;
    expect(region, isNotNull, reason: 'no region was reported');
    // Half the displayed box on each axis, mapped to picture pixels.
    expect(region!.width, closeTo(width * 0.5, width * 0.05));
    expect(region.height, closeTo(height * 0.5, height * 0.05));
    expect(region.left, closeTo(width * 0.1, width * 0.05));
    expect(region.top, closeTo(height * 0.1, height * 0.05));
  });
}

Future<Uint8List> _solidPng(int width, int height) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    Paint()..color = const Color(0xFFFFFFFF),
  );
  canvas.drawRect(
    Rect.fromLTWH(width * 0.1, height * 0.1, width * 0.5, height * 0.5),
    Paint()..color = const Color(0xFF000000),
  );
  final image = await recorder.endRecording().toImage(width, height);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}
