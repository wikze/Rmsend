import 'package:flutter/material.dart';
import 'package:localsend_app/config/theme.dart';

/// Card wrapper aligned with LocalSend's `CustomListTile` and `SettingsTab` surface language.
class RmsendSectionCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry margin;
  final Color? color;
  final VoidCallback? onTap;

  const RmsendSectionCard({
    required this.child,
    this.padding = const EdgeInsets.all(15),
    this.margin = EdgeInsets.zero,
    this.color,
    this.onTap,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    const borderRadius = BorderRadius.all(Radius.circular(12));
    const shape = RoundedRectangleBorder(borderRadius: borderRadius);
    final effectiveColor = color ?? Theme.of(context).colorScheme.secondaryContainerIfDark;

    return Card(
      margin: margin,
      shape: shape,
      color: effectiveColor,
      clipBehavior: Clip.antiAlias,
      child: onTap == null
          ? Padding(padding: padding, child: child)
          : InkWell(
              onTap: onTap,
              borderRadius: borderRadius,
              child: Padding(padding: padding, child: child),
            ),
    );
  }
}

/// Compact pill badge that adapts cleanly to light, dark, and OLED themes.
class RmsendStatusPill extends StatelessWidget {
  final String label;
  final Color? color;
  final IconData? icon;
  final bool showDot;

  const RmsendStatusPill({
    required this.label,
    this.color,
    this.icon,
    this.showDot = false,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final accent = color ?? theme.colorScheme.primary;
    final bgColor = accent.withValues(alpha: isDark ? 0.2 : 0.12);
    final fgColor = isDark ? Color.lerp(accent, Colors.white, 0.35)! : Color.lerp(accent, Colors.black, 0.2)!;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (showDot) ...[
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                color: accent,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 5),
          ] else if (icon != null) ...[
            Icon(icon, size: 13, color: fgColor),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: fgColor,
                height: 1.2,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class RmsendSegmentItem<T> {
  final T value;
  final String label;
  final IconData? icon;
  final int? count;

  const RmsendSegmentItem({
    required this.value,
    required this.label,
    this.icon,
    this.count,
  });
}

/// Soft rounded segmented switcher matching LocalSend's native pill aesthetic.
class RmsendSegmentedSwitch<T> extends StatelessWidget {
  final List<RmsendSegmentItem<T>> items;
  final T selected;
  final ValueChanged<T> onChanged;
  final bool expand;

  const RmsendSegmentedSwitch({
    required this.items,
    required this.selected,
    required this.onChanged,
    this.expand = false,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;

    Widget buildSegment(RmsendSegmentItem<T> item) {
      final active = item.value == selected;
      final activeBg = isDark ? colorScheme.primary.withValues(alpha: 0.24) : colorScheme.surface;
      final fg = active ? (isDark ? colorScheme.primary : colorScheme.onSurface) : colorScheme.onSurfaceVariant;

      final content = AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: active ? activeBg : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
          boxShadow: active && !isDark
              ? [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.06),
                    blurRadius: 6,
                    offset: const Offset(0, 1),
                  ),
                ]
              : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (item.icon != null) ...[
              Icon(item.icon, size: 17, color: fg),
              const SizedBox(width: 6),
            ],
            Flexible(
              child: Text(
                item.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                  color: fg,
                ),
              ),
            ),
            if (item.count != null) ...[
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: active ? colorScheme.primary.withValues(alpha: isDark ? 0.35 : 0.14) : colorScheme.onSurface.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '${item.count}',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: active ? colorScheme.primary : colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ],
        ),
      );

      final tappable = InkWell(
        onTap: () => onChanged(item.value),
        borderRadius: BorderRadius.circular(10),
        child: content,
      );

      return expand ? Expanded(child: tappable) : tappable;
    }

    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: colorScheme.secondaryContainer.withValues(alpha: isDark ? 0.6 : 0.75),
        borderRadius: BorderRadius.circular(13),
      ),
      child: Row(
        mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
        children: items.map(buildSegment).toList(),
      ),
    );
  }
}

/// Subtle copyable monospace code block for setup guides and AI prompts.
class RmsendCodeBlock extends StatelessWidget {
  final String code;
  final VoidCallback onCopy;
  final String copyLabel;

  const RmsendCodeBlock({
    required this.code,
    required this.onCopy,
    this.copyLabel = '复制',
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final bgColor = isDark ? Colors.black.withValues(alpha: 0.32) : theme.colorScheme.secondaryContainer.withValues(alpha: 0.55);

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 6, 0),
            child: Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: onCopy,
                icon: const Icon(Icons.copy_outlined, size: 15),
                label: Text(copyLabel, style: const TextStyle(fontSize: 12)),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            child: SelectableText(
              code,
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                height: 1.45,
                color: theme.colorScheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
