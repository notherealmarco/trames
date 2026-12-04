import 'dart:ui' show lerpDouble;

import 'package:flutter/physics.dart';
import 'package:material_3_expressive/material_3_expressive.dart';
import 'package:material_ui/material_ui.dart' hide CornerRounding, RoundedPolygon;

import 'plan_time.dart';
import 'sheet_widgets.dart' show emphasized;
import 'l10n.dart';

/// One container for origin + destination.
///
/// Collapsed it is a single "Where to?" pill. Expanded, the "From" row grows
/// in above the destination on an expressive spatial spring (damping 0.8,
/// stiffness 380), the corners relax from a pill to a card, and a swap button
/// fades in. Each row opens the M3E search view for its own field.
class RoutePicker extends StatefulWidget {
  const RoutePicker({
    super.key,
    required this.expanded,
    required this.fromSearch,
    required this.toSearch,
    required this.fromLabel,
    required this.toLabel,
    required this.fromIsMyLocation,
    this.fromMissing = false,
    required this.fromSuggestions,
    required this.toSuggestions,
    this.planTime = const PlanTime(),
    this.onPlanTimeChanged,
    this.onOpen,
    this.timeLocked = false,
    this.onTimeLocked,
    this.onSwap,
    this.onClear,
  });

  final bool expanded;
  final M3ESearchController fromSearch;
  final M3ESearchController toSearch;
  final String fromLabel;
  final String? toLabel;
  final bool fromIsMyLocation;

  /// No origin and no location: the "From" row is outlined in the error
  /// colour and asks where you start from.
  final bool fromMissing;
  final M3ESearchSuggestionsBuilder fromSuggestions;
  final M3ESearchSuggestionsBuilder toSuggestions;
  final PlanTime planTime;
  final ValueChanged<PlanTime>? onPlanTimeChanged;

  /// Opens the sheet fully, showing the "From" and time rows.
  final VoidCallback? onOpen;

  /// On a bus: no time to choose. The bar shows no clock and the time row
  /// is greyed out; tapping it calls [onTimeLocked] (to say why).
  final bool timeLocked;
  final VoidCallback? onTimeLocked;
  final VoidCallback? onSwap;
  final VoidCallback? onClear;

  @override
  State<RoutePicker> createState() => _RoutePickerState();
}

class _RoutePickerState extends State<RoutePicker> with SingleTickerProviderStateMixin {
  static final _spring = SpringDescription.withDampingRatio(mass: 1, stiffness: 380, ratio: 0.8);
  static const _rowHeight = 56.0;

  late final AnimationController _t = AnimationController.unbounded(vsync: this, value: widget.expanded ? 1 : 0);

  @override
  void didUpdateWidget(RoutePicker old) {
    super.didUpdateWidget(old);
    if (old.expanded != widget.expanded) {
      _t.animateWith(SpringSimulation(_spring, _t.value, widget.expanded ? 1 : 0, _t.velocity));
    }
  }

