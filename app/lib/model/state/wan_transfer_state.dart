import 'dart:typed_data';

import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';

enum WanTransferDirection { send, receive }

enum WanTransferPhase {
  preparing,
  waitingAccept,
  connecting,
  transferring,
  verifying,
  completed,
  failed,
  cancelled,
}

enum WanFilePhase { queued, transferring, completed, failed, skipped }

/// Formats remaining transfer time for the WAN progress UI, e.g. `0:02`.
String formatWanEta(int totalSeconds) {
  final seconds = totalSeconds < 0 ? 0 : totalSeconds;
  final hours = seconds ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  final rest = seconds % 60;
  final mm = minutes.toString().padLeft(2, '0');
  final ss = rest.toString().padLeft(2, '0');
  return hours > 0 ? '$hours:$mm:$ss' : '$minutes:$ss';
}

class WanTransferFileState {
  final String id;
  final String name;
  final int size;
  final int transferredBytes;
  final WanFilePhase phase;
  final String? errorText;
  final FileType fileType;
  final Uint8List? thumbnail;

  /// Original local path on the sending side (may be a `content://` URI).
  final String? sourcePath;

  /// Location of a saved file on the receiving side.
  final String? savedPath;

  const WanTransferFileState({
    required this.id,
    required this.name,
    required this.size,
    this.transferredBytes = 0,
    this.phase = WanFilePhase.queued,
    this.errorText,
    this.fileType = FileType.other,
    this.thumbnail,
    this.sourcePath,
    this.savedPath,
  });

  double get progress {
    if (size > 0) {
      return (transferredBytes / size).clamp(0.0, 1.0);
    }
    return phase == WanFilePhase.completed ? 1.0 : 0.0;
  }

  WanTransferFileState copyWith({
    String? name,
    int? transferredBytes,
    WanFilePhase? phase,
    String? errorText,
    String? savedPath,
  }) {
    return WanTransferFileState(
      id: id,
      name: name ?? this.name,
      size: size,
      transferredBytes: transferredBytes ?? this.transferredBytes,
      phase: phase ?? this.phase,
      errorText: errorText ?? this.errorText,
      fileType: fileType,
      thumbnail: thumbnail,
      sourcePath: sourcePath,
      savedPath: savedPath ?? this.savedPath,
    );
  }
}

String wanFilePhaseLabel(WanFilePhase phase) {
  switch (phase) {
    case WanFilePhase.queued:
      return '等待中';
    case WanFilePhase.transferring:
      return '传输中';
    case WanFilePhase.completed:
      return '已完成';
    case WanFilePhase.failed:
      return '失败';
    case WanFilePhase.skipped:
      return '已跳过';
  }
}

class WanTransferState {
  final String sessionId;
  final WanTransferDirection direction;
  final String peerAlias;
  final String channelName;

  /// 服务器直传 / P2P 直连 / TURN 中继 / 加密信令托底
  final String? routeLabel;
  final WanTransferPhase phase;
  final List<WanTransferFileState> files;
  final int totalBytes;
  final int transferredBytes;
  final int? speedBytesPerSec;
  final int? etaSeconds;
  final String? errorText;
  final bool canCancel;
  final int? startedAtMs;
  final int? endedAtMs;

  const WanTransferState({
    required this.sessionId,
    required this.direction,
    required this.peerAlias,
    required this.channelName,
    this.routeLabel,
    required this.phase,
    required this.files,
    required this.totalBytes,
    required this.transferredBytes,
    this.speedBytesPerSec,
    this.etaSeconds,
    this.errorText,
    this.canCancel = true,
    this.startedAtMs,
    this.endedAtMs,
  });

  bool get isSend => direction == WanTransferDirection.send;

  bool get isTerminal => phase == WanTransferPhase.completed || phase == WanTransferPhase.failed || phase == WanTransferPhase.cancelled;

  bool get isActive => !isTerminal;

  /// Phases without a meaningful percentage show an indeterminate bar.
  bool get isIndeterminate => phase == WanTransferPhase.preparing || phase == WanTransferPhase.waitingAccept || phase == WanTransferPhase.connecting;

  double get progress {
    if (phase == WanTransferPhase.completed || phase == WanTransferPhase.verifying) {
      return 1.0;
    }
    if (totalBytes <= 0) {
      return 0.0;
    }
    final value = transferredBytes / totalBytes;
    if (value.isNaN || value.isInfinite) {
      return 0.0;
    }
    return value.clamp(0.0, 1.0);
  }

  int get progressPercent => (progress * 100).round().clamp(0, 100);

