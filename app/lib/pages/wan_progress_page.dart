import 'dart:async';

import 'package:flutter/material.dart';
import 'package:localsend_app/model/state/wan_transfer_state.dart';
import 'package:localsend_app/provider/network/wan_transfer_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/util/native/open_file.dart';
import 'package:localsend_app/util/native/open_folder_action.dart';
import 'package:localsend_app/widget/file_thumbnail.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';
import 'package:refena_flutter/refena_flutter.dart';

enum _BackAction { resume, background, cancel }

/// Unified WAN (non-LAN) progress page for sending and receiving.
class WanProgressPage extends StatefulWidget {
  final String sessionId;

  /// Overrides the `autoFinish` setting (used by tests).
  final bool? autoFinish;

  const WanProgressPage({
    super.key,
    required this.sessionId,
    this.autoFinish,
  });

  @override
  State<WanProgressPage> createState() => _WanProgressPageState();
}

class _WanProgressPageState extends State<WanProgressPage> with Refena {
  WanTransferService? _service;
  WanTransferSession? _session;
  bool _advanced = false;
  bool _dismissOnDispose = false;
  bool _initialized = false;
  bool _autoFinishEnabled = false;
  int _finishCounter = 3;
  Timer? _finishTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _service?.setVisibleSession(widget.sessionId);
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialized) {
      return;
    }
    _initialized = true;
    // Refena's ref depends on an inherited widget, so it must not be touched
    // in initState. didChangeDependencies runs right after initState and
    // before the first build, keeping the first frame free of a placeholder.
    _service = ref.read(wanTransferProvider);
    _session = _service!.byId(widget.sessionId);
    _session?.addListener(_onSessionChanged);
    _autoFinishEnabled = _resolveAutoFinish();
    final phase = _session?.value.phase;
    if (phase == WanTransferPhase.completed) {
      _maybeStartFinishTimer();
    }
  }

  bool _resolveAutoFinish() {
    final override = widget.autoFinish;
    if (override != null) {
      return override;
    }
    try {
      return ref.read(settingsProvider).autoFinish;
    } catch (_) {
      return false;
    }
  }

  void _onSessionChanged() {
    final phase = _session?.value.phase;
    if (phase == WanTransferPhase.completed) {
      _maybeStartFinishTimer();
    } else if (_finishTimer != null) {
      _finishTimer?.cancel();
      _finishTimer = null;
    }
  }

  void _maybeStartFinishTimer() {
    if (_finishTimer != null || !_autoFinishEnabled || !mounted) {
      return;
    }
    _finishCounter = 3;
    _finishTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      final phase = _session?.value.phase;
      if (phase != WanTransferPhase.completed) {
        timer.cancel();
        _finishTimer = null;
        return;
      }
      if (_finishCounter <= 1) {
        timer.cancel();
        _finishTimer = null;
        _close();
      } else {
        setState(() {
          _finishCounter--;
        });
      }
    });
  }

  @override
  void dispose() {
    _finishTimer?.cancel();
    _finishTimer = null;
    _session?.removeListener(_onSessionChanged);
    _service?.clearVisibleSession(widget.sessionId);
    if (_dismissOnDispose) {
      _service?.dismiss(widget.sessionId);
    }
    super.dispose();
  }

  /// Closes a finished session and removes it from the registry once unmounted.
  void _close() {
    if (!mounted) {
      return;
    }
    _finishTimer?.cancel();
    _finishTimer = null;
    _dismissOnDispose = true;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) {
      // Another route/dialog was pushed above us (e.g. while the auto-finish
      // countdown was running): remove only this page, never the top route.
      Navigator.of(context).removeRoute(route);
    } else {
      Navigator.of(context).pop();
    }
  }

  void _runInBackground() {
    if (!mounted) {
      return;
    }
    Navigator.of(context).pop();
  }

  String? _resolveDestination() {
    try {
      return ref.read(settingsProvider).destination;
    } catch (_) {
      // Widget tests and early startup may not provide settingsProvider.
      return null;
    }
  }

  Future<void> _openDownloadFolder() async {
    await openDownloadFolderWithFeedback(context, destination: _resolveDestination());
  }

  Future<void> _confirmCancel() async {
    final session = _session;
    if (session == null || session.isTerminal) {
      return;
    }
    final isSend = session.value.isSend;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final colorScheme = Theme.of(dialogContext).colorScheme;
        return AlertDialog(
          title: Text(isSend ? '取消发送？' : '取消接收？'),
          content: Text(isSend ? '传输将立即停止，对方会收到取消通知。' : '接收将立即停止，未完成的文件会被清理。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('继续传输'),
            ),
            TextButton(
              style: TextButton.styleFrom(foregroundColor: colorScheme.error),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(isSend ? '取消发送' : '取消接收'),
            ),
          ],
        );
      },
    );
    if (confirmed == true) {
      session.cancel();
    }
  }

  Future<void> _handleBack() async {
    final session = _session;
    if (session == null || session.isTerminal) {
      _close();
      return;
    }
    final isSend = session.value.isSend;
    final action = await showDialog<_BackAction>(
      context: context,
      builder: (dialogContext) {
        final colorScheme = Theme.of(dialogContext).colorScheme;
        return AlertDialog(
          title: const Text('传输仍在进行'),
          content: Text(isSend ? '可以让传输在后台继续，或取消本次发送。' : '可以让接收在后台继续，或取消本次接收。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(_BackAction.resume),
              child: const Text('继续传输'),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(_BackAction.background),
              child: const Text('后台运行'),
            ),
            TextButton(
              style: TextButton.styleFrom(foregroundColor: colorScheme.error),
              onPressed: () => Navigator.of(dialogContext).pop(_BackAction.cancel),
              child: Text(isSend ? '取消发送' : '取消接收'),
            ),
          ],
        );
      },
    );
    if (!mounted) {
      return;
    }
    switch (action) {
      case _BackAction.background:
        _runInBackground();
      case _BackAction.cancel:
        session.cancel();
      case _BackAction.resume:
      case null:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    if (session == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('WAN 传输')),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.info_outline, size: 40),
                const SizedBox(height: 12),
                Text(
                  '传输会话已结束',
                  style: Theme.of(context).textTheme.titleMedium,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                FilledButton.tonal(
                  onPressed: () => Navigator.of(context).maybePop(),
                  child: const Text('关闭'),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return ValueListenableBuilder<WanTransferState>(
      valueListenable: session,
      builder: (context, state, _) {
        return PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) {
              return;
            }
            unawaited(_handleBack());
          },
          child: Scaffold(
            appBar: AppBar(
              title: Text(
                state.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            body: SafeArea(
              top: false,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  return Column(
                    children: [
                      Expanded(
                        child: ListView(
                          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                          children: [
                            _buildHeader(context, state),
                            const SizedBox(height: 16),
                            for (final file in state.files) _WanFileCard(file: file, state: state),
                          ],
                        ),
                      ),
                      ConstrainedBox(
                        constraints: BoxConstraints(maxHeight: constraints.maxHeight * 0.6),
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                          child: _buildSummaryCard(context, state),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildHeader(BuildContext context, WanTransferState state) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final textTheme = theme.textTheme;
    final routeLabel = state.routeLabel;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (routeLabel != null)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                decoration: BoxDecoration(
                  color: colorScheme.secondaryContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  routeLabel,
                  style: textTheme.labelMedium?.copyWith(color: colorScheme.onSecondaryContainer),
                ),
              ),
            Text(
              state.isSend ? '发送给 ${state.peerAlias}' : '来自 ${state.peerAlias}',
              style: textTheme.titleMedium?.copyWith(color: colorScheme.onSurface),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          '频道：${state.channelName}',
          style: textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
        ),
      ],
    );
  }

  Widget _buildSummaryCard(BuildContext context, WanTransferState state) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final textTheme = theme.textTheme;
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    final metaStyle = textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant);

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildStatusHeader(context, state),
            const SizedBox(height: 12),
            _buildProgressBar(context, state),
            const SizedBox(height: 8),
            Text(state.statsText, style: metaStyle),
            if (_advanced) ...[
              const SizedBox(height: 12),
              Text('文件：${state.completedFileCount} / ${state.files.length}', style: metaStyle),
              Text('频道：${state.channelName}', style: metaStyle),
              Text('路由：${state.routeLabel ?? '自动选择'}', style: metaStyle),
              Text(
                '${state.isSend ? '已发送' : '已接收'}：${state.transferredBytes.asReadableFileSize} / ${state.totalBytes.asReadableFileSize}',
                style: metaStyle,
              ),
              const SizedBox(height: 8),
              for (final file in state.files)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '${file.name} · ${wanFilePhaseLabel(file.phase)}${file.errorText != null ? '：${file.errorText}' : ''}',
                    style: metaStyle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            const SizedBox(height: 8),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                TextButton.icon(
                  style: TextButton.styleFrom(foregroundColor: colorScheme.onSurface),
                  onPressed: () => setState(() => _advanced = !_advanced),
                  icon: AnimatedRotation(
                    turns: _advanced ? 0.5 : 0,
                    duration: disableAnimations ? Duration.zero : const Duration(milliseconds: 200),
                    curve: Curves.easeOut,
                    child: const Icon(Icons.expand_more),
                  ),
                  label: Text(_advanced ? '收起' : '高级'),
                ),
                ..._buildActions(context, state),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStatusHeader(BuildContext context, WanTransferState state) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    if (state.phase == WanTransferPhase.failed) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: colorScheme.errorContainer,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ExcludeSemantics(child: Icon(Icons.error_outline, color: colorScheme.onErrorContainer, size: 24)),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                state.statusText,
                style: textTheme.titleMedium?.copyWith(color: colorScheme.onErrorContainer),
              ),
            ),
          ],
        ),
      );
    }
    if (state.phase == WanTransferPhase.completed) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: colorScheme.primaryContainer,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ExcludeSemantics(child: Icon(Icons.check_circle_outline, color: colorScheme.onPrimaryContainer, size: 24)),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                state.statusText,
                style: textTheme.titleMedium?.copyWith(color: colorScheme.onPrimaryContainer),
              ),
            ),
          ],
        ),
      );
    }
    return Text(
      state.statusText,
      style: textTheme.titleMedium?.copyWith(color: colorScheme.onSurface),
    );
  }

  Widget _buildProgressBar(BuildContext context, WanTransferState state) {
    final colorScheme = Theme.of(context).colorScheme;
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    final color = state.phase == WanTransferPhase.failed ? colorScheme.error : colorScheme.primary;
    final semanticsLabel = state.isSend ? '发送进度' : '接收进度';

    Widget bar(double? value) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: LinearProgressIndicator(
          value: value,
          minHeight: 8,
          backgroundColor: colorScheme.surfaceContainerHighest,
          color: color,
        ),
      );
    }

    if (state.isIndeterminate) {
      return Semantics(
        container: true,
        label: semanticsLabel,
        child: ExcludeSemantics(child: bar(null)),
      );
    }
    return Semantics(
      container: true,
      label: semanticsLabel,
      value: '${state.progressPercent}%',
      child: ExcludeSemantics(
        child: TweenAnimationBuilder<double>(
          tween: Tween<double>(begin: 0, end: state.progress),
          duration: disableAnimations ? Duration.zero : const Duration(milliseconds: 200),
          curve: Curves.easeOut,
          builder: (context, value, _) => bar(value.clamp(0.0, 1.0)),
        ),
      ),
    );
  }

  List<Widget> _buildActions(BuildContext context, WanTransferState state) {
    final colorScheme = Theme.of(context).colorScheme;
    if (!state.isActive) {
      if (state.phase == WanTransferPhase.completed) {
        final label = _finishTimer != null ? '完成 ($_finishCounter)' : '完成';
        return [
          if (!state.isSend)
            OutlinedButton.icon(
              onPressed: _openDownloadFolder,
              icon: const Icon(Icons.folder_open),
              label: const Text('打开下载文件夹'),
            ),
          FilledButton.icon(
            onPressed: _close,
            icon: const Icon(Icons.check),
            label: Text(label),
          ),
        ];
      }
      return [
        FilledButton.tonal(
          onPressed: _close,
          child: const Text('关闭'),
        ),
      ];
    }
    final cancelLabel = state.isSend ? '取消发送' : '取消接收';
    return [
      OutlinedButton(
        style: OutlinedButton.styleFrom(foregroundColor: colorScheme.error),
        onPressed: state.canCancel ? _confirmCancel : null,
        child: Text(cancelLabel),
      ),
      FilledButton.tonal(
        onPressed: _runInBackground,
        child: const Text('后台运行'),
      ),
    ];
  }
}

