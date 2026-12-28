import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/network/webrtc/file_fallback_service.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/rust/api/model.dart' as rust_model;
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';
import 'package:localsend_isolates/util/transfer_notification.dart';
import 'package:mime/mime.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:uuid/uuid.dart';

const _uuid = Uuid();
const _sendChunkSize = 64 * 1024; // 64 KiB

/// Formats remaining transfer time in concise Chinese for WebRTC progress display.
String formatWebRtcEta(int remainingSeconds) {
  if (remainingSeconds < 60) {
    return '剩余 $remainingSeconds 秒';
  }
  if (remainingSeconds < 3600) {
    final m = remainingSeconds ~/ 60;
    final s = remainingSeconds % 60;
    return s == 0 ? '剩余 $m 分' : '剩余 $m 分 $s 秒';
  }
  final h = remainingSeconds ~/ 3600;
  final m = (remainingSeconds % 3600) ~/ 60;
  return '剩余 $h 小时 $m 分';
}

/// Formats transferred bytes, optional speed, and ETA for WebRTC progress UI.
String formatWebRtcTransferStats({
  required int sentBytes,
  required int totalBytes,
  int? speedBytesPerSec,
}) {
  final base = '${sentBytes.asReadableFileSize} / ${totalBytes.asReadableFileSize}';
  if (speedBytesPerSec == null || speedBytesPerSec <= 0) {
    return base;
  }
  final speedText = '${speedBytesPerSec.asReadableFileSize}/s';
  final remainingBytes = (totalBytes - sentBytes).clamp(0, totalBytes);
  if (remainingBytes == 0) {
    return '$base · $speedText';
  }
  final etaSeconds = remainingBytes ~/ speedBytesPerSec;
  return '$base · $speedText · ${formatWebRtcEta(etaSeconds)}';
}

/// Quickly probes whether [device]'s cached LAN IP:port is currently reachable
/// via TCP so dual-homed (LAN + signaling) transfers fall back to WebRTC/MQTT
/// instead of failing with `No route to host` when switching to 5G or hotspots.
Future<bool> isDeviceLanReachable(
  Device device, {
  Duration timeout = const Duration(milliseconds: 800),
}) async {
  final ip = device.ip;
  if (ip == null || ip.isEmpty || device.port <= 0) {
    return false;
  }
  try {
    final host = InternetAddress.tryParse(ip) ?? ip;
    final socket = await Socket.connect(host, device.port, timeout: timeout);
    socket.destroy();
    return true;
  } catch (_) {
    return false;
  }
}

