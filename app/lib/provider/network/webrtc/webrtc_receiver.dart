import 'dart:async';

import 'package:dart_mappable/dart_mappable.dart';
import 'package:flutter/material.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/persistence/favorite_device.dart';
import 'package:localsend_app/model/state/server/receive_session_state.dart';
import 'package:localsend_app/model/state/settings_state.dart';
import 'package:localsend_app/model/state/wan_transfer_state.dart';
import 'package:localsend_app/pages/receive_page.dart';
import 'package:localsend_app/pages/wan_progress_page.dart';
import 'package:localsend_app/provider/network/wan_transfer_provider.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/provider/receive_history_provider.dart';
import 'package:localsend_app/provider/selection/selected_receiving_files_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/util/message_preview.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart';
import 'package:localsend_app/util/native/incoming_file_saver.dart';
import 'package:localsend_app/util/native/incoming_transfer_notification.dart';
import 'package:localsend_isolates/model/dto/file_dto.dart' as dart_model;
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:localsend_isolates/rust/api/model.dart';
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';
import 'package:localsend_isolates/util/transfer_notification.dart';
import 'package:logging/logging.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';
import 'package:uuid/uuid.dart';

part 'webrtc_receiver.mapper.dart';

final _logger = Logger('WebRTCReceiver');

@MappableClass()
class WebRTCReceiveState with WebRTCReceiveStateMappable {
  final LsSignalingConnection connection;
  final WsServerSdpMessage offer;
  final RTCStatus? status;
  final RtcReceiveController? controller;
  final ReceiveSessionState? sessionState;

  const WebRTCReceiveState({
    required this.connection,
    required this.offer,
    required this.status,
    required this.controller,
    required this.sessionState,
  });
}

class WebRTCReceiveService extends ReduxNotifier<WebRTCReceiveState> {
  final ChannelConfig _channelConfig;
  final LsSignalingConnection _connection;
  final WsServerSdpMessage _offer;
  final SettingsState _settings;
  final List<FavoriteDevice> _favorites;
  final String _webrtcPrivateKey;
  final Ref _ref;
  StreamSubscription<RTCStatus>? _statusSub;
  bool _decided = false;
  bool _receiving = false;
  bool _finished = false;
  bool _pageClosed = false;
  bool _disposed = false;

  WebRTCReceiveService({
    required ChannelConfig channelConfig,
    required LsSignalingConnection connection,
    required WsServerSdpMessage offer,
    required SettingsState settings,
    required List<FavoriteDevice> favorites,
    required String webrtcPrivateKey,
    required Ref ref,
  }) : _channelConfig = channelConfig,
       _connection = connection,
       _offer = offer,
       _settings = settings,
       _favorites = favorites,
       _webrtcPrivateKey = webrtcPrivateKey,
       _ref = ref;

  bool _shouldAutoAccept() {
    if (_settings.quickSave) {
      return true;
    }
    return _settings.quickSaveFromFavorites && _favorites.any((f) => f.fingerprint == _offer.peer.token);
  }

  void _cancelStatusSub() {
    final sub = _statusSub;
    _statusSub = null;
    if (sub != null) {
      unawaited(sub.cancel());
    }
  }

  void _disposeSelf() {
    if (_disposed) {
      return;
    }
    _disposed = true;
    unregisterIncomingTransferActions(_offer.sessionId);
    if (!_decided) {
      unawaited(cancelTransferLiveNotificationAndroid(notificationId: webrtcLiveNotificationId(_offer.sessionId)));
    }
    _cancelStatusSub();
    try {
      _ref.dispose(provider as ReduxProvider<WebRTCReceiveService, WebRTCReceiveState>);
    } catch (_) {}
  }

  @override
  void dispose() {
    _disposed = true;
    unregisterIncomingTransferActions(_offer.sessionId);
    _cancelStatusSub();
    super.dispose();
  }

  @override
  WebRTCReceiveState init() {
    return WebRTCReceiveState(
      connection: _connection,
      offer: _offer,
      status: null,
      controller: null,
      sessionState: null,
    );
  }
}

