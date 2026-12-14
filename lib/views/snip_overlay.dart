import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:type_the_clipboard/core/snip_geometry.dart';

/// What the picker returns.
///
/// A result is always produced: "use the whole window" is the default, and a
/// crop is a correction to it. That is why there is no `null` meaning
/// "cancelled drag" — cancelling is the dialog's Cancel button, so a stray
/// click on the picture cannot throw away a read that already happened.
class SnipChoice {
  /// Region inside the picture, in image pixels. `null` means the whole window.
  final math.Rectangle<int>? region;

  /// Whether text elsewhere in the window should be read as well.
  final bool keepRest;

  const SnipChoice({this.region, this.keepRest = false});
}

/// Shows the captured window and lets the user focus the read on part of it.
///
/// The text of the whole window has **already** been read when this opens, and
/// that text is what the user gets if they press "Use the whole window" without
/// dragging. A drag replaces it.
///
/// Three buttons, no more: Cancel, Use the whole window, Use this area. There
/// was a "Tighten" button that guessed which pixels were content and a "Also
/// read the rest" checkbox that re-read the margins; both answered questions the
/// user had not asked, and both are gone. The picture is there to be aimed at.
class SnipPicker extends StatefulWidget {
  final Uint8List image;

  /// The picture's size in its own pixels, for mapping the drag back.
  final int imageWidth;
  final int imageHeight;

  /// Title shown above the picture; usually the target window's title.
  final String? title;

  /// Text already read from the whole picture. Shown as a count, so the user
  /// knows what "Use the whole window" will give them.
  final String recognizedText;

  const SnipPicker({
    super.key,
    required this.image,
    required this.imageWidth,
    required this.imageHeight,
    required this.recognizedText,
    this.title,
  });

  @override
  State<SnipPicker> createState() => _SnipPickerState();
}

class _SnipPickerState extends State<SnipPicker> {
  /// Drag in the picture's own logical coordinates (0..width, 0..height of the
  /// drawn box), converted to image pixels on completion.
  Offset? _start;
  Offset? _current;

  late final FocusNode _focus;