/// Sends [files] to a remote [target] discovered on a signaling channel using WebRTC.
Future<void> sendFilesViaWebRTC({
  required BuildContext context,
  required Ref ref,
  required Device target,
  required List<CrossFile> files,
}) async {
  final signalingChannel = target.channels.whereType<SignalingChannel>().firstOrNull;
  if (signalingChannel == null || target.signalingId == null) {
    if (context.mounted) {
      context.showSnackBar('未找到该设备的公网频道信息');
    }
    return;
  }

  final channels = ref.read(channelsProvider);
  final channelConfig = channels.firstWhereOrNull((c) => c.id == signalingChannel.channelConfigId);
  final signalingState = ref.read(signalingProvider);
  final connection = signalingState.connections[signalingChannel.channelConfigId];
  final privateKey = signalingState.webrtcPrivateKey;

  if (channelConfig == null || connection == null || privateKey == null || privateKey.isEmpty) {
    if (context.mounted) {
      context.showSnackBar('频道当前未连接，请稍后重试');
    }
    return;
  }

  // WAN traffic protection: warn before sending large payloads that might fall back to TURN relay.
  final totalBytes = files.fold<int>(0, (sum, f) => sum + f.size);
  final warnMb = ref.read(persistenceProvider).getWanRelayWarnMb();
  if (warnMb > 0 && totalBytes >= warnMb * 1024 * 1024) {
    if (!context.mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('外网传输流量提醒'),
        content: Text(
          channelConfig.transport == 'mqtt'
              ? '即将通过免服务器频道「${channelConfig.name}」向「${target.alias}」发送 ${totalBytes.asReadableFileSize}。\n\n'
                    '文件优先尝试 P2P 点对点直连；若打洞失败，仅 2MB 以内小文件会通过加密信令托底发送。是否继续？'
              : '即将通过频道「${channelConfig.name}」向「${target.alias}」发送 ${totalBytes.asReadableFileSize}。\n\n'
                    '系统会优先尝试 P2P 直连；若打洞失败回落到 TURN 中继，将消耗服务器每月流量额度（提醒阈值：${warnMb}MB）。是否继续？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('继续发送'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) {
      return;
    }
  }

  final fileMap = <String, CrossFile>{};
  final rustFiles = <rust_model.FileDto>[];
  for (final file in files) {
    final id = _uuid.v4();
    fileMap[id] = file;
    final mimeType = lookupMimeType(file.name) ?? 'application/octet-stream';
    rustFiles.add(
      rust_model.FileDto(
        id: id,
        fileName: file.name,
        size: BigInt.from(file.size),
        fileType: mimeType,
        sha256: null,
        preview: null,
        metadata: null,
      ),
    );
  }

  final session = _WebRTCSendSession(
    const _WebRTCSendUiState(
      label: '正在建立 P2P 连接...',
      progress: 0,
      done: false,
    ),
  );

  unawaited(
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => _WebRTCSendProgressDialog(
        targetAlias: target.alias,
        channelName: channelConfig.name,
        session: session,
      ),
    ).whenComplete(session.markDialogClosed),
  );

  unawaited(
    _runSendFlow(
      ref: ref,
      connection: connection,
      channelConfig: channelConfig,
      targetSignalingId: target.signalingId!,
      privateKey: privateKey,
      rustFiles: rustFiles,
      fileMap: fileMap,
      totalBytes: totalBytes,
      session: session,
    ),
  );
}

