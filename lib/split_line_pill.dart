import 'package:material_3_expressive/material_3_expressive.dart';
import 'package:material_ui/material_ui.dart' hide CornerRounding, RoundedPolygon;

import 'backend/line_style.dart';
import 'backend/models.dart';
import 'l10n.dart';
import 'sheet_widgets.dart' show hexColor, modeIcon;

/// A segment of a [SplitLinePill]: [label] on its line's [colors], lighter
/// when [light] (the "+n" of lines not shown), with [mode]'s icon when
/// [icon].
typedef SplitPart = ({String label, String mode, LineColors colors, bool icon, bool light});

/// [lines] as a split pill's segments, at most [maxShown] of them counting
/// a walk shown first ([walk]): each line in its own colours; past that a
/// "+n" in the colours of the first line it stands for, lighter ("88 / 3 /
/// 19 / +2" for 88, 3, 19, 90, 62: the +2 a lighter 90). The mode's icon on the
/// first segment, and on any line of another mode than the first line
/// ("🚌 88 / 🚋 3 / 19").
List<SplitPart> splitParts(List<LineTag> lines, {bool walk = false, int maxShown = 4}) {
  final room = (maxShown - (walk ? 1 : 0)).clamp(1, maxShown);
  final shown = lines.length <= room ? lines.length : room - 1;
  final first = lines.isEmpty ? null : lines.first.mode;
  return [
    for (var i = 0; i < shown; i++)
      (
        label: lines[i].label,
        mode: lines[i].mode,
        colors: lines[i].colors,
        icon: (i == 0 && !walk) || lines[i].mode != first,
        light: false,
      ),
    if (shown < lines.length)
      (
        label: '+${lines.length - shown}',
        mode: lines[shown].mode,
        colors: lines[shown].colors,
        icon: false,
        light: true,
      ),
  ];
}

/// A line pill split into segments by slanted "/" gaps: one segment per line
/// that can do this leg ("211 / 111 / 450"), each in its line's colours
/// (see [splitParts]), the line in the planned trip first.
///
/// With [walk] (minutes), walking was chosen over these lines: it comes
/// first, unfilled in [walkColor], like a plain walk leg ("🚶 20 / 3").
/// Drawn as one shape: the full stadium is intersected with a slanted band
/// per segment, so the gaps cut cleanly through the rounded ends.
class SplitLinePill extends StatelessWidget {
  const SplitLinePill({super.key, required this.lines, this.walk, this.walkColor, this.maxShown = 4});

  final List<LineTag> lines;
  final String? walk;
  final Color? walkColor;
  final int maxShown;

  static const _height = 28.0;
  static const _hPad = 9.0; // inner padding of each segment
  static const _gap = 2.5; // width of the "/" cut
  static const _slant = 9.0; // horizontal run of the "/" over the full height
  static const _iconSize = 16.0;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final scaler = MediaQuery.textScalerOf(context);
    final base = M3ETheme.of(context).typography.emphasized.labelLarge;
    Color fgOn(Color bg) => ThemeData.estimateBrightnessForColor(bg) == Brightness.dark ? Colors.white : Colors.black;

