import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// Converts between Flutter's logical pixels and the physical screen pixels
/// that GDI captures use.
///
/// The runner manifest declares **PerMonitorV2** DPI awareness, so the two
/// coordinate spaces differ whenever display scaling is not 100%. A region
/// dragged at 125% would be captured offset and undersized if the raw
/// `Rect` were passed to `ScreenCaptureService.captureRegion`, which works in
/// physical pixels.
///
/// Kept as a pure function so the arithmetic is testable without a window.
/// Flutter places the full-screen overlay at the display origin, so the scale
/// of its `View` is the conversion factor for the whole virtual screen.
double physicalScaleFor({required double logicalWidth, required double viewWidth}) {
  if (viewWidth <= 0 || logicalWidth <= 0) return 1;
  return viewWidth / logicalWidth;
}

/// Scales a logical [rect] into physical pixels using [scale].
///
/// Rounds outward: a half-pixel trimmed at the edge would cut text off the
/// capture, which is worse than a pixel of margin.
math.Rectangle<int> toPhysical(math.Rectangle<num> rect, double scale) {
  final left = (rect.left * scale).floor();
  final top = (rect.top * scale).floor();
  final right = (rect.right * scale).ceil();
  final bottom = (rect.bottom * scale).ceil();
  return math.Rectangle<int>(left, top, right - left, bottom - top);
}

/// Normalises a drag into a positive-area rectangle.
///
/// Dragging up or left yields negative width/height; every consumer downstream
/// (GDI, OCR) expects a positive-area rect.
math.Rectangle<num> normaliseDrag(Offset start, Offset end) {
  final left = math.min(start.dx, end.dx);
  final top = math.min(start.dy, end.dy);
  return math.Rectangle<num>(
    left,
    top,
    (start.dx - end.dx).abs(),
    (start.dy - end.dy).abs(),
  );
}

/// Clamps [rect] to [bounds], so a drag that leaves the target window (or the
/// screen) cannot produce a capture outside it.
math.Rectangle<num> clampTo(math.Rectangle<num> rect, math.Rectangle<num> bounds) {
  final left = rect.left.clamp(bounds.left, bounds.right);
  final top = rect.top.clamp(bounds.top, bounds.bottom);
  final right = rect.right.clamp(bounds.left, bounds.right);
  final bottom = rect.bottom.clamp(bounds.top, bounds.bottom);
  return math.Rectangle<num>(left, top, right - left, bottom - top);
}

/// Whether [rect] is big enough to be a deliberate drag rather than a stray
/// click. Below this, the snip is cancelled instead of capturing a sliver.
bool isUsableRegion(math.Rectangle<num> rect, {double minimum = 8}) {
  return rect.width >= minimum && rect.height >= minimum;
}

/// The largest rectangle of [imageWidth]×[imageHeight]'s shape that fits in
/// [available].
///
/// The picker draws the picture with `BoxFit.fill`, so whatever box this
/// returns **is** the picture's shape: every drag coordinate maps to exactly
/// one image pixel. When the box was allowed to take the height of its parent
/// instead, the picture was stretched vertically while the drag maths still
/// divided by the assumed height, and every selection landed short of where it
/// was drawn.
///
/// Returns a zero-sized rectangle when there is no room at all.
Size fitImageBox(
  Size available,
  int imageWidth,
  int imageHeight, {
  double minimum = 1,
}) {
  if (imageWidth <= 0 || imageHeight <= 0) return Size.zero;
  if (available.width < minimum || available.height < minimum) return Size.zero;
  final aspect = imageWidth / imageHeight;
  var width = available.width;
  var height = width / aspect;
  if (height > available.height) {
    height = available.height;
    width = height * aspect;
  }
  return Size(width, height);
}

/// Maps a rectangle drawn on a box of [box] onto the image's own pixels.
///
/// Rounds outward: a half pixel trimmed at the edge cuts text off the crop,
/// which is worse than a pixel of margin.
math.Rectangle<int> drawnToImage(
  Rect drawn,
  Size box,
  int imageWidth,
  int imageHeight,
) {
  if (box.width <= 0 || box.height <= 0) {
    return math.Rectangle<int>(0, 0, imageWidth, imageHeight);
  }
  final sx = imageWidth / box.width;
  final sy = imageHeight / box.height;
  final left = (drawn.left * sx).floor().clamp(0, imageWidth);
  final top = (drawn.top * sy).floor().clamp(0, imageHeight);
  final right = (drawn.right * sx).ceil().clamp(0, imageWidth);
  final bottom = (drawn.bottom * sy).ceil().clamp(0, imageHeight);
  return math.Rectangle<int>(left, top, right - left, bottom - top);
}

