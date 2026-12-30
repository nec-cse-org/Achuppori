import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../config/theme.dart';
import 'pressable.dart';

const cmyInks = [Color(0xFF1CC5F2), Color(0xFFF0329B), Color(0xFFFFD21F)];

Duration _motion(BuildContext context, int milliseconds) =>
    MediaQuery.disableAnimationsOf(context)
    ? Duration.zero
    : Duration(milliseconds: milliseconds);

String _rupees(double value) => value == value.roundToDouble()
    ? '\u20b9${value.toInt()}'
    : '\u20b9${value.toStringAsFixed(2)}';

/// One option of a print setting.
class ChoiceTile extends StatefulWidget {
  const ChoiceTile({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.caption,
    this.mark,
  });

  final String label;
  final bool selected;
  final VoidCallback? onTap;
  final String? caption;

  /// Drawing for this option. Receives 0 to 1 as the option becomes selected.
  final Widget Function(double selection)? mark;

  @override
  State<ChoiceTile> createState() => _ChoiceTileState();
}

class _ChoiceTileState extends State<ChoiceTile> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => _tile(
      context,
      // Small phones: every option shrinks alike instead of only the longest.
      narrow: constraints.maxWidth < (widget.mark == null ? 70 : 132),
    ),
  );

  Widget _tile(BuildContext context, {required bool narrow}) {
    final selected = widget.selected;
    final mark = widget.mark;
    final caption = widget.caption;
    final text = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: mark == null
          ? CrossAxisAlignment.center
          : CrossAxisAlignment.start,
      children: [
        FittedBox(
          fit: BoxFit.scaleDown,
          child: AnimatedDefaultTextStyle(
            duration: _motion(context, 180),
            style: TextStyle(
              fontFamily: AppTheme.userFont,
              fontSize: narrow ? 12 : 14,
              height: 1.4,
              letterSpacing: 0.25,
              fontWeight: FontWeight.w600,
              color: selected ? AppTheme.primaryDark : AppTheme.textPrimary,
            ),
            child: Text(widget.label, maxLines: 1),
          ),
        ),
        if (caption != null)
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              caption,
              maxLines: 1,
              style: TextStyle(
                fontSize: narrow ? 11 : 12,
                height: 1.4,
                color: AppTheme.textSecondary,
              ),
            ),
          ),
      ],
    );
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Listener(
        onPointerDown: (_) => setState(() => _pressed = true),
        onPointerUp: (_) => setState(() => _pressed = false),
        onPointerCancel: (_) => setState(() => _pressed = false),
        child: AnimatedScale(
          scale: _pressed && widget.onTap != null ? 0.98 : 1,
          duration: _motion(context, 110),
          curve: Curves.easeOutCubic,
          child: Pressable(
            label: caption == null ? widget.label : '${widget.label}, $caption',
            selected: selected,
            radius: 14,
            onTap: widget.onTap,
            child: AnimatedContainer(
              duration: _motion(context, 180),
              curve: Curves.easeOutCubic,
              constraints: BoxConstraints(minHeight: mark == null ? 48 : 60),
              padding: EdgeInsets.symmetric(
                horizontal: (mark == null ? 8 : 14) - (narrow ? 4 : 0),
                vertical: 10,
              ),
              decoration: BoxDecoration(
                color: selected
                    ? AppTheme.primarySurface
                    : AppTheme.surfaceWhite,
                borderRadius: BorderRadius.circular(14),
              ),
              foregroundDecoration: BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: selected
                      ? AppTheme.primary
                      : _hovered
                      ? AppTheme.primaryBorder
                      : AppTheme.border,
                  width: selected ? 1.75 : 1,
                ),
              ),
              child: mark == null
                  ? Center(widthFactor: 1, heightFactor: 1, child: text)
                  : Row(
                      children: [
                        Expanded(child: text),
                        SizedBox(width: narrow ? 4 : 8),
                        TweenAnimationBuilder<double>(
                          tween: Tween(end: selected ? 1 : 0),
                          duration: _motion(context, 420),
                          curve: Curves.easeOutCubic,
                          builder: (_, value, _) => mark(value),
                        ),
                      ],
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A named setting with its options side by side.
class ChoiceGroup extends StatelessWidget {
  const ChoiceGroup({super.key, required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SettingTitle(title),
      const SizedBox(height: 10),
      Row(
        children: [
          for (final (index, child) in children.indexed) ...[
            if (index > 0) const SizedBox(width: 10),
            Expanded(child: child),
          ],
        ],
      ),
    ],
  );
}

class SettingTitle extends StatelessWidget {
  const SettingTitle(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text,
    style: const TextStyle(
      fontSize: 16,
      fontWeight: FontWeight.w600,
      color: AppTheme.textPrimary,
    ),
  );
}

class ColorChoice extends StatelessWidget {
  const ColorChoice({
    super.key,
    required this.isColor,
    required this.onChanged,
    this.monoRate,
    this.colorRate,
  });

  final bool isColor;
  final ValueChanged<bool> onChanged;
  final double? monoRate;
  final double? colorRate;

  @override
  Widget build(BuildContext context) => ChoiceGroup(
    title: 'Color mode',
    children: [
      for (final color in [false, true])
        ChoiceTile(
          label: color ? 'Color' : 'B&W',
          // Holds the line while prices load, so the tile keeps its height.
          caption: switch (color ? colorRate : monoRate) {
            null => ' ',
            final rate => '${_rupees(rate)} / page',
          },
          selected: isColor == color,
          onTap: () => onChanged(color),
          mark: (t) => CustomPaint(
            size: const Size(36, 34),
            painter: _InkPainter(color: color, spread: t),
          ),
        ),
    ],
  );
}

class SidesChoice extends StatelessWidget {
  const SidesChoice({super.key, required this.sides, required this.onChanged});

  final String sides;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) => ChoiceGroup(
    title: 'Print sides',
    children: [
      ChoiceTile(
        label: '1-Sided',
        selected: sides == 'one-sided',
        onTap: () => onChanged('one-sided'),
        mark: (t) => _sheetMark(t),
      ),
      ChoiceTile(
        label: '2-Sided',
        selected: sides != 'one-sided',
        onTap: () => onChanged('two-sided-long-edge'),
        mark: (t) => _sheetMark(t, twoSided: true),
      ),
    ],
  );
}

class OrientationChoice extends StatelessWidget {
  const OrientationChoice({
    super.key,
    required this.orientation,
    required this.onChanged,
  });

  final String orientation;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) => ChoiceGroup(
    title: 'Orientation',
    children: [
      ChoiceTile(
        label: 'Portrait',
        selected: orientation == 'portrait',
        onTap: () => onChanged('portrait'),
        mark: (t) => _sheetMark(t),
      ),
      ChoiceTile(
        label: 'Landscape',
        selected: orientation == 'landscape',
        onTap: () => onChanged('landscape'),
        mark: (t) => _sheetMark(t, landscape: true),
      ),
    ],
  );
}

class PaperChoice extends StatelessWidget {
  const PaperChoice({super.key, required this.paper, required this.onChanged});

  final String paper;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) => ChoiceGroup(
    title: 'Paper size',
    children: [
      for (final size in const ['A4', 'Letter', 'Legal'])
        ChoiceTile(
          label: size,
          selected: paper == size,
          onTap: () => onChanged(size),
        ),
    ],
  );
}