    TextPainter text(String s, TextStyle? style) => TextPainter(
      text: TextSpan(text: s, style: style),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    TextPainter iconOf(IconData icon, double size, Color fg) => TextPainter(
      text: TextSpan(
        text: String.fromCharCode(icon.codePoint),
        style: TextStyle(fontFamily: icon.fontFamily, package: icon.fontPackage, fontSize: size, color: fg),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    _Segment segment(TextPainter label, TextPainter? icon, Color bg) =>
        _Segment(label, icon, bg, label.width + (icon == null ? 0 : icon.width + 3) + 2 * _hPad);

    final segments = <_Segment>[
      if (walk case final minutes?)
        // Unfilled: same look as a plain walk leg's "🚶 20".
        segment(
          text(minutes, Theme.of(context).textTheme.labelMedium?.copyWith(color: walkColor ?? cs.onSurfaceVariant)),
          iconOf(Icons.directions_walk_rounded, 18, walkColor ?? cs.onSurfaceVariant),
          Colors.transparent,
        ),
      for (final p in splitParts(lines, walk: walk != null, maxShown: maxShown))
        () {
          final line = hexColor(p.colors.color);
          final bg = p.light ? Color.alphaBlend(line.withValues(alpha: 0.42), cs.surfaceContainerHighest) : line;
          final fg = p.light ? fgOn(bg) : hexColor(p.colors.text);
          return segment(
            text(p.label, base.copyWith(color: fg)),
            p.icon ? iconOf(modeIcon(p.mode), _iconSize, fg) : null,
            bg,
          );
        }(),
    ];

    // Lay out left to right. Each segment gets its content width plus half a
    // slant per slanted side (so text clears the "/" edges); cuts sit in the
    // middle of each gap.
    final cuts = <double>[];
    var left = 0.0;
    var width = 0.0;
    for (var i = 0; i < segments.length; i++) {
      final slantedSides = (i > 0 ? 1 : 0) + (i < segments.length - 1 ? 1 : 0);
      final right = left + segments[i].width + slantedSides * _slant / 2;
      if (i < segments.length - 1) {
        cuts.add(right + _gap / 2);
        left = right + _gap;
      } else {
        width = right;
      }
    }

    return Semantics(
      label: context.l10n.lineName([?walk, ...lines.map((l) => l.label)].join(' ${context.l10n.orWord} ')),
      child: CustomPaint(size: Size(width, _height), painter: _SplitPainter(segments, cuts, width)),
    );
  }
}

class _Segment {
  _Segment(this.label, this.icon, this.color, this.width);
  final TextPainter label;
  final TextPainter? icon;
  final Color color;
  final double width;
}

class _SplitPainter extends CustomPainter {
  _SplitPainter(this.segments, this.cuts, this.width);
  final List<_Segment> segments;
  final List<double> cuts;
  final double width;

  static const _gap = SplitLinePill._gap;
  static const _slant = SplitLinePill._slant;

  @override
  void paint(Canvas canvas, Size size) {
    final h = size.height;
    final pill = Path()..addRRect(RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(h / 2)));

    // x of a "/" edge at height y, for a cut centred at c, offset by d.
    double edge(double c, double d, double y) => c + d + _slant * (0.5 - y / h);

    for (var i = 0; i < segments.length; i++) {
      final s = segments[i];
      final band = Path();
      final hasLeft = i > 0;
      final hasRight = i < segments.length - 1;
      final lTop = hasLeft ? edge(cuts[i - 1], _gap / 2, 0) : -1.0;
      final lBot = hasLeft ? edge(cuts[i - 1], _gap / 2, h) : -1.0;
      final rTop = hasRight ? edge(cuts[i], -_gap / 2, 0) : width + 1;
      final rBot = hasRight ? edge(cuts[i], -_gap / 2, h) : width + 1;
      band
        ..moveTo(lTop, -1)
        ..lineTo(rTop, -1)
        ..lineTo(rBot, h + 1)
        ..lineTo(lBot, h + 1)
        ..close();
      final shape = Path.combine(PathOperation.intersect, pill, band);
      canvas.drawPath(shape, Paint()..color = s.color);

      // Centre content between the edges' midpoints (at half height).
      final left = hasLeft ? cuts[i - 1] + _gap / 2 : 0.0;
      final right = hasRight ? cuts[i] - _gap / 2 : width;
      final contentW = s.label.width + (s.icon == null ? 0 : s.icon!.width + 3);
      var cx = (left + right) / 2 - contentW / 2;
      if (s.icon != null) {
        s.icon!.paint(canvas, Offset(cx, (h - s.icon!.height) / 2));
        cx += s.icon!.width + 3;
      }
      s.label.paint(canvas, Offset(cx, (h - s.label.height) / 2));
    }
  }

  @override
  bool shouldRepaint(_SplitPainter old) => old.segments != segments || old.width != width;
}