Future<void> _runSendFlow({
  required Ref ref,
  required LsSignalingConnection connection,
  required ChannelConfig channelConfig,
  required String targetSignalingId,
  required String privateKey,
  required List<rust_model.FileDto> rustFiles,
  required Map<String, CrossFile> fileMap,
  required int totalBytes,
  required _WebRTCSendSession session,
}) async {
  StreamSubscription<RTCStatus>? statusSub;
  StreamSubscription<RTCFileError>? errorSub;
  final notificationSessionId = 'webrtc-send-${_uuid.v4()}';
  var notificationStarted = false;
  int? transferStartMs;
  var lastUiUpdate = DateTime.fromMillisecondsSinceEpoch(0);
  var p2pEstablished = false;
  var declinedOrPinFailed = false;
  var fallbackTriggered = false;
  final statusDone = Completer<void>();
  String? lastStatusError;

  Future<void> trySmallFileFallbackOrFail(String reason) async {
    if (fallbackTriggered || session.cancelled || session.isDone) {
      return;
    }
    fallbackTriggered = true;
    if (totalBytes <= maxSignalingFileFallbackBytes) {
      session.updateWith(label: 'P2P 直连失败，正在通过加密信令托底发送 (≤2MB)...', progress: 0);
      try {
        final e2eKey = ref.read(signalingProvider).channelE2eKeys[channelConfig.id];
        await ref
            .read(fileFallbackProvider)
            .sendFilesViaSignalingFallback(
              connection: connection,
              channelConfig: channelConfig,
              e2eKey: e2eKey,
              targetSignalingId: targetSignalingId,
              files: fileMap.values.toList(),
              onProgress: (fileName, sent, total) {
                session.updateWith(
                  label: '信令托底发送：$fileName',
                  progress: (sent / (total > 0 ? total : 1)).clamp(0.0, 1.0),
                  statsText: formatWebRtcTransferStats(sentBytes: sent, totalBytes: total),
                );
              },
              isCancelled: () => session.cancelled,
            );
        if (!session.cancelled && !session.isDone) {
          session.update(
            _WebRTCSendUiState(
              label: '发送完成（加密信令托底）',
              progress: 1,
              done: true,
              statsText: formatWebRtcTransferStats(sentBytes: totalBytes, totalBytes: totalBytes),
            ),
          );
        }
      } catch (fallbackErr) {
        if (!session.cancelled && !session.isDone) {
          session.update(
            _WebRTCSendUiState(
              label: 'P2P 与信令托底均失败：$fallbackErr',
              progress: session.currentProgress,
              done: true,
              isError: true,
            ),
          );
        }
      }
    } else {
      session.update(
        _WebRTCSendUiState(
          label:
              'P2P 打洞/中继失败（$reason），文件超过 2MB 托底上限。'
              '建议同 Wi-Fi 局域网直连；若使用自建 TURN，请确认 UDP 3478、UDP 49152-49352 与 external-ip 配置正确，且频道已填入 TURN 凭据。',
          progress: session.currentProgress,
          done: true,
          isError: true,
        ),
      );
    }
  }

  void updateTransferProgress(String fileName, int sentBytes, int denom, {bool force = false}) {
    final now = DateTime.now();
    if (notificationStarted && TransferNotification.shouldUpdate) {
      try {
        TransferNotification.update(
          sessionId: notificationSessionId,
          currentBytes: sentBytes,
          totalBytes: denom,
          startTime: transferStartMs,
          endTime: null,
        );
      } catch (_) {}
    }
    if (!force && now.difference(lastUiUpdate) < const Duration(milliseconds: 150)) {
      return;
    }
    lastUiUpdate = now;
    final elapsedMs = now.millisecondsSinceEpoch - (transferStartMs ?? now.millisecondsSinceEpoch);
    final int? speed = (elapsedMs >= 300 && sentBytes >= _sendChunkSize) ? (1000 * sentBytes) ~/ elapsedMs : null;
    session.updateWith(
      label: '正在发送：$fileName',
      progress: (sentBytes / denom).clamp(0.0, 1.0),
      statsText: formatWebRtcTransferStats(
        sentBytes: sentBytes,
        totalBytes: denom,
        speedBytesPerSec: speed,
      ),
    );
  }

  try {
    final controller = await connection.sendOffer(
      iceServers: channelConfig.toIceServers(),
      target: UuidValue.fromString(targetSignalingId),
      privateKey: privateKey,
      files: rustFiles,
    );

    if (session.cancelled) {
      return;
    }

    statusSub = controller.listenStatus().listen(
      (status) {
        if (session.cancelled) {
          return;
        }
        switch (status) {
          case RTCStatus_SdpExchanged():
            session.updateWith(label: '已交换连接信息，正在打洞/中继...');
          case RTCStatus_Connected():
            p2pEstablished = true;
            session.updateWith(label: '已连接，等待对方确认接收...');
          case RTCStatus_PinRequired():
            session.updateWith(label: '需要验证 PIN...');
          case RTCStatus_TooManyAttempts():
            declinedOrPinFailed = true;
            session.update(const _WebRTCSendUiState(label: 'PIN 错误次数过多', progress: 0, done: true, isError: true));
          case RTCStatus_Declined():
            declinedOrPinFailed = true;
            session.update(const _WebRTCSendUiState(label: '对方已拒绝接收', progress: 0, done: true));
          case RTCStatus_Sending():
            p2pEstablished = true;
            session.updateWith(label: '正在发送文件...');
          case RTCStatus_Finished():
            session.update(const _WebRTCSendUiState(label: '发送完成', progress: 1, done: true));
          case RTCStatus_Error(field0: final err):
            lastStatusError = err;
            if (!p2pEstablished && !declinedOrPinFailed) {
              unawaited(trySmallFileFallbackOrFail(err));
            } else {
              session.update(_WebRTCSendUiState(label: '传输失败：$err', progress: session.currentProgress, done: true, isError: true));
            }
        }
      },
      onDone: () {
        if (!statusDone.isCompleted) {
          statusDone.complete();
        }
      },
      onError: (Object _) {
        if (!statusDone.isCompleted) {
          statusDone.complete();
        }
      },
    );

    errorSub = controller.listenError().listen((fileError) {
      if (session.cancelled) {
        return;
      }
      session.update(
        _WebRTCSendUiState(
          label: '文件传输错误：${fileError.error}',
          progress: session.currentProgress,
          done: true,
          isError: true,
        ),
      );
    });

    final selectedIds = await controller.listenSelectedFiles();
    if (session.cancelled || fallbackTriggered) {
      return;
    }
    p2pEstablished = true;
    if (selectedIds.isEmpty) {
      session.update(const _WebRTCSendUiState(label: '对方未选择任何文件', progress: 0, done: true));
      return;
    }

    final expectedTotal = selectedIds.fold<int>(0, (sum, id) => sum + (fileMap[id]?.size ?? 0));
    final denom = expectedTotal > 0 ? expectedTotal : (totalBytes > 0 ? totalBytes : 1);
    var sentBytes = 0;

    try {
      TransferNotification.start(sessionId: notificationSessionId, receiving: false);
      notificationStarted = true;
    } catch (_) {}
    transferStartMs = DateTime.now().millisecondsSinceEpoch;

    for (final fileId in selectedIds) {
      if (session.cancelled) {
        return;
      }
      final crossFile = fileMap[fileId];
      if (crossFile == null) {
        continue;
      }

      updateTransferProgress(crossFile.name, sentBytes, denom, force: true);
      final sender = await controller.sendFile(fileId: fileId);

      final bytes = crossFile.bytes;
      if (bytes != null) {
        final byteBuffer = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
        for (var offset = 0; offset < byteBuffer.length; offset += _sendChunkSize) {
          if (session.cancelled) {
            return;
          }
          final end = (offset + _sendChunkSize < byteBuffer.length) ? offset + _sendChunkSize : byteBuffer.length;
          await sender.send(data: Uint8List.sublistView(byteBuffer, offset, end));
          sentBytes += end - offset;
          updateTransferProgress(crossFile.name, sentBytes, denom);
        }
      } else if (crossFile.path != null) {
        final file = File(crossFile.path!);
        await for (final chunk in file.openRead()) {
          if (session.cancelled) {
            return;
          }
          await sender.send(data: chunk);
          sentBytes += chunk.length;
          updateTransferProgress(crossFile.name, sentBytes, denom);
        }
      }
    }

    if (!session.cancelled && !session.isDone) {
      final elapsedMs = DateTime.now().millisecondsSinceEpoch - (transferStartMs);
      final int? avgSpeed = elapsedMs > 0 && sentBytes >= _sendChunkSize ? (1000 * sentBytes) ~/ elapsedMs : null;
      session.update(
        _WebRTCSendUiState(
          label: '发送完成',
          progress: 1,
          done: true,
          statsText: formatWebRtcTransferStats(
            sentBytes: sentBytes,
            totalBytes: denom,
            speedBytesPerSec: avgSpeed,
          ),
        ),
      );
    }
  } catch (e) {
    if (!statusDone.isCompleted && !fallbackTriggered && !session.cancelled && !session.isDone) {
      await statusDone.future.timeout(const Duration(milliseconds: 250), onTimeout: () {});
    }
    if (!session.cancelled && !session.isDone && !fallbackTriggered) {
      final errorText = lastStatusError ?? e.toString();
      if (!p2pEstablished && !declinedOrPinFailed) {
        await trySmallFileFallbackOrFail(errorText);
      } else {
        session.update(
          _WebRTCSendUiState(
            label: '发送失败：$errorText',
            progress: session.currentProgress,
            done: true,
            isError: true,
          ),
        );
      }
    }
  } finally {
    if (notificationStarted) {
      try {
        TransferNotification.stop(notificationSessionId);
      } catch (_) {}
    }
    await statusSub?.cancel();
    await errorSub?.cancel();
    session.markFlowDone();
  }
}