  @override
  void dispose() {
    _t.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: _t,
      builder: (context, _) {
        final t = _t.value; // may overshoot slightly: that's the spring
        final p = t.clamp(0.0, 1.0);
        // Pill (radius = half height) when collapsed, large card when expanded.
        final radius = lerpDouble(_rowHeight / 2, 24, p)!;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Material(
            color: cs.surfaceContainerHigh,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(radius)),
            clipBehavior: Clip.antiAlias,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          // "From" row grows in from zero height; slight overshoot allowed.
                          ClipRect(
                            child: Align(
                              alignment: Alignment.bottomCenter,
                              heightFactor: t.clamp(0.0, 1.08),
                              child: Opacity(
                                opacity: Curves.easeIn.transform(p),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    _anchor(
                                      controller: widget.fromSearch,
                                      suggestions: widget.fromSuggestions,
                                      viewHint: context.l10n.startFrom,
                                      icon: widget.fromMissing
                                          ? Icons.location_off_rounded
                                          : widget.fromIsMyLocation
                                          ? Icons.my_location_rounded
                                          : Icons.trip_origin_rounded,
                                      iconColor: widget.fromMissing ? cs.error : cs.primary,
                                      text: widget.fromMissing || widget.fromLabel.isEmpty ? null : widget.fromLabel,
                                      hint: widget.fromMissing ? context.l10n.whereFrom : context.l10n.fromHint,
                                      highlight: widget.fromMissing,
                                    ),
                                    Divider(height: 1, indent: 56, color: cs.outlineVariant),
                                  ],
                                ),
                              ),
                            ),
                          ),
                          _anchor(
                            controller: widget.toSearch,
                            suggestions: widget.toSuggestions,
                            // The single search bar also finds lines and opens a
                            // stop's departures; the route field picks a destination.
                            viewHint: widget.expanded || widget.toLabel != null
                                ? context.l10n.searchPlaceHint
                                : context.l10n.searchAnythingHint,
                            // Search glyph while it is a plain search pill, a pin once it is a route field.
                            icon: p > 0.5 || widget.toLabel != null ? Icons.place_rounded : Icons.search_rounded,
                            iconColor: p > 0.5 || widget.toLabel != null ? cs.error : cs.onSurfaceVariant,
                            text: widget.toLabel,
                            hint: p > 0.5
                                ? context.l10n.whereTo
                                : context.l10n.searchBarHint, // short: fits beside the time chip
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                // Time chip ("ora" or the chosen time) while collapsed: opens the
                                // sheet and the time picker, then gives way to the time row
                                // and swap button.
                                if (p < 0.95 && !widget.timeLocked)
                                  ClipRect(
                                    child: Align(
                                      alignment: Alignment.centerLeft,
                                      widthFactor: 1 - p,
                                      child: Opacity(
                                        opacity: 1 - p,
                                        child: Transform.scale(scale: 1 - 0.4 * p, child: _timeChip()),
                                      ),
                                    ),
                                  ),
                                if (widget.toLabel != null)
                                  IconButton(
                                    tooltip: context.l10n.clearDestination,
                                    icon: const Icon(Icons.close_rounded),
                                    onPressed: widget.onClear,
                                  )
                                else
                                  SizedBox(width: 8 * (1 - p) + 16 * p),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    // Swap button: only meaningful with both rows visible.
                    SizedBox(
                      width: 56 * p,
                      child: p < 0.05
                          ? null
                          : Opacity(
                              opacity: p,
                              child: Transform.scale(
                                scale: 0.6 + 0.4 * p,
                                child: M3EIconButton(
                                  icon: const Icon(Icons.swap_vert_rounded),
                                  tooltip: context.l10n.swapOriginDestination,
                                  variant: M3EIconButtonVariant.standard,
                                  onPressed: widget.toLabel == null ? null : widget.onSwap,
                                ),
                              ),
                            ),
                    ),
                  ],
                ),
                // Time row: shown with the "From" row, below the destination.
                ClipRect(
                  child: Align(
                    alignment: Alignment.topCenter,
                    heightFactor: t.clamp(0.0, 1.08),
                    child: Opacity(
                      opacity: Curves.easeIn.transform(p),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Divider(height: 1, indent: 56, color: cs.outlineVariant),
                          _timeRow(),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// A tonal chip with the clock and the time: "ora" for now, else the
  /// time chosen.
  Widget _timeChip() {
    final cs = Theme.of(context).colorScheme;
    final short = planTimeShort(context, widget.planTime);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Material(
        color: cs.secondaryContainer,
        shape: const StadiumBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          // Opens the sheet (time row, From row) and the time picker on top.
          onTap: () {
            widget.onOpen?.call();
            _pickTime();
          },
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 12, 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.schedule_rounded, size: 18, color: cs.onSecondaryContainer),
                const SizedBox(width: 6),
                Text(
                  short,
                  maxLines: 1,
                  softWrap: false,
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(color: cs.onSecondaryContainer),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _pickTime() async {
    final picked = await showPlanTimeDialog(context, widget.planTime);
    if (picked != null && mounted) widget.onPlanTimeChanged?.call(picked);
  }

  Widget _timeRow() {
    final cs = Theme.of(context).colorScheme;
    final locked = widget.timeLocked;
    // Disabled content: onSurface at 38% (M3).
    final disabled = cs.onSurface.withValues(alpha: 0.38);
    return InkWell(
      onTap: () {
        if (locked) {
          widget.onTimeLocked?.call();
          return;
        }
        _pickTime();
      },
      child: SizedBox(
        height: 48,
        child: Row(
          children: [
            const SizedBox(width: 16),
            Icon(Icons.schedule_rounded, color: locked ? disabled : cs.onSurfaceVariant),
            const SizedBox(width: 16),
            Expanded(
              child: Text(
                planTimeLabel(context, widget.planTime),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                  color: locked
                      ? disabled
                      : widget.planTime.time == null
                      ? cs.onSurfaceVariant
                      : cs.onSurface,
                ),
              ),
            ),
            Icon(Icons.arrow_drop_down_rounded, color: locked ? disabled : cs.onSurfaceVariant),
            const SizedBox(width: 16),
          ],
        ),
      ),
    );
  }

  Widget _anchor({
    required M3ESearchController controller,
    required M3ESearchSuggestionsBuilder suggestions,
    required String viewHint,
    required IconData icon,
    required Color iconColor,
    required String? text,
    required String hint,
    bool highlight = false,
    Widget? trailing,
  }) {
    final cs = Theme.of(context).colorScheme;
    return M3ESearchAnchor(
      searchController: controller,
      viewHintText: viewHint,
      suggestionsBuilder: suggestions,
      builder: (context, c) => InkWell(
        onTap: c.openView,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          height: highlight ? _rowHeight - 4 : _rowHeight, // same row height with the margin
          margin: highlight ? const EdgeInsets.fromLTRB(4, 4, 4, 0) : EdgeInsets.zero,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: highlight ? cs.error : Colors.transparent, width: 2),
          ),
          child: Row(
            children: [
              const SizedBox(width: 16),
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 200),
                transitionBuilder: (child, a) => ScaleTransition(scale: a, child: child),
                child: Icon(icon, key: ValueKey(icon), color: iconColor),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Text(
                  text ?? hint,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: text == null
                      ? Theme.of(context).textTheme.bodyLarge
                            ?.copyWith(color: highlight ? cs.error : cs.onSurfaceVariant)
                      : emphasized(context).bodyLarge.copyWith(color: cs.onSurface),
                ),
              ),
              if (trailing != null) trailing else const SizedBox(width: 16),
            ],
          ),
        ),
      ),
    );
  }
}
