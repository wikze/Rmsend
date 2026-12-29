import 'dart:async';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/state/wan_transfer_state.dart';
import 'package:localsend_app/pages/wan_progress_page.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/wan_transfer_provider.dart';
import 'package:localsend_app/provider/network/webrtc/direct_relay_service.dart';
import 'package:localsend_app/provider/network/webrtc/file_fallback_service.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/util/native/cross_file_reader.dart';
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/rust/api/model.dart' as rust_model;
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';
import 'package:localsend_isolates/util/transfer_notification.dart';
import 'package:logging/logging.dart';
import 'package:mime/mime.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';
import 'package:uuid/uuid.dart';

final _logger = Logger('WebRTCSender');
const _uuid = Uuid();
const _sendChunkSize = 256 * 1024; // 256 KiB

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
  Duration timeout = const Duration(milliseconds: 350),
}) async {
  // QA override: exercise the WAN/relay path even when both devices still
  // share a LAN or hotspot (for example while testing Android SAF receives).
  if (Platform.environment['RMSEND_FORCE_SIGNALING'] == '1') {
    return false;
  }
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

String _friendlyError(Object error) {
  return error.toString().replaceFirst(RegExp(r'^(Bad state: |Exception: |StateError: |TimeoutException after [0-9:.]+: )'), '');
}

/// Sends [files] to a remote [target] discovered on a signaling channel using
/// the WAN transport stack (direct relay, WebRTC P2P/TURN, small-file fallback).
Future<void> sendFilesViaWebRTC({
  required BuildContext context,
  required Ref ref,
  required Device target,
  required List<CrossFile> files,
  String? preferredChannelConfigId,
}) async {
  final signalingState = ref.read(signalingProvider);
  final nearbyState = ref.read(nearbyDevicesProvider);
  final signalingChannels = target.channels.whereType<SignalingChannel>().toList();
  final signalingChannel =
      (preferredChannelConfigId != null ? signalingChannels.firstWhereOrNull((c) => c.channelConfigId == preferredChannelConfigId) : null) ??
      signalingChannels.firstWhereOrNull((c) => signalingState.connections.containsKey(c.channelConfigId)) ??
      signalingChannels.firstOrNull;
  final resolvedTargetSignalingId = signalingChannel != null
      ? (nearbyState.signalingIdForChannel(target.fingerprint, signalingChannel.channelConfigId) ?? target.signalingId)
      : target.signalingId;
  if (signalingChannel == null || resolvedTargetSignalingId == null) {
    if (context.mounted) {
      context.showSnackBar('未找到该设备的公网频道信息');
    }
    return;
  }

  final channels = ref.read(channelsProvider);
  final channelConfig = channels.firstWhereOrNull((c) => c.id == signalingChannel.channelConfigId);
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
  final fileStates = <WanTransferFileState>[];
  final rustFiles = <rust_model.FileDto>[];
  for (final file in files) {
    final id = _uuid.v4();
    fileMap[id] = file;
    fileStates.add(
      WanTransferFileState(
        id: id,
        name: file.name,
        size: file.size,
        fileType: file.fileType,
        thumbnail: file.thumbnail,
        sourcePath: file.path,
      ),
    );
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

  final wanSession = ref
      .read(wanTransferProvider)
      .createSession(
        direction: WanTransferDirection.send,
        peerAlias: target.alias,
        channelName: channelConfig.name,
        phase: WanTransferPhase.preparing,
        files: fileStates,
      );

  if (context.mounted) {
    unawaited(context.push(() => WanProgressPage(sessionId: wanSession.id)));
  }
  unawaited(
    _runSendFlow(
      ref: ref,
      connection: connection,
      channelConfig: channelConfig,
      targetSignalingId: resolvedTargetSignalingId,
      privateKey: privateKey,
      rustFiles: rustFiles,
      fileMap: fileMap,
      totalBytes: totalBytes,
      session: wanSession,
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
  required WanTransferSession session,
}) async {
  StreamSubscription<RTCStatus>? statusSub;
  StreamSubscription<RTCFileError>? errorSub;
  final notificationSessionId = 'webrtc-send-${_uuid.v4()}';
  var notificationStarted = false;
  int? transferStartMs;
  var p2pEstablished = false;
  var declinedOrPinFailed = false;
  var fallbackTriggered = false;
  Future<void>? fallbackFuture;
  CrossFileChunkReader? activeReader;
  final statusDone = Completer<void>();
  final finishedCompleter = Completer<void>();
  RtcSendController? activeController;
  String? lastStatusError;

  bool isCancelled() => session.isCancelled;
  bool isStopped() => session.isCancelled || session.isTerminal;

  Future<void> trySmallFileFallbackOrFail(String reason) async {
    if (fallbackTriggered || isCancelled() || session.isTerminal) {
      return;
    }
    fallbackTriggered = true;
    if (totalBytes <= maxSignalingFileFallbackBytes) {
      session.setRoute('加密信令托底');
      session.setPhase(WanTransferPhase.transferring);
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
              cancelFuture: session.cancelFuture,
              onProgress: (fileName, sent, total) {
                if (isCancelled() || session.isTerminal) {
                  return;
                }
                final fileId = fileMap.entries.firstWhereOrNull((e) => e.value.name == fileName)?.key;
                session.reportProgress(sent, currentFileId: fileId);
              },
              isCancelled: () => isCancelled(),
            );
        if (!isCancelled() && !session.isTerminal) {
          session.complete();
        }
      } catch (fallbackErr) {
        if (!isCancelled() && !session.isTerminal) {
          if (fallbackErr is CrossFileReadException) {
            // Local source errors are actionable on their own; do not bury
            // them behind a generic P2P failure chain.
            _logger.warning('Local file read failed during signaling fallback send', fallbackErr);
            session.fail(fallbackErr.toString());
          } else {
            session.fail('P2P（$reason）与信令托底（${_friendlyError(fallbackErr)}）均失败');
          }
        }
      }
    } else {
      session.fail(
        'P2P 打洞/中继失败（$reason），文件超过 2MB 托底上限。'
        '建议同 Wi-Fi 局域网直连；若使用自建 TURN，请确认 UDP 3478、UDP 49152-49352 与 external-ip 配置正确，且频道已填入 TURN 凭据。',
      );
    }
  }

  void updateTransferProgress(String fileId, int sentBytes, int denom) {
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
    if (isCancelled() || session.isTerminal) {
      return;
    }
    session.reportProgress(sentBytes, currentFileId: fileId);
  }

  void refreshRoute(RtcSendController controller) {
    unawaited(
      controller
          .getConnectionRoute()
          .then((route) {
            if (route != null && route.isNotEmpty && !session.isTerminal) {
              session.setRoute(route);
            }
          })
          .catchError((Object _) {}),
    );
  }

  try {
    // Direct encrypted binary relay over the user's own signaling server for
    // files within the user-configurable threshold (default 32 MB).
    final directRelayMaxMb = ref.read(persistenceProvider).getWanDirectRelayMaxMb();
    if (channelConfig.transport == 'ws' && directRelayMaxMb > 0 && totalBytes <= directRelayMaxMb * 1024 * 1024) {
      transferStartMs = DateTime.now().millisecondsSinceEpoch;
      try {
        final e2eKey = ref.read(signalingProvider).channelE2eKeys[channelConfig.id];
        await ref
            .read(directRelayProvider)
            .sendFilesViaDirectRelay(
              connection: connection,
              channelConfig: channelConfig,
              e2eKey: e2eKey,
              targetSignalingId: targetSignalingId,
              files: fileMap.values.toList(),
              tid: session.id,
              session: session,
            );
        return;
      } on DirectRelayDeclinedException {
        if (!isCancelled() && !session.isTerminal) {
          session.fail('对方已拒绝接收');
        }
        return;
      } on DirectRelayUnsupportedException catch (e) {
        _logger.info('Direct relay unavailable, falling back to WebRTC: $e');
        if (isStopped()) {
          return;
        }
        transferStartMs = null;
        session.setRoute(null);
        session.setPhase(WanTransferPhase.connecting);
      } on CrossFileReadException catch (e) {
        _logger.warning('Local file read failed during direct relay send', e);
        if (!isCancelled() && !session.isTerminal) {
          session.fail(e.toString());
        }
        return;
      } catch (e) {
        if (!isCancelled() && !session.isTerminal) {
          _logger.warning('Direct relay send failed', e);
          session.fail(_friendlyError(e));
        }
        return;
      }
    }

    session.setPhase(WanTransferPhase.connecting);
    final controller = await connection.sendOffer(
      iceServers: channelConfig.toIceServers(),
      target: UuidValue.fromString(targetSignalingId),
      privateKey: privateKey,
      files: rustFiles,
    );
    activeController = controller;
    session.onCancel = () {
      final reader = activeReader;
      if (reader != null) {
        // Wake a pending nextChunk() on a slow content:// provider so the
        // send loop can unwind and release the connection promptly.
        unawaited(reader.cancel());
      }
      try {
        controller.dispose();
      } catch (_) {}
    };
    if (isStopped()) {
      return;
    }
    refreshRoute(controller);

    statusSub = controller.listenStatus().listen(
      (status) {
        if (isCancelled() || session.isTerminal) {
          return;
        }
        switch (status) {
          case RTCStatus_SdpExchanged():
            session.setPhase(WanTransferPhase.connecting);
          case RTCStatus_Connected():
            p2pEstablished = true;
            refreshRoute(controller);
            if (session.value.phase != WanTransferPhase.waitingAccept) {
              session.setPhase(WanTransferPhase.waitingAccept);
            }
          case RTCStatus_PinRequired():
            break;
          case RTCStatus_TooManyAttempts():
            declinedOrPinFailed = true;
            session.fail('PIN 错误次数过多');
          case RTCStatus_Declined():
            declinedOrPinFailed = true;
            session.fail('对方已拒绝接收');
          case RTCStatus_Sending():
            p2pEstablished = true;
            refreshRoute(controller);
            session.setPhase(WanTransferPhase.transferring);
          case RTCStatus_Finished():
            if (!finishedCompleter.isCompleted) {
              finishedCompleter.complete();
            }
          case RTCStatus_Error(field0: final err):
            lastStatusError = err;
            if (!p2pEstablished && !declinedOrPinFailed) {
              fallbackFuture ??= trySmallFileFallbackOrFail(err);
            } else {
              session.fail(err);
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
      if (isCancelled() || session.isTerminal) {
        return;
      }
      session.fail('文件传输错误：${fileError.error}');
    });

    final selectedIds = await controller.listenSelectedFiles();
    if (isStopped() || (fallbackTriggered && !p2pEstablished)) {
      return;
    }
    p2pEstablished = true;
    refreshRoute(controller);
    if (selectedIds.isEmpty) {
      session.fail('对方未选择任何文件');
      return;
    }

    session.restrictToFiles(selectedIds);
    final denom = session.value.totalBytes > 0 ? session.value.totalBytes : 1;
    var sentBytes = 0;
    session.setPhase(WanTransferPhase.transferring);

    try {
      TransferNotification.start(sessionId: notificationSessionId, receiving: false);
      notificationStarted = true;
    } catch (_) {}
    transferStartMs = DateTime.now().millisecondsSinceEpoch;

    for (final fileId in selectedIds) {
      if (isStopped()) {
        return;
      }
      final crossFile = fileMap[fileId];
      if (crossFile == null) {
        continue;
      }
      final sender = await controller.sendFile(fileId: fileId);
      CrossFileChunkReader? reader;
      try {
        reader = CrossFileChunkReader.open(crossFile, bufferSize: wanSourceBufferSize);
        activeReader = reader;
        while (true) {
          if (isStopped()) {
            return;
          }
          final chunk = await reader.nextChunk(_sendChunkSize);
          if (chunk == null) {
            break;
          }
          if (isStopped()) {
            return;
          }
          await sender.send(data: chunk);
          sentBytes += chunk.length;
          updateTransferProgress(fileId, sentBytes, denom);
        }
      } finally {
        if (identical(activeReader, reader)) {
          activeReader = null;
        }
        await reader?.cancel();
        try {
          sender.dispose();
        } catch (_) {}
      }
    }

    if (isStopped()) {
      return;
    }
    await controller.finish();
    if (isStopped()) {
      return;
    }
    session.setPhase(WanTransferPhase.verifying);
    await Future.any([finishedCompleter.future, statusDone.future]).timeout(const Duration(seconds: 30), onTimeout: () {});
    if (isStopped()) {
      return;
    }
    if (!finishedCompleter.isCompleted) {
      // Never report success unless Rust actually reported Finished. A closed
      // status stream or a 30 s silence means the peer cancelled/crashed or the
      // final confirmation was lost.
      session.fail(statusDone.isCompleted ? '连接已断开，未收到对方接收完成确认' : '等待对方接收完成确认超时');
      return;
    }
    session.complete();
  } on CrossFileReadException catch (e) {
    _logger.warning('Local file read failed during WAN send', e);
    if (!session.isCancelled && !session.isTerminal) {
      session.fail(e.toString());
    }
  } catch (e) {
    if (!session.isCancelled && !session.isTerminal) {
      if (!statusDone.isCompleted && !fallbackTriggered) {
        await statusDone.future.timeout(const Duration(milliseconds: 250), onTimeout: () {});
      }
      if (!session.isCancelled && !session.isTerminal) {
        final errorText = lastStatusError ?? _friendlyError(e);
        if (!p2pEstablished && !declinedOrPinFailed) {
          fallbackFuture ??= trySmallFileFallbackOrFail(errorText);
          await fallbackFuture;
        } else {
          session.fail(errorText);
        }
      }
    }
  } finally {
    if (fallbackFuture != null) {
      try {
        await fallbackFuture;
      } catch (_) {}
    }
    if (notificationStarted) {
      try {
        TransferNotification.stop(notificationSessionId);
      } catch (_) {}
    }
    activeReader = null;
    session.onCancel = null;
    await statusSub?.cancel();
    await errorSub?.cancel();
    try {
      activeController?.dispose();
    } catch (_) {}
    session.markFlowDone();
  }
}