class _WebRTCSendSession {
  final ValueNotifier<_WebRTCSendUiState> notifier;
  bool _cancelled = false;
  bool _dialogClosed = false;
  bool _flowDone = false;
  bool _disposed = false;

  _WebRTCSendSession(_WebRTCSendUiState initial) : notifier = ValueNotifier(initial);

  bool get cancelled => _cancelled;
  bool get isDone => _disposed || notifier.value.done;
  double get currentProgress => _disposed ? 0 : notifier.value.progress;

  void update(_WebRTCSendUiState next) {
    if (_disposed) {
      return;
    }
    notifier.value = next;
  }

  void updateWith({
    String? label,
    double? progress,
    bool? done,
    bool? isError,
    String? statsText,
  }) {
    if (_disposed) {
      return;
    }
    notifier.value = notifier.value.copyWith(
      label: label,
      progress: progress,
      done: done,
      isError: isError,
      statsText: statsText,
    );
  }

  void cancel() {
    if (_cancelled) {
      return;
    }
    _cancelled = true;
    if (!_disposed) {
      notifier.value = _WebRTCSendUiState(
        label: '已取消发送',
        progress: notifier.value.progress,
        done: true,
      );
    }
  }

  void markDialogClosed() {
    _dialogClosed = true;
    _maybeDispose();
  }

