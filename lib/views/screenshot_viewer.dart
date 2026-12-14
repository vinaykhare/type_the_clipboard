import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'package:type_the_clipboard/core/snip_geometry.dart';

/// What the viewer closed with.
///
/// `null` means "no change": the picture is left exactly as it was.
class ViewerResult {
  /// The cropped picture, or `null` when the viewer was only read.
  final Uint8List? crop;

  /// The region the user drew, in the picture's own pixels.
  final math.Rectangle<int>? region;

  const ViewerResult({required this.crop, required this.region});
}

/// Shows the attached picture at full size, and can crop it.
///
/// Two jobs in one surface, because the second is a correction of the first:
/// confirming what will be sent, and narrowing it without re-reading the window.
/// Re-reading would mean going back to the target, focusing it and capturing
/// again — which is exactly what the user is trying to avoid.
///
/// Cropping is offered twice on purpose: a **Crop** button, because the whole
/// application must stay usable without a keyboard, and a **double-click** on
/// the picture, because that is the natural gesture once the viewer is open.
class ScreenshotViewer extends StatefulWidget {
  final Uint8List image;
  final int imageWidth;
  final int imageHeight;

  /// Whether the picture will actually be sent, shown in the header.
  final bool willSend;

  const ScreenshotViewer({
    super.key,
    required this.image,
    required this.imageWidth,
    required this.imageHeight,
    required this.willSend,
  });

  @override
  State<ScreenshotViewer> createState() => _ScreenshotViewerState();
}

class _ScreenshotViewerState extends State<ScreenshotViewer> {
  /// Crop mode: a drag draws the region to keep.
  bool _cropping = false;

  /// Drag in **displayed** coordinates (the box the picture is painted in).
  Offset? _start;
  Offset? _current;

  /// The displayed box, so a drag can be mapped to picture pixels.
  Size _box = Size.zero;

  Rect? get _dragRect {
    final start = _start;
    final end = _current;
    if (start == null || end == null) return null;
    if (start == end) return null;
    final r = normaliseDrag(start, end);
    return Rect.fromLTWH(
      r.left.toDouble(),
      r.top.toDouble(),
      r.width.toDouble(),
      r.height.toDouble(),
    );
  }

  math.Rectangle<int>? get _region {
    final drawn = _dragRect;
    if (drawn == null) return null;
    if (!isUsableRegion(
      math.Rectangle<num>(drawn.left, drawn.top, drawn.width, drawn.height),
    )) {
      return null;
    }
    return drawnToImage(
      drawn,
      _box,
      widget.imageWidth,
      widget.imageHeight,
    );
  }

  void _beginCrop() {
    setState(() {
      _cropping = true;
      _start = null;
      _current = null;
    });
  }

  void _cancelCrop() {
    setState(() {
      _cropping = false;
      _start = null;
      _current = null;
    });
  }

  void _clearCrop() {
    setState(() {
      _start = null;
      _current = null;
    });
  }

  void _confirmCrop() {
    final region = _region;
    if (region == null) return;
    Navigator.of(context).pop<ViewerResult>(
      ViewerResult(region: region, crop: Uint8List(0)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final region = _region;
    return Scaffold(
      backgroundColor: const Color(0xFF11111B),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _header(region),
          Expanded(child: _picture()),
          if (_cropping) _cropBar(region),
        ],
      ),
    );
  }

  Widget _header(math.Rectangle<int>? region) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
      color: const Color(0xFF1E1E2E),
      child: Row(
        children: [
          Icon(
            _cropping
                ? Icons.crop
                : (widget.willSend ? Icons.send : Icons.text_fields),
            size: 14,
            color: _cropping
                ? const Color(0xFF89B4FA)
                : (widget.willSend
                    ? const Color(0xFFA6E3A1)
                    : const Color(0xFFF9E2AF)),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _cropping
                  ? (region == null
                      ? 'Drag over the part of the picture you want to keep'
                      : 'Keep ${region.width} × ${region.height} px')
                  : (widget.willSend
                      ? 'This image will be sent to the model'
                      : 'This image will NOT be sent — only the OCR text goes'),
              style: TextStyle(
                color: _cropping
                    ? const Color(0xFFCDD6F4)
                    : (widget.willSend
                        ? const Color(0xFFA6E3A1)
                        : const Color(0xFFF9E2AF)),
                fontSize: 12,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
          const Text(
            'Double-click or Crop to narrow it · Esc closes',
            style: TextStyle(color: Color(0xFF6C7086), fontSize: 10),
          ),
          const SizedBox(width: 8),
          IconButton(
            tooltip: 'Close (Esc)',
            iconSize: 18,
            visualDensity: VisualDensity.compact,
            onPressed: () => Navigator.of(context).pop<ViewerResult>(null),
            icon: const Icon(Icons.close, color: Color(0xFFCDD6F4)),
          ),
        ],
      ),
    );
  }