  WanTransferFileState? get currentFile {
    for (final file in files) {
      if (file.phase == WanFilePhase.transferring) {
        return file;
      }
    }
    return null;
  }

  int get completedFileCount => files.where((f) => f.phase == WanFilePhase.completed).length;

  String get title {
    switch (phase) {
      case WanTransferPhase.completed:
        return isSend ? '发送完成' : '文件接收完成';
      case WanTransferPhase.failed:
        return isSend ? '发送失败' : '文件接收失败';
      case WanTransferPhase.cancelled:
        return isSend ? '已取消发送' : (errorText ?? '已取消接收');
      default:
        return isSend ? '正在发送文件' : '正在接收文件';
    }
  }

  String get statusText {
    final verb = isSend ? '正在发送' : '正在接收';
    switch (phase) {
      case WanTransferPhase.preparing:
        return '正在准备文件…';
      case WanTransferPhase.waitingAccept:
        return '正在等待对方确认接收…';
      case WanTransferPhase.connecting:
        return '正在建立 P2P 连接…';
      case WanTransferPhase.transferring:
        final file = currentFile;
        return file == null ? '$verb文件…' : '$verb：${file.name}';
      case WanTransferPhase.verifying:
        return isSend ? '正在确认对方接收完成…' : '正在确认接收完成…';
      case WanTransferPhase.completed:
        return isSend ? '发送完成' : '文件接收完成';
      case WanTransferPhase.failed:
        final prefix = isSend ? '发送失败' : '文件接收失败';
        return '$prefix：${errorText ?? '未知错误'}';
      case WanTransferPhase.cancelled:
        return errorText ?? (isSend ? '已取消发送' : '已取消接收');
    }
  }

  /// Short text used by the floating pill's first line.
  String get pillHeadline {
    if (phase == WanTransferPhase.transferring) {
      return statusText;
    }
    switch (phase) {
      case WanTransferPhase.preparing:
        return isSend ? '正在准备发送…' : '正在准备接收…';
      case WanTransferPhase.waitingAccept:
        return '正在等待对方确认…';
      case WanTransferPhase.connecting:
        return '正在建立 P2P 连接…';
      case WanTransferPhase.verifying:
        return isSend ? '正在确认发送完成…' : '正在确认接收完成…';
      default:
        return statusText;
    }
  }

  /// Text for completion/failure snackbars shown outside the progress page.
  String get resultSnackText {
    switch (phase) {
      case WanTransferPhase.completed:
        return isSend ? '发送完成' : '文件接收完成';
      case WanTransferPhase.failed:
        final prefix = isSend ? '发送失败' : '文件接收失败';
        return '$prefix：${errorText ?? '未知错误'}';
      case WanTransferPhase.cancelled:
        return errorText ?? (isSend ? '已取消发送' : '已取消接收');
      default:
        return statusText;
    }
  }

  String get statsText {
    final base = '${transferredBytes.asReadableFileSize} / ${totalBytes.asReadableFileSize}';
    final parts = <String>[base];
    final speed = speedBytesPerSec;
    if (speed != null && speed > 0) {
      parts.add('${speed.asReadableFileSize}/s');
      final eta = etaSeconds;
      if (eta != null && phase == WanTransferPhase.transferring) {
        parts.add('剩余 ${formatWanEta(eta)}');
      }
    }
    return parts.join(' · ');
  }

  WanTransferState copyWith({
    String? routeLabel,
    bool clearRouteLabel = false,
    WanTransferPhase? phase,
    List<WanTransferFileState>? files,
    int? totalBytes,
    int? transferredBytes,
    int? speedBytesPerSec,
    bool clearSpeed = false,
    int? etaSeconds,
    bool clearEta = false,
    String? errorText,
    bool clearError = false,
    bool? canCancel,
    int? endedAtMs,
  }) {
    return WanTransferState(
      sessionId: sessionId,
      direction: direction,
      peerAlias: peerAlias,
      channelName: channelName,
      routeLabel: clearRouteLabel ? null : (routeLabel ?? this.routeLabel),
      phase: phase ?? this.phase,
      files: files ?? this.files,
      totalBytes: totalBytes ?? this.totalBytes,
      transferredBytes: transferredBytes ?? this.transferredBytes,
      speedBytesPerSec: clearSpeed ? null : (speedBytesPerSec ?? this.speedBytesPerSec),
      etaSeconds: clearEta ? null : (etaSeconds ?? this.etaSeconds),
      errorText: clearError ? null : (errorText ?? this.errorText),
      canCancel: canCancel ?? this.canCancel,
      startedAtMs: startedAtMs,
      endedAtMs: endedAtMs ?? this.endedAtMs,
    );
  }
}