  void markFlowDone() {
    _flowDone = true;
    _maybeDispose();
  }

  void _maybeDispose() {
    if (!_disposed && _dialogClosed && _flowDone) {
      _disposed = true;
      notifier.dispose();
    }
  }
}

class _WebRTCSendUiState {
  final String label;
  final double progress;
  final bool done;
  final bool isError;
  final String? statsText;

  const _WebRTCSendUiState({
    required this.label,
    required this.progress,
    required this.done,
    this.isError = false,
    this.statsText,
  });

  _WebRTCSendUiState copyWith({
    String? label,
    double? progress,
    bool? done,
    bool? isError,
    String? statsText,
  }) {
    return _WebRTCSendUiState(
      label: label ?? this.label,
      progress: progress ?? this.progress,
      done: done ?? this.done,
      isError: isError ?? this.isError,
      statsText: statsText ?? this.statsText,
    );
  }
}

class _WebRTCSendProgressDialog extends StatelessWidget {
  final String targetAlias;
  final String channelName;
  final _WebRTCSendSession session;

  const _WebRTCSendProgressDialog({
    required this.targetAlias,
    required this.channelName,
    required this.session,
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<_WebRTCSendUiState>(
      valueListenable: session.notifier,
      builder: (context, uiState, _) {
        return AlertDialog(
          title: Text('发送给 $targetAlias'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('频道：$channelName', style: Theme.of(context).textTheme.bodySmall),
              const SizedBox(height: 12),
              Text(uiState.label),
              const SizedBox(height: 12),
              LinearProgressIndicator(
                value: uiState.done ? (uiState.isError ? uiState.progress : 1.0) : (uiState.progress > 0 ? uiState.progress : null),
              ),
              if (uiState.statsText != null) ...[
                const SizedBox(height: 8),
                Text(
                  uiState.statsText!,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
                ),
              ],
            ],
          ),
          actions: [
            if (!uiState.done) ...[
              TextButton(
                onPressed: () {
                  session.cancel();
                  Navigator.of(context).pop();
                },
                child: const Text('取消发送'),
              ),
              TextButton(
                onPressed: () {
                  Navigator.of(context).pop();
                },
                child: const Text('后台运行'),
              ),
            ] else
              TextButton(
                onPressed: () {
                  Navigator.of(context).pop();
                },
                child: const Text('关闭'),
              ),
          ],
        );
      },
    );
  }
}