class _WanFileCard extends StatelessWidget {
  final WanTransferFileState file;
  final WanTransferState state;

  const _WanFileCard({required this.file, required this.state});

  String get _statusLabel {
    if (file.phase == WanFilePhase.transferring) {
      return '传输中 ${(file.progress * 100).round()}%';
    }
    return wanFilePhaseLabel(file.phase);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final textTheme = theme.textTheme;
    final canOpen = !state.isSend && file.phase == WanFilePhase.completed && file.savedPath != null;
    final semanticsLabel = '${file.name}，${file.size.asReadableFileSize}，${_statusLabel.replaceAll('传输中 ', '')}';

    final content = Padding(
      padding: const EdgeInsets.all(12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SmartFileThumbnail(
            bytes: file.thumbnail,
            asset: null,
            path: file.savedPath ?? file.sourcePath,
            fileType: file.fileType,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  file.name,
                  style: textTheme.titleSmall?.copyWith(color: colorScheme.onSurface),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 4),
                Text(
                  file.size.asReadableFileSize,
                  style: textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                ),
                const SizedBox(height: 8),
                _buildPhase(context),
              ],
            ),
          ),
          if (canOpen)
            ExcludeSemantics(
              child: Icon(Icons.chevron_right, color: colorScheme.onSurfaceVariant),
            ),
        ],
      ),
    );

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      clipBehavior: Clip.antiAlias,
      child: Semantics(
        container: true,
        button: canOpen,
        label: semanticsLabel,
        onTap: canOpen ? () => openFile(context, file.fileType, file.savedPath!) : null,
        child: ExcludeSemantics(
          child: canOpen
              ? InkWell(
                  onTap: () => openFile(context, file.fileType, file.savedPath!),
                  child: content,
                )
              : content,
        ),
      ),
    );
  }

  Widget _buildPhase(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    if (file.phase == WanFilePhase.transferring) {
      final percent = (file.progress * 100).round().clamp(0, 100);
      return Row(
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: file.size > 0 ? file.progress : null,
                minHeight: 4,
                backgroundColor: colorScheme.surfaceContainerHighest,
                color: colorScheme.primary,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            '$percent%',
            style: textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
          ),
        ],
      );
    }

    final IconData icon;
    final Color color;
    switch (file.phase) {
      case WanFilePhase.queued:
        icon = Icons.schedule;
        color = colorScheme.onSurfaceVariant;
      case WanFilePhase.completed:
        icon = Icons.check_circle_outline;
        color = colorScheme.primary;
      case WanFilePhase.failed:
        icon = Icons.error_outline;
        color = colorScheme.error;
      case WanFilePhase.skipped:
        icon = Icons.remove_circle_outline;
        color = colorScheme.onSurfaceVariant;
      case WanFilePhase.transferring:
        icon = Icons.sync;
        color = colorScheme.primary;
    }
    return Row(
      children: [
        Icon(icon, size: 16, color: color),
        const SizedBox(width: 4),
        Expanded(
          child: Text(
            wanFilePhaseLabel(file.phase),
            style: textTheme.bodySmall?.copyWith(color: color),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}
