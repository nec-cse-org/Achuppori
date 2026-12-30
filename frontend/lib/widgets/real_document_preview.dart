import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../config/theme.dart';
import '../models/document.dart';
import '../services/page_images.dart';
import 'preview_page_label.dart';
import 'print_choices.dart' show cmyInks;

/// Width divided by height of an upright sheet.
double paperAspect(String size) => switch (size) {
  'Letter' => 8.5 / 11,
  'Legal' => 8.5 / 14,
  _ => 210 / 297,
};

/// The document as it will come out of the printer: on the chosen paper, turned
/// to the chosen orientation, in the chosen ink, one sheet deep per copy.
class RealDocumentPreview extends StatefulWidget {
  final UploadedDocument document;
  final List<int>? selectedPages;
  final bool isLandscape;
  final bool isThumbnail;
  final bool isColor;
  final int copies;
  final String paperSize;
  final bool zoomable;

  const RealDocumentPreview({
    super.key,
    required this.document,
    required this.isColor,
    this.selectedPages,
    this.isLandscape = false,
    this.isThumbnail = false,
    this.copies = 1,
    this.paperSize = 'A4',
    this.zoomable = false,
  });

  /// The preview for [config], limited to the pages it prints.
  RealDocumentPreview.of(
    DocumentPrintConfig config, {
    Key? key,
    bool isThumbnail = false,
    bool zoomable = false,
  }) : this(
         key: key,
         document: config.document,
         selectedPages: config.previewPages,
         isLandscape: config.orientation == 'landscape',
         isColor: config.isColor,
         copies: config.copies,
         paperSize: config.paperSize,
         isThumbnail: isThumbnail,
         zoomable: zoomable,
       );

  @override
  State<RealDocumentPreview> createState() => _RealDocumentPreviewState();
}

class _RealDocumentPreviewState extends State<RealDocumentPreview> {
  int _index = 0;
  final _zoom = TransformationController();

  @override
  void dispose() {
    _zoom.dispose();
    super.dispose();
  }

  List<int> get _pages =>
      widget.selectedPages ??
      List.generate(math.max(1, widget.document.pages), (i) => i + 1);

  @override
  void didUpdateWidget(RealDocumentPreview old) {
    super.didUpdateWidget(old);
    if (old.document.id != widget.document.id) {
      _index = 0;
      return;
    }
    // Stay on the page being looked at when the selection around it changes.
    final previous =
        old.selectedPages ??
        List.generate(math.max(1, old.document.pages), (i) => i + 1);
    if (_index < previous.length) {
      _index = math.max(0, _pages.indexOf(previous[_index]));
    }
  }

  void _turn(int delta) {
    final next = (_index + delta).clamp(0, _pages.length - 1);
    if (next == _index) return;
    _zoom.value = Matrix4.identity();
    setState(() => _index = next);
  }

  @override
  Widget build(BuildContext context) {
    final pages = _pages;
    if (pages.isEmpty) return const Center(child: Text('No pages selected'));
    _index = _index.clamp(0, pages.length - 1);
    Widget sheet = PrintedSheet(
      document: widget.document,
      page: pages[_index],
      isColor: widget.isColor,
      isLandscape: widget.isLandscape,
      copies: widget.copies,
      paperSize: widget.paperSize,
      detail: widget.isThumbnail ? PageDetail.thumbnail : PageDetail.full,
    );
    if (widget.zoomable) {
      sheet = InteractiveViewer(
        transformationController: _zoom,
        maxScale: 5,
        child: sheet,
      );
    }
    if (widget.isThumbnail || pages.length == 1) return sheet;
    return Column(
      children: [
        Expanded(
          child: ValueListenableBuilder(
            valueListenable: _zoom,
            // A drag across an enlarged page moves the page instead.
            builder: (_, transform, child) => GestureDetector(
              behavior: HitTestBehavior.opaque,
              onHorizontalDragEnd: transform.getMaxScaleOnAxis() > 1.01
                  ? null
                  : (details) {
                      final speed = details.primaryVelocity ?? 0;
                      if (speed.abs() > 120) _turn(speed < 0 ? 1 : -1);
                    },
              child: child,
            ),
            child: sheet,
          ),
        ),
        const SizedBox(height: 8),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            IconButton(
              tooltip: 'Previous page',
              color: AppTheme.primary,
              icon: const Icon(Icons.chevron_left_rounded),
              onPressed: _index > 0 ? () => _turn(-1) : null,
            ),
            Flexible(
              child: Text(
                previewPageLabel(pages[_index], _index + 1, pages.length),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: AppTheme.textSecondary,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ),
            IconButton(
              tooltip: 'Next page',
              color: AppTheme.primary,
              icon: const Icon(Icons.chevron_right_rounded),
              onPressed: _index < pages.length - 1 ? () => _turn(1) : null,
            ),
          ],
        ),
      ],
    );
  }
}