  Widget _picture() {
    // The picture gets everything the window has. It must be inside a
    // LayoutBuilder: `InteractiveViewer` hands its child unbounded space, so
    // `BoxFit.contain` had nothing to fit to and the image was laid out at its
    // natural size and clipped — the viewer showed the top-left corner.
    return LayoutBuilder(
      builder: (context, viewport) {
        if (_cropping) {
          // No zoom while cropping: a drag must map to one picture pixel
          // range, and a scaled surface would make "where I dragged" ambiguous.
          return _cropSurface(viewport);
        }
        return InteractiveViewer(
          maxScale: 8,
          minScale: 0.2,
          child: SizedBox(
            width: viewport.maxWidth,
            height: viewport.maxHeight,
            child: GestureDetector(
              // A double-click is the natural way to start cropping a picture
              // the user is already looking at.
              onDoubleTap: _beginCrop,
              child: Image.memory(widget.image, fit: BoxFit.contain),
            ),
          ),
        );
      },
    );
  }

  Widget _cropSurface(BoxConstraints viewport) {
    final box = fitImageBox(
      Size(viewport.maxWidth, viewport.maxHeight),
      widget.imageWidth,
      widget.imageHeight,
    );
    if (box == Size.zero) return const SizedBox.shrink();
    _box = box;
    return Center(
      child: SizedBox(
        width: box.width,
        height: box.height,
        child: MouseRegion(
          cursor: SystemMouseCursors.precise,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanStart: (d) => setState(() {
              _start = d.localPosition;
              _current = d.localPosition;
            }),
            onPanUpdate: (d) => setState(() {
              _current = Offset(
                d.localPosition.dx.clamp(0, box.width),
                d.localPosition.dy.clamp(0, box.height),
              );
            }),
            onPanEnd: (_) => setState(() {}),
            child: Stack(
              fit: StackFit.expand,
              children: [
                Image.memory(widget.image, fit: BoxFit.fill),
                CustomPaint(painter: _CropPainter(_dragRect)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _cropBar(math.Rectangle<int>? region) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 8, 10, 8),
      color: const Color(0xFF1E1E2E),
      child: Row(
        children: [
          Expanded(
            child: Text(
              region == null
                  ? 'Drag over the part to keep. The rest is dropped, and the '
                      'text is read again from the crop.'
                  : 'The picture becomes this crop and the source text is '
                      'replaced with what can be read from it.',
              style: const TextStyle(color: Color(0xFF6C7086), fontSize: 10),
            ),
          ),
          TextButton(
            onPressed: _cancelCrop,
            child: const Text('Cancel'),
          ),
          if (region != null) ...[
            const SizedBox(width: 4),
            TextButton(
              onPressed: _clearCrop,
              child: const Text('Redraw'),
            ),
          ],
          const SizedBox(width: 8),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFF89B4FA),
              foregroundColor: const Color(0xFF1E1E2E),
            ),
            onPressed: region == null ? null : _confirmCrop,
            icon: const Icon(Icons.check, size: 14),
            label: const Text('Crop and read'),
          ),
        ],
      ),
    );
  }
}

/// Dims everything outside the crop, and outlines it.
class _CropPainter extends CustomPainter {
  final Rect? selection;
  _CropPainter(this.selection);

  @override
  void paint(Canvas canvas, Size size) {
    final dim = Paint()..color = const Color(0x99000000);
    final full = Offset.zero & size;
    final sel = selection;
    if (sel == null) {
      canvas.drawRect(full, dim);
      return;
    }
    final path = Path()
      ..addRect(full)
      ..addRect(sel)
      ..fillType = PathFillType.evenOdd;
    canvas.drawPath(path, dim);
    canvas.drawRect(
      sel,
      Paint()
        ..color = const Color(0xFF89B4FA)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  @override
  bool shouldRepaint(_CropPainter old) => old.selection != selection;
}

/// The picture's real size, read from the PNG header without decoding it.
///
/// Decoding a multi-megapixel PNG on the UI thread to ask its size would block
/// the panel; `ImageDescriptor` parses only the header.
Future<({int width, int height})?> readPngSize(Uint8List bytes) async {
  try {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        return (width: descriptor.width, height: descriptor.height);
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  } catch (e) {
    debugPrint('[Viewer] could not read the picture size: $e');
    return null;
  }
}
