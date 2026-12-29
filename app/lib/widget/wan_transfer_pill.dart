import 'dart:async';

import 'package:flutter/material.dart';
import 'package:localsend_app/model/state/wan_transfer_state.dart';
import 'package:localsend_app/pages/wan_progress_page.dart';
import 'package:localsend_app/provider/network/wan_transfer_provider.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';

/// Pushes the WAN progress page for [sessionId] on top of the current stack.
void openWanProgressPage(String sessionId) {
  unawaited(Routerino.context.push(() => WanProgressPage(sessionId: sessionId)));
}

/// Themed result snackbar with a leading status icon.
void showResultSnackBar({
  required BuildContext context,
  required IconData icon,
  required Color iconColor,
  required String text,
  SnackBarAction? action,
}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) {
    return;
  }
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(
    SnackBar(
      content: Row(
        children: [
          ExcludeSemantics(child: Icon(icon, color: iconColor, size: 20)),
          const SizedBox(width: 12),
          Expanded(child: Text(text)),
        ],
      ),
      action: action,
    ),
  );
}

/// Shows the completion / failure / cancellation result for a WAN transfer.
void showWanResultSnackBar(
  WanTransferState state, {
  BuildContext? context,
  VoidCallback? onView,
}) {
  BuildContext? ctx = context;
  if (ctx == null) {
    try {
      final candidate = Routerino.context;
      if (candidate.mounted) {
        ctx = candidate;
      }
    } catch (_) {
      // No navigator mounted (unit tests / early startup).
    }
  }
  if (ctx == null || !ctx.mounted) {
    return;
  }
  final colorScheme = Theme.of(ctx).colorScheme;
  final IconData icon;
  final Color color;
  switch (state.phase) {
    case WanTransferPhase.completed:
      icon = Icons.check_circle_outline;
      color = colorScheme.primary;
    case WanTransferPhase.failed:
      icon = Icons.error_outline;
      color = colorScheme.error;
    case WanTransferPhase.cancelled:
      icon = Icons.cancel_outlined;
      color = colorScheme.onSurfaceVariant;
    default:
      return;
  }
  showResultSnackBar(
    context: ctx,
    icon: icon,
    iconColor: color,
    text: state.resultSnackText,
    action: onView == null
        ? null
        : SnackBarAction(
            label: '查看',
            onPressed: onView,
          ),
  );
}

/// Root-level host that renders the floating WAN transfer pill above the app
/// whenever an active transfer is not displayed by its progress page.
class WanTransferPillHost extends StatelessWidget {
  final Widget child;

  const WanTransferPillHost({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    final service = context.ref.watch(wanTransferProvider);
    return Stack(
      children: [
        Positioned.fill(child: child),
        ListenableBuilder(
          listenable: service,
          builder: (context, _) {
            final session = service.pillSession;
            if (session == null) {
              return const SizedBox.shrink();
            }
            final media = MediaQuery.of(context);
            return Positioned(
              left: 16,
              right: 16,
              bottom: media.viewInsets.bottom + 8,
              child: SafeArea(
                top: false,
                child: WanTransferPill(
                  session: session,
                  onView: () => openWanProgressPage(session.id),
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}

/// Floating capsule with live progress, speed and a "查看" action.
class WanTransferPill extends StatelessWidget {
  final WanTransferSession session;
  final VoidCallback onView;

  const WanTransferPill({super.key, required this.session, required this.onView});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<WanTransferState>(
      valueListenable: session,
      builder: (context, state, _) {
        final theme = Theme.of(context);
        final colorScheme = theme.colorScheme;
        final textTheme = theme.textTheme;
        final indeterminate = state.isIndeterminate;
        final speed = state.speedBytesPerSec;
        final String secondLine;
        if (indeterminate) {
          secondLine = '请稍候';
        } else {
          final buffer = StringBuffer('${state.progressPercent}%');
          if (speed != null && speed > 0) {
            buffer.write(' · ${speed.asReadableFileSize}/s');
          }
          secondLine = buffer.toString();
        }

        return Semantics(
          container: true,
          label: '${state.pillHeadline}，$secondLine',
          child: Material(
            color: colorScheme.surfaceContainerHigh,
            elevation: 3,
            borderRadius: BorderRadius.circular(16),
            clipBehavior: Clip.antiAlias,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
              child: Row(
                children: [
                  ExcludeSemantics(
                    child: SizedBox(
                      width: 44,
                      height: 44,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          CircularProgressIndicator(
                            value: indeterminate ? null : state.progress,
                            strokeWidth: 3,
                            backgroundColor: colorScheme.surfaceContainerHighest,
                            color: colorScheme.primary,
                          ),
                          Container(
                            width: 30,
                            height: 30,
                            decoration: BoxDecoration(
                              color: colorScheme.primaryContainer,
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              state.isSend ? Icons.upload_file_outlined : Icons.download_outlined,
                              size: 16,
                              color: colorScheme.onPrimaryContainer,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          state.pillHeadline,
                          style: textTheme.bodyMedium?.copyWith(
                            color: colorScheme.onSurface,
                            fontWeight: FontWeight.w600,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          secondLine,
                          style: textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 4),
                  TextButton(
                    onPressed: onView,
                    child: const Text('查看'),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