class CopiesStepper extends StatefulWidget {
  const CopiesStepper({
    super.key,
    required this.value,
    required this.onChanged,
    this.of,
    this.compact = false,
  });

  static const max = 100;

  final int value;
  final ValueChanged<int> onChanged;

  /// File name, when several steppers share a screen.
  final String? of;
  final bool compact;

  @override
  State<CopiesStepper> createState() => _CopiesStepperState();
}

class _CopiesStepperState extends State<CopiesStepper> {
  bool _rising = true;

  /// Runs ahead of [CopiesStepper.value] when taps outpace the screen.
  late int _value = widget.value;

  @override
  void didUpdateWidget(CopiesStepper old) {
    super.didUpdateWidget(old);
    _value = widget.value;
  }

  void _step(int delta) {
    final next = (_value + delta).clamp(1, CopiesStepper.max);
    if (next == _value) return;
    setState(() {
      _rising = delta > 0;
      _value = next;
    });
    widget.onChanged(next);
  }

  @override
  Widget build(BuildContext context) {
    final side = widget.compact ? 36.0 : 44.0;
    final value = _value;
    final suffix = widget.of == null ? '' : ' of ${widget.of}';
    Widget button(IconData icon, String label, int delta, bool enabled) {
      final filled = delta > 0;
      return Pressable(
        label: '$label$suffix',
        radius: 11,
        minSize: widget.compact ? 40 : 48,
        onTap: enabled ? () => _step(delta) : null,
        child: AnimatedContainer(
          duration: _motion(context, 160),
          width: side,
          height: side,
          decoration: BoxDecoration(
            color: !enabled
                ? AppTheme.surfaceSubtle
                : filled
                ? AppTheme.primary
                : AppTheme.primarySurface,
            borderRadius: BorderRadius.circular(11),
          ),
          child: Icon(
            icon,
            size: 20,
            color: !enabled
                ? AppTheme.textMuted.withValues(alpha: 0.6)
                : filled
                ? Colors.white
                : AppTheme.primary,
          ),
        ),
      );
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        button(Icons.remove_rounded, 'Fewer copies', -1, value > 1),
        SizedBox(
          width: widget.compact ? 34 : 48,
          child: ClipRect(
            child: AnimatedSwitcher(
              duration: _motion(context, 200),
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              transitionBuilder: (child, animation) {
                final arriving = child.key == ValueKey(value);
                final from = arriving == _rising ? 0.7 : -0.7;
                return FadeTransition(
                  opacity: animation,
                  child: SlideTransition(
                    position: Tween(
                      begin: Offset(0, from),
                      end: Offset.zero,
                    ).animate(animation),
                    child: child,
                  ),
                );
              },
              child: Text(
                '$value',
                key: ValueKey(value),
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: widget.compact ? 14 : 16,
                  height: 1.4,
                  fontWeight: FontWeight.w600,
                  color: AppTheme.textPrimary,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
        ),
        button(Icons.add_rounded, 'More copies', 1, value < CopiesStepper.max),
      ],
    );
  }
}

Widget _sheetMark(double t, {bool landscape = false, bool twoSided = false}) =>
    CustomPaint(
      size: const Size(30, 30),
      painter: _SheetPainter(t: t, landscape: landscape, twoSided: twoSided),
    );

/// Three ink drops: overlapped at rest, separated once chosen.
class _InkPainter extends CustomPainter {
  const _InkPainter({required this.color, required this.spread});

  final bool color;
  final double spread;

  static const _greys = [
    Color(0xFFB4BCC9),
    Color(0xFF6B7687),
    Color(0xFF1F2A3D),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final radius = size.width * 0.24;
    final centre = Offset(size.width / 2, size.height * 0.56);
    final reach = radius * (0.72 + 0.46 * spread);
    // Inks darken where they overlap, as they do on paper.
    canvas.saveLayer(Offset.zero & size, Paint());
    for (final (index, ink) in (color ? cmyInks : _greys).indexed) {
      final angle = -math.pi / 2 + index * 2 * math.pi / 3;
      canvas.drawCircle(
        centre + Offset(math.cos(angle), math.sin(angle)) * reach,
        radius,
        Paint()
          ..color = ink
          ..blendMode = BlendMode.multiply,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_InkPainter old) =>
      old.spread != spread || old.color != color;
}

/// A sheet with lines of text; a second sheet slides out for two sides.
class _SheetPainter extends CustomPainter {
  const _SheetPainter({
    required this.t,
    required this.landscape,
    required this.twoSided,
  });

  final double t;
  final bool landscape;
  final bool twoSided;

  @override
  void paint(Canvas canvas, Size size) {
    final ink = Color.lerp(AppTheme.textMuted, AppTheme.primary, t)!;
    final sheet = landscape ? const Size(26, 19) : const Size(19, 26);
    final shift = twoSided ? 3.0 + 1.5 * t : 0.0;
    final centre = size.center(Offset.zero);
    RRect at(double offset) => RRect.fromRectAndRadius(
      Rect.fromCenter(
        center: centre + Offset(offset, offset * 0.6),
        width: sheet.width - (twoSided ? 3 : 0),
        height: sheet.height - (twoSided ? 3 : 0),
      ),
      const Radius.circular(3.5),
    );
    final outline = Paint()
      ..color = ink
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6;
    final fill = Paint()
      ..color = Color.lerp(AppTheme.surfaceWhite, AppTheme.primarySurface, t)!;
    if (twoSided) {
      canvas.drawRRect(at(shift), fill);
      canvas.drawRRect(at(shift), outline);
    }
    final front = at(-shift);
    canvas.drawRRect(front, fill);
    canvas.drawRRect(front, outline);
    final lines = landscape ? 2 : 3;
    final gap = front.height / (lines + 1);
    final left = front.left + 4.5;
    final full = front.width - 9;
    final stroke = Paint()
      ..color = ink
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 1.6;
    for (var line = 0; line < lines; line++) {
      final y = front.top + gap * (line + 1);
      final width = line == lines - 1 ? full * (0.5 + 0.2 * t) : full;
      canvas.drawLine(Offset(left, y), Offset(left + width, y), stroke);
    }
  }

  @override
  bool shouldRepaint(_SheetPainter old) => old.t != t;
}
