import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/rust/api/model.dart' as rust_model;
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';
import 'package:mime/mime.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:uuid/uuid.dart';

const _uuid = Uuid();
const _sendChunkSize = 64 * 1024; // 64 KiB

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
          '即将通过频道「${channelConfig.name}」向「${target.alias}」发送 ${totalBytes.asReadableFileSize}。\n\n'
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

  final progressNotifier = ValueNotifier<_WebRTCSendUiState>(
    const _WebRTCSendUiState(
      label: '正在建立 P2P 连接...',
      progress: 0,
      done: false,
    ),
  );

  // ignore: unawaited_futures
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) => _WebRTCSendProgressDialog(
      targetAlias: target.alias,
      channelName: channelConfig.name,
      notifier: progressNotifier,
    ),
  );

  unawaited(
    _runSendFlow(
      connection: connection,
      channelConfig: channelConfig,
      targetSignalingId: target.signalingId!,
      privateKey: privateKey,
      rustFiles: rustFiles,
      fileMap: fileMap,
      totalBytes: totalBytes,
      notifier: progressNotifier,
    ),
  );
}

Future<void> _runSendFlow({
  required LsSignalingConnection connection,
  required ChannelConfig channelConfig,
  required String targetSignalingId,
  required String privateKey,
  required List<rust_model.FileDto> rustFiles,
  required Map<String, CrossFile> fileMap,
  required int totalBytes,
  required ValueNotifier<_WebRTCSendUiState> notifier,
}) async {
  StreamSubscription<RTCStatus>? statusSub;
  StreamSubscription<RTCFileError>? errorSub;

  try {
    final controller = await connection.sendOffer(
      iceServers: channelConfig.toIceServers(),
      target: UuidValue.fromString(targetSignalingId),
      privateKey: privateKey,
      files: rustFiles,
    );

    statusSub = controller.listenStatus().listen((status) {
      switch (status) {
        case RTCStatus_SdpExchanged():
          notifier.value = notifier.value.copyWith(label: '已交换连接信息，正在打洞/中继...');
        case RTCStatus_Connected():
          notifier.value = notifier.value.copyWith(label: '已连接，等待对方确认接收...');
        case RTCStatus_PinRequired():
          notifier.value = notifier.value.copyWith(label: '需要验证 PIN...');
        case RTCStatus_TooManyAttempts():
          notifier.value = const _WebRTCSendUiState(label: 'PIN 错误次数过多', progress: 0, done: true, isError: true);
        case RTCStatus_Declined():
          notifier.value = const _WebRTCSendUiState(label: '对方已拒绝接收', progress: 0, done: true);
        case RTCStatus_Sending():
          notifier.value = notifier.value.copyWith(label: '正在发送文件...');
        case RTCStatus_Finished():
          notifier.value = const _WebRTCSendUiState(label: '发送完成', progress: 1, done: true);
        case RTCStatus_Error(field0: final err):
          notifier.value = _WebRTCSendUiState(label: '传输失败：$err', progress: notifier.value.progress, done: true, isError: true);
      }
    });

    errorSub = controller.listenError().listen((fileError) {
      notifier.value = _WebRTCSendUiState(
        label: '文件传输错误：${fileError.error}',
        progress: notifier.value.progress,
        done: true,
        isError: true,
      );
    });

    final selectedIds = await controller.listenSelectedFiles();
    if (selectedIds.isEmpty) {
      notifier.value = const _WebRTCSendUiState(label: '对方未选择任何文件', progress: 0, done: true);
      return;
    }

    final expectedTotal = selectedIds.fold<int>(0, (sum, id) => sum + (fileMap[id]?.size ?? 0));
    final denom = expectedTotal > 0 ? expectedTotal : (totalBytes > 0 ? totalBytes : 1);
    var sentBytes = 0;

    for (final fileId in selectedIds) {
      final crossFile = fileMap[fileId];
      if (crossFile == null) {
        continue;
      }

      notifier.value = notifier.value.copyWith(label: '正在发送：${crossFile.name}');
      final sender = await controller.sendFile(fileId: fileId);

      final bytes = crossFile.bytes;
      if (bytes != null) {
        for (var offset = 0; offset < bytes.length; offset += _sendChunkSize) {
          final end = (offset + _sendChunkSize < bytes.length) ? offset + _sendChunkSize : bytes.length;
          await sender.send(data: Uint8List.sublistView(Uint8List.fromList(bytes), offset, end));
          sentBytes += end - offset;
          notifier.value = notifier.value.copyWith(
            label: '正在发送：${crossFile.name}',
            progress: (sentBytes / denom).clamp(0.0, 1.0),
          );
        }
      } else if (crossFile.path != null) {
        final file = File(crossFile.path!);
        await for (final chunk in file.openRead()) {
          await sender.send(data: chunk);
          sentBytes += chunk.length;
          notifier.value = notifier.value.copyWith(
            label: '正在发送：${crossFile.name}',
            progress: (sentBytes / denom).clamp(0.0, 1.0),
          );
        }
      }
    }

    if (!notifier.value.done) {
      notifier.value = const _WebRTCSendUiState(label: '发送完成', progress: 1, done: true);
    }
  } catch (e) {
    if (!notifier.value.done) {
      notifier.value = _WebRTCSendUiState(
        label: '发送失败：$e',
        progress: notifier.value.progress,
        done: true,
        isError: true,
      );
    }
  } finally {
    await statusSub?.cancel();
    await errorSub?.cancel();
  }
}

class _WebRTCSendUiState {
  final String label;
  final double progress;
  final bool done;
  final bool isError;

  const _WebRTCSendUiState({
    required this.label,
    required this.progress,
    required this.done,
    this.isError = false,
  });

  _WebRTCSendUiState copyWith({
    String? label,
    double? progress,
    bool? done,
    bool? isError,
  }) {
    return _WebRTCSendUiState(
      label: label ?? this.label,
      progress: progress ?? this.progress,
      done: done ?? this.done,
      isError: isError ?? this.isError,
    );
  }
}

class _WebRTCSendProgressDialog extends StatelessWidget {
  final String targetAlias;
  final String channelName;
  final ValueNotifier<_WebRTCSendUiState> notifier;

  const _WebRTCSendProgressDialog({
    required this.targetAlias,
    required this.channelName,
    required this.notifier,
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<_WebRTCSendUiState>(
      valueListenable: notifier,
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
            ],
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.of(context).pop();
              },
              child: Text(uiState.done ? '关闭' : '后台关闭'),
            ),
          ],
        );
      },
    );
  }
}
