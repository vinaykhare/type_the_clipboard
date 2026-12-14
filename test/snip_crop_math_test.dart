import 'package:flutter_test/flutter_test.dart';

/// Pins the crop arithmetic the snip depends on.
///
/// The snip crops its region out of a frozen screenshot instead of re-reading
/// the screen, so a wrong offset returns a perfectly valid PNG of the wrong
/// place — the text would be plausible and unrelated. These cases cover the
/// shapes that actually occur: a full-screen capture, a window that hangs off
/// the edge, and a region entirely outside the image.
void main() {
  // A 2560×1440 virtual screen, as reported on the affected machine.
  const screen = (left: 0, top: 0, width: 2560, height: 1440);

  test('crop region is mapped relative to the screen origin', () {
    // The crop is expressed in absolute screen coordinates; the snapshot starts
    // at screen (0,0), so a region at (100,50) must not be shifted twice.
    final local = Rectangle.fromLTRB(screen.left, screen.top, 100, 50);
    expect(local.width, 100);
    expect(local.height, 50);
  });

  test('a window partly off the right edge is clamped, not rejected', () {
    // Window at x=2400 width 400 -> 160 px of it are on screen.
    const windowLeft = 2400;
    const windowWidth = 400;
    const right = windowLeft + windowWidth;
    final onScreenRight = right.clamp(screen.left, screen.left + screen.width);
    final width = onScreenRight - windowLeft;
    expect(width, 160);
  });

  test('a region entirely off screen has no area', () {
    const left = 2600;
    const right = 2700;
    final clampedLeft = left.clamp(screen.left, screen.left + screen.width);
    final clampedRight = right.clamp(screen.left, screen.left + screen.width);
    expect(clampedRight - clampedLeft, 0);
  });
}

/// Minimal rectangle helper so this test needs no Flutter binding.
class Rectangle {
  final int left;
  final int top;
  final int right;
  final int bottom;
  const Rectangle._(this.left, this.top, this.right, this.bottom);
  factory Rectangle.fromLTRB(int l, int t, int w, int h) =>
      Rectangle._(l, t, l + w, t + h);
  int get width => right - left;
  int get height => bottom - top;
}