/// One printed page, with further copies lying beneath it.
class PrintedSheet extends StatefulWidget {
  const PrintedSheet({
    super.key,
    required this.document,
    required this.page,
    required this.isColor,
    required this.detail,
    this.isLandscape = false,
    this.copies = 1,
    this.paperSize = 'A4',
  });

  final UploadedDocument document;
  final int page;
  final bool isColor;
  final PageDetail detail;
  final bool isLandscape;
  final int copies;
  final String paperSize;

  @override
  State<PrintedSheet> createState() => _PrintedSheetState();
}

class _PrintedSheetState extends State<PrintedSheet> {
  static const _deepest = 4;

  Uint8List? _image;
  bool _loading = false;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(PrintedSheet old) {
    super.didUpdateWidget(old);
    if (old.document.id != widget.document.id) _image = null;
    if (old.document.id != widget.document.id || old.page != widget.page) {
      _load();
    }
  }

  Future<void> _load() async {
    final request = ++_request;
    final ready = PageImages.cached(
      widget.document,
      widget.page,
      widget.detail,
    );
    if (ready != null) {
      _image = ready;
      _loading = false;
      return;
    }
    // The previous page stays in view until its replacement is ready.
    _loading = true;
    final image = await PageImages.load(
      widget.document,
      widget.page,
      widget.detail,
      stillNeeded: () => mounted && request == _request,
    );
    if (!mounted || request != _request) return;
    setState(() {
      _image = image;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    final thumbnail = widget.detail == PageDetail.thumbnail;
    return LayoutBuilder(
      builder: (context, constraints) {
        final step = thumbnail ? 3.0 : 7.0;
        final room = step * _deepest;
        final free = Size(
          math.max(1, constraints.maxWidth - room),
          math.max(1, constraints.maxHeight - room),
        );
        final upright = paperAspect(widget.paperSize);
        final aspect = widget.isLandscape ? 1 / upright : upright;
        final width = math.min(free.width, free.height * aspect);
        return Center(
          child: Semantics(
            image: true,
            label: 'Page ${widget.page} of ${widget.document.filename}',
            child: TweenAnimationBuilder<double>(
              tween: Tween(
                end: math.min(widget.copies - 1, _deepest).toDouble(),
              ),
              duration: still
                  ? Duration.zero
                  : const Duration(milliseconds: 360),
              curve: Curves.easeOutCubic,
              builder: (context, depth, sheet) => CustomPaint(
                painter: _StackPainter(depth: depth, step: step),
                child: sheet,
              ),
              child: Padding(
                padding: EdgeInsets.only(right: room, bottom: room),
                child: AnimatedContainer(
                  duration: still
                      ? Duration.zero
                      : const Duration(milliseconds: 380),
                  curve: Curves.easeOutCubic,
                  width: width,
                  height: width / aspect,
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(thumbnail ? 3 : 4),
                    border: Border.all(
                      color: const Color(0xFFD3DCEB),
                      width: thumbnail ? 0.75 : 1,
                    ),
                    boxShadow: thumbnail
                        ? null
                        : [
                            BoxShadow(
                              color: AppTheme.adminSidebar.withValues(
                                alpha: 0.10,
                              ),
                              blurRadius: 18,
                              offset: const Offset(0, 6),
                            ),
                          ],
                  ),
                  child: _face(thumbnail),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _face(bool thumbnail) {
    final image = _image;
    if (image != null) {
      return AnimatedOpacity(
        opacity: _loading ? 0.45 : 1,
        duration: const Duration(milliseconds: 120),
        child: InkReveal(
          isColor: widget.isColor,
          child: _PlacedPage(
            image: MemoryImage(image),
            isLandscape: widget.isLandscape,
          ),
        ),
      );
    }
    if (_loading) return const _BlankLines();
    if (!thumbnail) {
      return Center(
        child: IconButton(
          tooltip: 'Retry preview',
          icon: const Icon(Icons.refresh_rounded, color: AppTheme.primary),
          onPressed: () => setState(_load),
        ),
      );
    }
    return Icon(
      widget.document.isPdf ? Icons.description_outlined : Icons.image_outlined,
      size: 20,
      color: AppTheme.textMuted,
    );
  }
}

/// Turns a page clockwise when it does not match the sheet, then fits and centres
/// it. The server lays pages out for the printer by the same rule.
class _PlacedPage extends StatefulWidget {
  const _PlacedPage({required this.image, required this.isLandscape});

  final ImageProvider image;
  final bool isLandscape;

  @override
  State<_PlacedPage> createState() => _PlacedPageState();
}

class _PlacedPageState extends State<_PlacedPage> {
  ImageStream? _stream;
  late final ImageStreamListener _listener = ImageStreamListener((info, _) {
    final size = Size(
      info.image.width.toDouble(),
      info.image.height.toDouble(),
    );
    info.dispose();
    if (mounted && size != _size) setState(() => _size = size);
  }, onError: (_, _) {});
  Size? _size;

  void _listen() {
    final stream = widget.image.resolve(createLocalImageConfiguration(context));
    if (stream.key == _stream?.key) return;
    _stream?.removeListener(_listener);
    _stream = stream..addListener(_listener);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _listen();
  }

  @override
  void didUpdateWidget(_PlacedPage old) {
    super.didUpdateWidget(old);
    if (old.image != widget.image) _listen();
  }

  @override
  void dispose() {
    _stream?.removeListener(_listener);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = _size;
    if (size == null) return const _BlankLines();
    final turned =
        size.width != size.height &&
        (size.width > size.height) != widget.isLandscape;
    return RotatedBox(
      quarterTurns: turned ? 1 : 0,
      child: Image(
        image: widget.image,
        fit: BoxFit.contain,
        width: double.infinity,
        height: double.infinity,
        gaplessPlayback: true,
        filterQuality: FilterQuality.medium,
        excludeFromSemantics: true,
        errorBuilder: (_, _, _) => const _BlankLines(),
      ),
    );
  }
}

/// Re-inks [child] from top to bottom when the colour mode changes.
class InkReveal extends StatefulWidget {
  const InkReveal({super.key, required this.isColor, required this.child});

  final bool isColor;
  final Widget child;

  @override
  State<InkReveal> createState() => _InkRevealState();
}

class _InkRevealState extends State<InkReveal>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pass = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 850),
    value: 1,
  );

  static const _grey = ColorFilter.matrix([
    0.2126, 0.7152, 0.0722, 0, 0, //
    0.2126, 0.7152, 0.0722, 0, 0, //
    0.2126, 0.7152, 0.0722, 0, 0, //
    0, 0, 0, 1, 0,
  ]);

  @override
  void didUpdateWidget(InkReveal old) {
    super.didUpdateWidget(old);
    if (old.isColor == widget.isColor) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _pass.value = 1;
    } else {
      // Changing back mid-pass continues from the same line on the sheet.
      _pass.forward(from: _pass.isAnimating ? 1 - _pass.value : 0);
    }
  }

  @override
  void dispose() {
    _pass.dispose();
    super.dispose();
  }

  Widget _inked(bool color) => color
      ? widget.child
      : ColorFiltered(colorFilter: _grey, child: widget.child);

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _pass,
    builder: (context, _) {
      if (!_pass.isAnimating) {
        return SizedBox.expand(child: _inked(widget.isColor));
      }
      final line = Curves.easeInOutCubic.transform(_pass.value);
      return Stack(
        fit: StackFit.expand,
        children: [
          _inked(!widget.isColor),
          ClipRect(clipper: _Above(line), child: _inked(widget.isColor)),
          CustomPaint(
            painter: _PrintHeadPainter(line: line, color: widget.isColor),
          ),
        ],
      );
    },
  );
}

class _Above extends CustomClipper<Rect> {
  const _Above(this.line);
  final double line;

  @override
  Rect getClip(Size size) =>
      Rect.fromLTWH(0, 0, size.width, size.height * line);

  @override
  bool shouldReclip(_Above old) => old.line != line;
}

class _PrintHeadPainter extends CustomPainter {
  const _PrintHeadPainter({required this.line, required this.color});

  final double line;
  final bool color;

  @override
  void paint(Canvas canvas, Size size) {
    final y = size.height * line;
    final trail = math.min(26.0, size.height * 0.16);
    final inks = color
        ? cmyInks
        : const [Color(0xFF9AA5B5), Color(0xFF3B475A), Color(0xFF9AA5B5)];
    final wash = Rect.fromLTWH(0, y - trail, size.width, trail);
    canvas.saveLayer(wash, Paint());
    canvas.drawRect(
      wash,
      Paint()..shader = LinearGradient(colors: inks).createShader(wash),
    );
    canvas.drawRect(
      wash,
      Paint()
        ..blendMode = BlendMode.dstIn
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0x00000000), Color(0x66000000)],
        ).createShader(wash),
    );
    canvas.restore();
    final head = Rect.fromLTWH(0, y - 1, size.width, 2);
    canvas.drawRect(
      head,
      Paint()..shader = LinearGradient(colors: inks).createShader(head),
    );
  }

  @override
  bool shouldRepaint(_PrintHeadPainter old) => old.line != line;
}

/// The other copies, each sliding in under the last.
class _StackPainter extends CustomPainter {
  const _StackPainter({required this.depth, required this.step});

