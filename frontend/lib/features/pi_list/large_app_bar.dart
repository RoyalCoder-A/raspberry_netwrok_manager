import 'package:material_ui/material_ui.dart';

import '../../design_system/design_system.dart';

/// Keel `is-large` top app bar for root screens: the title sits on its own
/// line in the `display` style and collapses into the default 56px bar as the
/// content scrolls.
class KeelLargeSliverAppBar extends StatelessWidget {
  const KeelLargeSliverAppBar({
    super.key,
    required this.title,
    this.actions = const [],
  });

  final String title;
  final List<Widget> actions;

  /// Key of the bar's background box (carries `shadow-sm` when collapsed).
  @visibleForTesting
  static const backgroundKey = ValueKey('keel-large-app-bar-background');

  /// Space the expanded title takes below the toolbar: 8px gap, one
  /// `display` line, 12px bottom padding.
  static double get _titleBlock =>
      KeelSpace.s2 +
      KeelText.display.fontSize! * KeelText.display.height! +
      KeelSpace.s3;

  @override
  Widget build(BuildContext context) {
    return SliverAppBar(
      pinned: true,
      automaticallyImplyLeading: false,
      expandedHeight: KeelSize.appBar + _titleBlock,
      title: _CollapsedTitle(title),
      actions: [
        ...actions,
        const SizedBox(width: KeelSpace.s1),
      ],
      flexibleSpace: _LargeBarBackground(child: _ExpandedTitle(title)),
    );
  }
}

/// Bar fill that gains Keel `shadow-sm` once the bar is fully collapsed
/// (the theme's own scroll-under elevation is off).
class _LargeBarBackground extends StatelessWidget {
  const _LargeBarBackground({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    final collapsed = _expandedFraction(context) == 0;
    return DecoratedBox(
      key: KeelLargeSliverAppBar.backgroundKey,
      decoration: BoxDecoration(
        // The shadow is drawn under the box, so the box needs the bar's fill.
        color: Theme.of(context).appBarTheme.backgroundColor ?? p.surface,
        boxShadow: collapsed ? p.shadowSm : null,
      ),
      child: child,
    );
  }
}

/// How far the bar is expanded: 1 fully expanded, 0 fully collapsed.
double _expandedFraction(BuildContext context) {
  final settings = context
      .dependOnInheritedWidgetOfExactType<FlexibleSpaceBarSettings>();
  if (settings == null) return 1;
  final range = settings.maxExtent - settings.minExtent;
  if (range <= 0) return 0;
  return ((settings.currentExtent - settings.minExtent) / range).clamp(0, 1);
}

class _CollapsedTitle extends StatelessWidget {
  const _CollapsedTitle(this.title);

  final String title;

  @override
  Widget build(BuildContext context) {
    // Fades in over the last 30% of the collapse.
    final opacity = (1 - _expandedFraction(context) / 0.3).clamp(0.0, 1.0);
    if (opacity == 0) return const SizedBox.shrink();
    return Opacity(
      opacity: opacity,
      child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
    );
  }
}

class _ExpandedTitle extends StatelessWidget {
  const _ExpandedTitle(this.title);

  final String title;

  @override
  Widget build(BuildContext context) {
    // Fades out before it slides under the toolbar.
    final opacity = ((_expandedFraction(context) - 0.4) / 0.6).clamp(0.0, 1.0);
    final style = Theme.of(context).textTheme.displayMedium;
    return ClipRect(
      child: Align(
        alignment: AlignmentDirectional.bottomStart,
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(
            KeelSpace.s4,
            0,
            KeelSpace.s4,
            KeelSpace.s3,
          ),
          child: ExcludeSemantics(
            excluding: opacity == 0,
            child: Opacity(
              opacity: opacity,
              child: Semantics(
                header: true,
                child: Text(
                  title,
                  style: style,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