class AcceptOfferAction extends AsyncReduxAction<WebRTCReceiveService, WebRTCReceiveState> {
  @override
  Future<WebRTCReceiveState> reduce() async {
    final RtcReceiveController controller;
    try {
      // A long-lived offer prompt can outlive the WebSocket that delivered
      // it. Resolve the live connection and retry once a reconnected one is
      // ready instead of calling acceptOffer on the closed offer-time object.
      controller = await sendViaCurrentSignalingConnection<RtcReceiveController>(
        notifier._ref,
        notifier._channelConfig.id,
        (connection) => connection.acceptOffer(
          iceServers: notifier._channelConfig.toIceServers(),
          offer: state.offer,
          privateKey: notifier._webrtcPrivateKey,
        ),
        operation: 'WebRTC acceptOffer',
      );
    } catch (e) {
      _logger.warning('Failed to accept WebRTC offer', e);
      notifier._disposeSelf();
      return state;
    }

    notifier._cancelStatusSub();
    notifier._statusSub = controller.listenStatus().listen((status) {
      if (status is RTCStatus_Error) {
        _logger.warning('WebRTC receive status error: ${status.field0}');
      }
      if (notifier._disposed || notifier._decided) {
        return;
      }
      dispatch(_SetStatusAction(status));
      if (status is RTCStatus_Finished || status is RTCStatus_Error) {
        notifier._cancelStatusSub();
      }
    });

    return state.copyWith(
      controller: controller,
    );
  }

  @override
  void after() {
    if (state.controller != null && !notifier._disposed) {
      // ignore: discarded_futures
      dispatchAsync(_AcceptOfferAction());
    }
  }
}