  final double depth;
  final double step;

  @override
  void paint(Canvas canvas, Size size) {
    const deepest = _PrintedSheetState._deepest;
    final room = step * deepest;
    final face = Size(size.width - room, size.height - room);
    final radius = Radius.circular(step < 4 ? 3 : 4);
    for (var i = depth.ceil(); i >= 1; i--) {
      final arrived = (depth - (i - 1)).clamp(0.0, 1.0);
      final shift = step * (i - 1 + arrived);
      final sheet = RRect.fromRectAndRadius(
        Offset(shift, shift + (1 - arrived) * step * 2) & face,
        radius,
      );
      canvas.drawRRect(
        sheet,
        Paint()
          ..color = Color.lerp(
            const Color(0xFFFFFFFF),
            const Color(0xFFD6E2F7),
            i / deepest,
          )!.withValues(alpha: arrived),
      );
      canvas.drawRRect(
        sheet,
        Paint()
          ..color = const Color(0xFF94A9CE).withValues(alpha: arrived)
          ..style = PaintingStyle.stroke
          ..strokeWidth = step < 4 ? 0.75 : 1,
      );
    }
  }

  @override
  bool shouldRepaint(_StackPainter old) =>
      old.depth != depth || old.step != step;
}

/// Stands in for text while a page is drawn.
class _BlankLines extends StatelessWidget {
  const _BlankLines();

  @override
  Widget build(BuildContext context) =>
      const SizedBox.expand(child: CustomPaint(painter: _BlankLinesPainter()));
}

class _BlankLinesPainter extends CustomPainter {
  const _BlankLinesPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final margin = size.width * 0.13;
    final gap = size.shortestSide * 0.1;
    final paint = Paint()
      ..color = const Color(0xFFE7EDF7)
      ..strokeCap = StrokeCap.round
      ..strokeWidth = size.shortestSide * 0.03;
    var row = 0;
    for (var y = margin; y < size.height - margin; y += gap, row++) {
      final width = (size.width - margin * 2) * (row % 4 == 3 ? 0.55 : 1);
      canvas.drawLine(Offset(margin, y), Offset(margin + width, y), paint);
    }
  }

  @override
  bool shouldRepaint(_BlankLinesPainter old) => false;
}
