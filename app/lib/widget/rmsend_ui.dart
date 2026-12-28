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

/// Shared Material 3 form field decoration with spacious touch targets for mobile & desktop.
InputDecoration rmsendFieldDecoration(
  BuildContext context,
  String label, {
  String? hintText,
  String? helperText,
  Widget? suffixIcon,
}) {
  final colorScheme = Theme.of(context).colorScheme;
  final radius = BorderRadius.circular(12);
  return InputDecoration(
    labelText: label,
    hintText: hintText,
    helperText: helperText,
    helperMaxLines: 2,
    suffixIcon: suffixIcon,
    isDense: false,
    contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
    border: OutlineInputBorder(borderRadius: radius),
    enabledBorder: OutlineInputBorder(
      borderRadius: radius,
      borderSide: BorderSide(color: colorScheme.outlineVariant),
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: radius,
      borderSide: BorderSide(color: colorScheme.primary, width: 1.5),
    ),
  );
}

/// Displays a [RmsendResponsiveFormDialog] (fullscreen on narrow mobile `< 600px`,
/// centered constrained dialog on tablet/desktop `>= 600px`).
Future<T?> showRmsendResponsiveForm<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
}) {
  final isCompact = MediaQuery.sizeOf(context).width < 600;
  return showDialog<T>(
    context: context,
    useSafeArea: !isCompact,
    barrierDismissible: barrierDismissible,
    builder: builder,
  );
}

/// Responsive modal form shell that eliminates cramped AlertDialogs on phones:
/// - `< 600px`: `Dialog.fullscreen` with AppBar, scrollable body, and sticky bottom action bar.
/// - `>= 600px`: centered rounded `Dialog` constrained to [maxWidth] with header & footer dividers.
class RmsendResponsiveFormDialog extends StatelessWidget {
  final String title;
  final Widget child;
  final List<Widget> mobileActions;
  final List<Widget> desktopActions;
  final double maxWidth;
  final VoidCallback? onClose;

  const RmsendResponsiveFormDialog({
    required this.title,
    required this.child,
    required this.mobileActions,
    required this.desktopActions,
    this.maxWidth = 500,
    this.onClose,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isCompact = MediaQuery.sizeOf(context).width < 600;
    final closeAction = onClose ?? () => Navigator.of(context).pop();
    final dividerColor = colorScheme.outlineVariant.withValues(alpha: 0.55);

    if (isCompact) {
      return Dialog.fullscreen(
        child: Scaffold(
          appBar: AppBar(
            leading: IconButton(
              tooltip: '关闭',
              icon: const Icon(Icons.close),
              onPressed: closeAction,
            ),
            title: Text(
              title,
              style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            bottom: PreferredSize(
              preferredSize: const Size.fromHeight(1),
              child: Divider(height: 1, color: dividerColor),
            ),
          ),
          body: SafeArea(
            top: false,
            bottom: false,
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
              child: child,
            ),
          ),
          bottomNavigationBar: mobileActions.isEmpty
              ? null
              : Material(
                  color: theme.scaffoldBackgroundColor,
                  child: SafeArea(
                    top: false,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Divider(height: 1, color: dividerColor),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                          child: Row(
                            children: [
                              for (var i = 0; i < mobileActions.length; i++) ...[
                                if (i > 0) const SizedBox(width: 10),
                                Expanded(child: mobileActions[i]),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
        ),
      );
    }

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth, maxHeight: 740),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 12, 12),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: theme.textTheme.titleLarge?.copyWith(fontSize: 19, fontWeight: FontWeight.w600),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    icon: const Icon(Icons.close),
                    onPressed: closeAction,
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: dividerColor),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
                child: child,
              ),
            ),
            if (desktopActions.isNotEmpty) ...[
              Divider(height: 1, color: dividerColor),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 14),
                child: Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  runSpacing: 8,
                  children: desktopActions,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