class _AcceptOfferAction extends AsyncReduxAction<WebRTCReceiveService, WebRTCReceiveState> {
  @override
  Future<WebRTCReceiveState> reduce() async {
    final controller = state.controller;
    if (controller == null || notifier._disposed) {
      return state;
    }

    final List<FileDto> files;
    try {
      files = await controller.listenFiles();
    } catch (e) {
      _logger.warning('Failed reading WebRTC offered files', e);
      notifier._disposeSelf();
      return state;
    }

    final convertedFiles = files.map((e) => e.toFileDto()).toList();
    final filesById = {for (final f in convertedFiles) f.id: f};
    final sessionId = state.offer.sessionId;
    final liveNotificationId = webrtcLiveNotificationId(sessionId);
    final summary = formatIncomingFileSummary(convertedFiles);
    final senderAlias = state.offer.peer.alias;

    void popIfPossible() {
      if (notifier._pageClosed) {
        return;
      }
      final ctx = Routerino.context;
      if (Navigator.of(ctx).canPop()) {
        Navigator.of(ctx).pop();
      }
    }

    void startAccept(Map<String, String> selectedMap, {bool closePrompt = true}) {
      if (notifier._decided || notifier._disposed) {
        return;
      }
      notifier._decided = true;
      notifier._receiving = true;
      unregisterIncomingTransferActions(sessionId);
      final selectedEntries = selectedMap.entries.where((e) => filesById.containsKey(e.key)).toList();
      if (selectedEntries.isEmpty) {
        unawaited(cancelTransferLiveNotificationAndroid(notificationId: liveNotificationId));
        if (closePrompt) {
          popIfPossible();
        }
        notifier._pageClosed = true;
        unawaited(controller.decline());
        notifier._disposeSelf();
        return;
      }
      // The offer prompt has served its purpose. Close it immediately so the
      // tap visibly does something; progress is shown by the WAN progress page
      // (foreground) and Android Live Updates.
      if (closePrompt) {
        popIfPossible();
      } else {
        // Auto-save never opens the prompt, so there is no page to close.
        notifier._pageClosed = true;
      }
      final names = selectedEntries.map((e) => e.value).join('、');
      final wanSession = notifier._ref
          .read(wanTransferProvider)
          .createSession(
            sessionId: sessionId,
            direction: WanTransferDirection.receive,
            peerAlias: senderAlias,
            channelName: notifier._channelConfig.name,
            phase: WanTransferPhase.preparing,
            files: [
              for (final entry in selectedEntries)
                WanTransferFileState(
                  id: entry.key,
                  name: entry.value,
                  size: filesById[entry.key]?.size ?? 0,
                  fileType: filesById[entry.key]?.fileType ?? FileType.other,
                ),
            ],
          );
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      final foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
      if (closePrompt || foreground) {
        unawaited(Routerino.context.push(() => WanProgressPage(sessionId: sessionId)));
      }
      unawaited(
        showTransferLiveNotificationAndroid(
          notificationId: liveNotificationId,
          sessionId: sessionId,
          phase: 'progress',
          title: '正在接收 · $senderAlias',
          body: summary,
          shortText: '0%',
          progress: 0,
        ),
      );
      unawaited(
        _receiveSelectedFiles(
          controller: controller,
          selectedMap: selectedMap,
          filesById: filesById,
          senderAlias: senderAlias,
          sessionId: sessionId,
          liveNotificationId: liveNotificationId,
          namesSummary: names,
          ref: notifier._ref,
          wanSession: wanSession,
          onStatus: (s) {
            if (!notifier._disposed) {
              dispatch(_SetStatusAction(s));
            }
            if (s is RTCStatus_Finished || s is RTCStatus_Error) {
              notifier._receiving = false;
              notifier._finished = true;
              notifier._cancelStatusSub();
              if (notifier._pageClosed) {
                notifier._disposeSelf();
              }
            }
          },
        ),
      );
    }

    void declineOffer({bool popPrompt = false}) {
      if (notifier._disposed) {
        return;
      }
      unregisterIncomingTransferActions(sessionId);
      unawaited(cancelTransferLiveNotificationAndroid(notificationId: liveNotificationId));
      if (popPrompt) {
        popIfPossible();
      }
      notifier._pageClosed = true;
      if (!notifier._decided) {
        notifier._decided = true;
        unawaited(controller.decline());
        notifier._disposeSelf();
        return;
      }
      if (notifier._finished || !notifier._receiving) {
        notifier._disposeSelf();
      }
    }

    final vm = ViewProvider((ref) {
      final current = ref.watch(notifier.provider as ReduxProvider<WebRTCReceiveService, WebRTCReceiveState>);
      return ReceivePageVm(
        status: switch (current.status) {
          null => SessionStatus.waiting,
          RTCStatus_SdpExchanged() => SessionStatus.waiting,
          RTCStatus_Connected() => SessionStatus.waiting,
          RTCStatus_PinRequired() => SessionStatus.waiting,
          RTCStatus_TooManyAttempts() => SessionStatus.tooManyAttempts,
          RTCStatus_Declined() => SessionStatus.declined,
          RTCStatus_Sending() => SessionStatus.sending,
          RTCStatus_Finished() => SessionStatus.finished,
          RTCStatus_Error() => SessionStatus.finishedWithErrors,
        },
        sender: current.offer.peer.toDevice(notifier._channelConfig),
        showSenderInfo: true,
        files: convertedFiles,
        message: extractMessagePreview(convertedFiles),
        onAccept: () {
          final selectedMap = Map<String, String>.from(notifier._ref.read(selectedReceivingFilesProvider));
          startAccept(selectedMap);
        },
        onDecline: () => declineOffer(),
        onClose: () {
          notifier._pageClosed = true;
          popIfPossible();
          if (notifier._finished || !notifier._receiving) {
            notifier._disposeSelf();
          }
        },
      );
    });

    // ignore: use_build_context_synchronously
    Routerino.context.notifier(selectedReceivingFilesProvider).setFiles(convertedFiles);

    final autoAccept = notifier._shouldAutoAccept();
    if (autoAccept) {
      startAccept({for (final f in convertedFiles) f.id: f.fileName}, closePrompt: false);
    } else {
      registerIncomingTransferActions(
        sessionId: sessionId,
        onAccept: () => startAccept({for (final f in convertedFiles) f.id: f.fileName}),
        onDecline: () => declineOffer(popPrompt: true),
      );
      unawaited(
        showTransferLiveNotificationAndroid(
          notificationId: liveNotificationId,
          sessionId: sessionId,
          phase: 'waiting',
          title: '收到文件 · $senderAlias',
          body: summary,
          shortText: '收到文件',
          showActions: true,
        ),
      );
      // ignore: unawaited_futures, use_build_context_synchronously
      Routerino.context.push(() => ReceivePage(vm));
    }

    return state.copyWith(
      controller: controller,
    );
  }
}

class _ReceiveCancelled implements Exception {
  const _ReceiveCancelled();
}

