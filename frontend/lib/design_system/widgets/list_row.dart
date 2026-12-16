import 'package:material_ui/material_ui.dart';

import '../keel_theme.dart';
import '../tokens.dart';
import 'status.dart';

/// Section label above a list group (`kl-overline`): 11px uppercase,
/// 1.2px tracking, `ink-muted`, padded 24 / 16 / 8.
class KeelOverline extends StatelessWidget {
  const KeelOverline(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        KeelSpace.s4,
        KeelSpace.s6,
        KeelSpace.s4,
        KeelSpace.s2,
      ),
      child: Semantics(
        header: true,
        label: text,
        child: ExcludeSemantics(
          child: Text(
            text.toUpperCase(),
            style: KeelText.overline.copyWith(color: p.inkMuted),
          ),
        ),
      ),
    );
  }
}

/// One row (`kl-row`): optional 40×40 lead tile with a corner status dot,
/// `body-lg` title, optional subtitle, and at most one trailing element.
class KeelListRow extends StatelessWidget {
  const KeelListRow({
    super.key,
    required this.title,
    this.subtitle,
    this.leadIcon,
    this.leadStatus,
    this.trailing,
    this.onTap,
    this.selected = false,
  });

  final String title;

  /// Usually a [KeelStatus] or a `body-sm` / `data-sm` [Text].
  final Widget? subtitle;

  /// Icon in the lead tile. No tile when null.
  final IconData? leadIcon;

  /// Status dot on the lead tile's corner. Ignored without [leadIcon].
  final KeelTone? leadStatus;

  /// One trailing element: a value, chevron, badge or small button.
  final Widget? trailing;

  final VoidCallback? onTap;

  /// `is-selected`: primary-soft fill, lead tile turns primary.
  final bool selected;

  bool get hasLead => leadIcon != null;

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);

    final content = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: KeelSize.listRow),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: KeelSpace.s4,
          vertical: KeelSpace.s2,
        ),
        child: Row(
          children: [
            if (hasLead) ...[
              _LeadTile(
                icon: leadIcon!,
                status: leadStatus,
                selected: selected,
              ),
              const SizedBox(width: KeelSpace.s3),
            ],
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: KeelText.bodyLg.copyWith(color: p.ink),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (subtitle != null)
                    DefaultTextStyle.merge(
                      style: KeelText.bodySm.copyWith(color: p.inkMuted),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      child: subtitle!,
                    ),
                ],
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: KeelSpace.s3),
              IconTheme.merge(
                data: IconThemeData(color: p.inkMuted, size: KeelSize.iconMd),
                child: DefaultTextStyle.merge(
                  style: KeelText.body.copyWith(color: p.inkMuted),
                  child: trailing!,
                ),
              ),
            ],
          ],
        ),
      ),
    );

    return Material(
      color: selected ? p.primarySoft : const Color(0x00000000),
      child: onTap == null
          ? content
          : InkWell(
              onTap: onTap,
              splashFactory: NoSplash.splashFactory,
              highlightColor: p.surface2,
              hoverColor: p.surface2,
              child: content,
            ),
    );
  }
}

class _LeadTile extends StatelessWidget {
  const _LeadTile({
    required this.icon,
    required this.status,
    required this.selected,
  });

  final IconData icon;
  final KeelTone? status;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    return SizedBox.square(
      dimension: KeelSize.rowLead,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: selected ? p.primary : p.surface2,
                borderRadius: KeelRadius.brXs,
              ),
              child: Icon(
                icon,
                size: KeelSize.iconMd,
                color: selected ? p.onPrimary : p.ink,
              ),
            ),
          ),
          if (status != null)
            Positioned(
              right: -3,
              bottom: -3,
              child: KeelStatusDot(tone: status!, ringColor: p.surface),
            ),
        ],
      ),
    );
  }
}

/// Full-bleed list group (`kl-list`) on `surface` with top and bottom
/// hairlines and 1px `line` dividers between rows, inset to the text column
/// (68px) when rows have lead tiles, else to 16px.
class KeelList extends StatelessWidget {
  const KeelList({super.key, required this.children, this.leadInset = true});

  final List<Widget> children;

  /// Inset dividers to 68px (rows with lead tiles). Set false for `no-lead`.
  final bool leadInset;

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    final hairline = BorderSide(color: p.line, width: KeelBorder.hairline);
    final indent = leadInset ? KeelSize.rowDividerInset : KeelSpace.s4;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: p.surface,
        border: Border(top: hairline, bottom: hairline),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0)
              Divider(
                height: KeelBorder.hairline,
                thickness: KeelBorder.hairline,
                indent: indent,
                color: p.line,
              ),
            children[i],
          ],
        ],
      ),
    );
  }
}