  @override
  void initState() {
    super.initState();
    _focus = FocusNode()..requestFocus();
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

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

  /// The crop to use, or `null` for the whole window.
  ///
  /// [box] is the box the picture was **actually laid out in**, never an
  /// assumed one: a `Dialog` clamps a child that does not fit, and mapping
  /// against the unclamped size is what sent every selection to the right of
  /// where it was drawn.
  math.Rectangle<int>? _region(Size box) {
    final drawn = _dragRect;
    if (drawn == null) return null;
    if (!isUsableRegion(
      math.Rectangle<num>(drawn.left, drawn.top, drawn.width, drawn.height),
    )) {
      // A click or a stray drag is not a crop.
      return null;
    }
    return drawnToImage(drawn, box, widget.imageWidth, widget.imageHeight);
  }

  void _finish(Size box) {
    Navigator.of(context).pop<SnipChoice?>(
      SnipChoice(region: _region(box), keepRest: false),
    );
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.sizeOf(context);
    return Dialog(
      backgroundColor: const Color(0xFF1E1E2E),
      insetPadding: const EdgeInsets.all(16),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: media.width - 48),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Focus(
            focusNode: _focus,
            autofocus: true,
            onKeyEvent: (node, event) {
              if (event is KeyDownEvent &&
                  event.logicalKey == LogicalKeyboardKey.escape) {
                Navigator.of(context).pop<SnipChoice?>(null);
                return KeyEventResult.handled;
              }
              return KeyEventResult.ignored;
            },
            child: LayoutBuilder(
              builder: (context, constraints) {
                final readCount = widget.recognizedText.trim().length;

                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.crop,
                            size: 15, color: Color(0xFFA6E3A1)),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            widget.title == null || widget.title!.isEmpty
                                ? 'The window has been read'
                                : '“${widget.title}” has been read',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Color(0xFFCDD6F4),
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      readCount == 0
                          ? 'No text was found in the whole window. Drag over '
                              'a smaller area — that often reads better.'
                          : '$readCount characters read from the whole window.',
                      style: const TextStyle(
                        color: Color(0xFF6C7086),
                        fontSize: 10,
                      ),
                    ),
                    const SizedBox(height: 8),
                    _buildPicture(constraints),
                    const SizedBox(height: 8),
                    _buildFooter(constraints),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  /// The picture, laid out at its own shape in whatever room is left.
  ///
  /// `BoxFit.fill` inside a box whose size is known here means every drawn
  /// pixel maps to exactly one image pixel through [drawnToImage]; there is no
  /// letterboxing to account for and no stretched picture to misread.
  Widget _buildPicture(BoxConstraints constraints) {
    return Flexible(
      child: LayoutBuilder(
        builder: (context, inner) {
          final box = fitImageBox(
            Size(inner.maxWidth, inner.maxHeight),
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
                  // A drag that ended is kept, not sent: the user reads the
                  // hint and then presses the button.
                  onPanEnd: (_) => setState(() {}),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      // `RawImage` with the size given explicitly, rather than
                      // `Image.memory` with `BoxFit.fill`.
                      //
                      // `Image` lays itself out from the decoded picture and
                      // applies its own `scale` and device-pixel-ratio rules;
                      // inside a stretched `Stack` that produced a picture
                      // that stopped partway down its box with empty space
                      // below it — the "bottom of the window is missing" seen
                      // in the picker, which no size assertion caught because
                      // the *box* was correct. `RawImage` paints the decoded
                      // frame into exactly the rectangle it is given.
                      _SizedRawImage(bytes: widget.image),
                      CustomPaint(painter: _DimPainter(_dragRect)),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// The size the picture was last laid out at, for the buttons.
  ///
  /// Kept so the footer can describe the selection without rebuilding the
  /// picture: the buttons live outside the picture's `LayoutBuilder`.
  Size _box = Size.zero;

  Widget _buildFooter(BoxConstraints constraints) {
    final region = _region(_box);
    return Row(
      children: [
        Expanded(
          child: Text(
            region == null
                ? 'Drag over the part you want, or use the whole window.'
                : 'This area: ${region.width} × ${region.height} px',
            style: const TextStyle(color: Color(0xFF6C7086), fontSize: 10),
          ),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop<SnipChoice?>(null),
          child: const Text('Cancel'),
        ),
        const SizedBox(width: 6),
        FilledButton.icon(
          style: FilledButton.styleFrom(
            backgroundColor: const Color(0xFF89B4FA),
            foregroundColor: const Color(0xFF1E1E2E),
          ),
          onPressed: () => _finish(_box),
          icon: const Icon(Icons.text_fields, size: 14),
          label: Text(
            region == null ? 'Use the whole window' : 'Use this area',
          ),
        ),
      ],
    );
  }
}

/// Decoded pictures, shared by the snip service and the picker.
///
/// The picker needs a `ui.Image` to paint, not PNG bytes: `Image.memory`
/// sizes itself from the decoded picture instead of its parent's box, which is
/// how a picture came to stop partway down the dialog. Decoding happens once,
/// before the dialog opens, so the picker paints immediately.
class SnipPictureCache {
  static final Map<int, ui.Image> _decoded = <int, ui.Image>{};

  /// The decoded picture for [bytes], or `null` while it is still being read.
  static ui.Image? imageFor(Uint8List bytes) =>
      _decoded[identityHashCode(bytes)];

  /// Decodes [bytes] so [imageFor] can return it. Safe to call repeatedly.
  static Future<void> prepare(Uint8List bytes) async {
    final key = identityHashCode(bytes);
    if (_decoded.containsKey(key)) return;
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    _decoded[key] = frame.image;
    // Only a few pictures are alive at once: the current one and the one just
    // replaced. The rest would be leaked multi-megapixel textures.
    if (_decoded.length > 4) {
      final stale = _decoded.keys.where((k) => k != key).toList();
      for (final k in stale.take(_decoded.length - 4)) {
        _decoded.remove(k)?.dispose();
      }
    }
  }
}

/// Draws [bytes] filling whatever rectangle it is given.
class _SizedRawImage extends StatelessWidget {
  final Uint8List bytes;

  const _SizedRawImage({required this.bytes});

  @override
  Widget build(BuildContext context) {
    final image = SnipPictureCache.imageFor(bytes);
    if (image == null) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    return LayoutBuilder(
      builder: (context, constraints) => RawImage(
        image: image,
        fit: BoxFit.fill,
        width: constraints.maxWidth,
        height: constraints.maxHeight,
      ),
    );
  }
}

/// Dims everything outside the drag, and outlines it.
class _DimPainter extends CustomPainter {
  final Rect? selection;
  _DimPainter(this.selection);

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
  bool shouldRepaint(_DimPainter old) => old.selection != selection;
}