Future<void> _receiveSelectedFiles({
  required RtcReceiveController controller,
  required Map<String, String> selectedMap,
  required Map<String, dart_model.FileDto> filesById,
  required String senderAlias,
  required String sessionId,
  required int liveNotificationId,
  required String namesSummary,
  required Ref ref,
  required WanTransferSession wanSession,
  required void Function(RTCStatus) onStatus,
}) async {
  var hadErrors = false;
  final notificationSessionId = 'webrtc-recv-${const Uuid().v4()}';
  var notificationStarted = false;
  var lastLiveUpdate = DateTime.fromMillisecondsSinceEpoch(0);
  bool isCancelled() => wanSession.isCancelled || wanSession.isTerminal;

  wanSession.onCancel = () {
    try {
      controller.dispose();
    } catch (_) {}
  };

  try {
    final latestSettings = ref.read(settingsProvider);
    final selectedIds = selectedMap.keys.toSet();
    final totalBytes = selectedIds.fold<int>(0, (sum, id) => sum + (filesById[id]?.size ?? 0));
    var receivedBytes = 0;
    final startTime = DateTime.now().millisecondsSinceEpoch;

    await controller.sendSelection(selection: selectedIds);
    if (isCancelled()) {
      throw const _ReceiveCancelled();
    }
    wanSession.setPhase(WanTransferPhase.transferring);
    onStatus(const RTCStatus.sending());

    try {
      TransferNotification.start(sessionId: notificationSessionId, receiving: true);
      notificationStarted = true;
    } catch (_) {}

    final destinationDir = await resolveIncomingDestinationDirectory(latestSettings.destination);

    await for (final fileReceiver in controller.listenReceiving()) {
      if (isCancelled()) {
        throw const _ReceiveCancelled();
      }
      final fileId = await fileReceiver.getFileId();
      final meta = filesById[fileId];
      final rawName = selectedMap[fileId] ?? meta?.fileName ?? 'file_$fileId';
      final safeName = _sanitizeFileName(rawName);

      IncomingFileHandle? target;
      try {
        target = await openIncomingFile(destinationDirectory: destinationDir, fileName: safeName);
        if (isCancelled()) {
          throw const _ReceiveCancelled();
        }
        var fileReceived = 0;
        await for (final chunk in fileReceiver.receive()) {
          if (isCancelled()) {
            throw const _ReceiveCancelled();
          }
          await target.add(chunk);
          if (isCancelled()) {
            throw const _ReceiveCancelled();
          }
          receivedBytes += chunk.length;
          fileReceived += chunk.length;
          wanSession.reportProgress(receivedBytes, currentFileId: fileId, currentFileTransferredBytes: fileReceived);
          if (notificationStarted && TransferNotification.shouldUpdate) {
            try {
              TransferNotification.update(
                sessionId: notificationSessionId,
                currentBytes: receivedBytes,
                totalBytes: totalBytes,
                startTime: startTime,
                endTime: null,
              );
            } catch (_) {}
          }
          // Update Android 16+ Live Update / HyperOS Super Island independently of
          // TransferNotification because foreground service start can fail in background.
          final now = DateTime.now();
          if (now.difference(lastLiveUpdate) >= const Duration(milliseconds: 500)) {
            lastLiveUpdate = now;
            final pct = wanSession.value.progressPercent;
            final speed = wanSession.value.speedBytesPerSec;
            final speedText = speed != null && speed > 0 ? ' · ${speed.asReadableFileSize}/s' : '';
            unawaited(
              showTransferLiveNotificationAndroid(
                notificationId: liveNotificationId,
                sessionId: sessionId,
                phase: 'progress',
                title: '正在接收 · $senderAlias',
                body: '$pct% · ${receivedBytes.asReadableFileSize} / ${totalBytes.asReadableFileSize}$speedText',
                shortText: '$pct%',
                progress: totalBytes > 0 ? pct : null,
              ),
            );
          }
        }
        if (isCancelled()) {
          throw const _ReceiveCancelled();
        }
        await target.finish();
        final savePath = target.displayPath;
        final savedName = target.fileName;
        target = null;
        wanSession.markFileSaved(fileId, savedPath: savePath, savedName: savedName);

        await controller.sendFileStatus(
          status: RTCSendFileResponse(id: fileId, success: true),
        );

        if (latestSettings.saveToHistory && meta != null) {
          await ref
              .redux(receiveHistoryProvider)
              .dispatchAsync(
                AddHistoryEntryAction(
                  entryId: fileId,
                  fileName: savedName,
                  fileType: meta.fileType,
                  path: savePath,
                  savedToGallery: false,
                  isMessage: false,
                  fileSize: meta.size,
                  senderAlias: senderAlias,
                  timestamp: DateTime.now().toUtc(),
                ),
              );
        }
      } on _ReceiveCancelled {
        await target?.abort();
        rethrow;
      } catch (e) {
        await target?.abort();
        if (isCancelled()) {
          throw const _ReceiveCancelled();
        }
        hadErrors = true;
        _logger.warning('Failed receiving WebRTC file $safeName', e);
        try {
          await controller.sendFileStatus(
            status: RTCSendFileResponse(id: fileId, success: false, error: e.toString()),
          );
        } catch (_) {}
      }
    }

    if (isCancelled()) {
      throw const _ReceiveCancelled();
    }
    if (hadErrors) {
      wanSession.fail('部分文件接收失败');
    } else {
      wanSession.complete();
    }
    unawaited(
      showTransferLiveNotificationAndroid(
        notificationId: liveNotificationId,
        sessionId: sessionId,
        phase: hadErrors ? 'error' : 'finished',
        title: hadErrors ? '文件接收失败 · $senderAlias' : '文件接收完成 · $senderAlias',
        body: hadErrors ? '部分文件接收失败' : namesSummary,
      ),
    );
    onStatus(hadErrors ? const RTCStatus.error('部分文件接收失败') : const RTCStatus.finished());
  } on _ReceiveCancelled {
    unawaited(
      showTransferLiveNotificationAndroid(
        notificationId: liveNotificationId,
        sessionId: sessionId,
        phase: 'error',
        title: '传输已取消 · $senderAlias',
        body: '已取消接收',
      ),
    );
    onStatus(const RTCStatus.error('已取消接收'));
  } catch (e) {
    _logger.warning('WebRTC receive session error', e);
    if (isCancelled()) {
      // Cancellation while sendSelection/listenReceiving is still starting can
      // surface as a disposed-controller error; normalize it to the same
      // cancelled wording as the in-loop path instead of "接收失败".
      unawaited(
        showTransferLiveNotificationAndroid(
          notificationId: liveNotificationId,
          sessionId: sessionId,
          phase: 'error',
          title: '传输已取消 · $senderAlias',
          body: '已取消接收',
        ),
      );
      onStatus(const RTCStatus.error('已取消接收'));
      return;
    }
    if (!wanSession.isTerminal) {
      wanSession.fail(e.toString().replaceFirst(RegExp(r'^(Bad state: |Exception: |StateError: )'), ''));
    }
    unawaited(
      showTransferLiveNotificationAndroid(
        notificationId: liveNotificationId,
        sessionId: sessionId,
        phase: 'error',
        title: '文件接收失败 · $senderAlias',
        body: e.toString(),
      ),
    );
    onStatus(RTCStatus.error(e.toString()));
  } finally {
    wanSession.onCancel = null;
    if (notificationStarted) {
      try {
        TransferNotification.stop(notificationSessionId);
      } catch (_) {}
    }
    wanSession.markFlowDone();
  }
}

String _sanitizeFileName(String raw) {
  final stripped = raw.replaceAll('\\', '/').split('/').where((seg) => seg.isNotEmpty && seg != '.' && seg != '..').join('_');
  final cleaned = stripped.replaceAll(RegExp(r'[<>:"|?*\x00-\x1f]'), '_').trim();
  return cleaned.isEmpty ? 'received_file' : cleaned;
}

class _SetStatusAction extends ReduxAction<WebRTCReceiveService, WebRTCReceiveState> {
  final RTCStatus status;

  _SetStatusAction(this.status);

  @override
  WebRTCReceiveState reduce() {
    return state.copyWith(
      status: status,
    );
  }
}

extension on FileDto {
  dart_model.FileDto toFileDto() {
    return dart_model.FileDto(
      id: id,
      fileName: fileName,
      size: size.toInt(),
      fileType: dart_model.decodeFromMime(fileType),
      hash: null,
      preview: preview,
      metadata: metadata?.toFileMetadata(),
    );
  }
}

extension on FileMetadata {
  dart_model.FileMetadata toFileMetadata() {
    return dart_model.FileMetadata(
      lastModified: modified,
      lastAccessed: accessed,
    );
  }
}
