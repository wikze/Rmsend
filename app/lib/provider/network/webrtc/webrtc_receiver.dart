import 'dart:async';
import 'dart:io';

import 'package:dart_mappable/dart_mappable.dart';
import 'package:flutter/material.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/persistence/favorite_device.dart';
import 'package:localsend_app/model/state/server/receive_session_state.dart';
import 'package:localsend_app/model/state/settings_state.dart';
import 'package:localsend_app/pages/receive_page.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/provider/receive_history_provider.dart';
import 'package:localsend_app/provider/selection/selected_receiving_files_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/util/message_preview.dart';
import 'package:localsend_app/util/native/directories.dart';
import 'package:localsend_isolates/model/dto/file_dto.dart' as dart_model;
import 'package:localsend_isolates/model/session_status.dart';
import 'package:localsend_isolates/rust/api/model.dart';
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:localsend_isolates/util/content_uri_helper.dart';
import 'package:localsend_isolates/util/transfer_notification.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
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
    _cancelStatusSub();
    try {
      _ref.dispose(provider as ReduxProvider<WebRTCReceiveService, WebRTCReceiveState>);
    } catch (_) {}
  }

  @override
  void dispose() {
    _disposed = true;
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
      controller = await state.connection.acceptOffer(
        iceServers: notifier._channelConfig.toIceServers(),
        offer: state.offer,
        privateKey: notifier._webrtcPrivateKey,
      );
    } catch (e) {
      _logger.warning('Failed to accept WebRTC offer', e);
      notifier._disposeSelf();
      return state;
    }

    notifier._cancelStatusSub();
    notifier._statusSub = controller.listenStatus().listen((status) {
      if (notifier._disposed) {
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

    void popIfPossible() {
      if (notifier._pageClosed) {
        return;
      }
      final ctx = Routerino.context;
      if (Navigator.of(ctx).canPop()) {
        Navigator.of(ctx).pop();
      }
    }

    void startAccept(Map<String, String> selectedMap) {
      if (notifier._decided || notifier._disposed) {
        return;
      }
      notifier._decided = true;
      notifier._receiving = true;
      unawaited(
        _receiveSelectedFiles(
          controller: controller,
          selectedMap: selectedMap,
          filesById: filesById,
          senderAlias: state.offer.peer.alias,
          ref: notifier._ref,
          onStatus: (s) {
            if (!notifier._disposed) {
              dispatch(_SetStatusAction(s));
            }
            if (s is RTCStatus_Finished || s is RTCStatus_Error) {
              notifier._receiving = false;
              notifier._finished = true;
              notifier._cancelStatusSub();
              if (s is RTCStatus_Finished && notifier._ref.read(settingsProvider).autoFinish) {
                popIfPossible();
              }
              if (notifier._pageClosed) {
                notifier._disposeSelf();
              }
            }
          },
        ),
      );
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
        onDecline: () {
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
        },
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

    if (notifier._shouldAutoAccept()) {
      startAccept({for (final f in convertedFiles) f.id: f.fileName});
    }

    // ignore: unawaited_futures, use_build_context_synchronously
    Routerino.context.push(() => ReceivePage(vm));

    return state.copyWith(
      controller: controller,
    );
  }
}

Future<void> _receiveSelectedFiles({
  required RtcReceiveController controller,
  required Map<String, String> selectedMap,
  required Map<String, dart_model.FileDto> filesById,
  required String senderAlias,
  required Ref ref,
  required void Function(RTCStatus) onStatus,
}) async {
  var hadErrors = false;
  final notificationSessionId = 'webrtc-recv-${const Uuid().v4()}';
  var notificationStarted = false;
  try {
    final latestSettings = ref.read(settingsProvider);
    final selectedIds = selectedMap.keys.toSet();
    final totalBytes = selectedIds.fold<int>(0, (sum, id) => sum + (filesById[id]?.size ?? 0));
    var receivedBytes = 0;
    final startTime = DateTime.now().millisecondsSinceEpoch;

    await controller.sendSelection(selection: selectedIds);
    onStatus(const RTCStatus.sending());

    try {
      TransferNotification.start(sessionId: notificationSessionId, receiving: true);
      notificationStarted = true;
    } catch (_) {}

    final destinationDir = await _resolveWritableDestinationDir(latestSettings.destination);

    await for (final fileReceiver in controller.listenReceiving()) {
      final fileId = await fileReceiver.getFileId();
      final meta = filesById[fileId];
      final rawName = selectedMap[fileId] ?? meta?.fileName ?? 'file_$fileId';
      final safeName = _sanitizeFileName(rawName);
      final savePath = await _findAvailablePath(destinationDir, safeName);

      IOSink? sink;
      try {
        sink = File(savePath).openWrite();
        await for (final chunk in fileReceiver.receive()) {
          sink.add(chunk);
          receivedBytes += chunk.length;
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
        }
        await sink.flush();
        await sink.close();
        sink = null;

        await controller.sendFileStatus(
          status: RTCSendFileResponse(id: fileId, success: true),
        );

        if (latestSettings.saveToHistory && meta != null) {
          await ref
              .redux(receiveHistoryProvider)
              .dispatchAsync(
                AddHistoryEntryAction(
                  entryId: fileId,
                  fileName: p.basename(savePath),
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
      } catch (e) {
        hadErrors = true;
        _logger.warning('Failed receiving WebRTC file $safeName', e);
        if (sink != null) {
          await sink.close();
        }
        try {
          await controller.sendFileStatus(
            status: RTCSendFileResponse(id: fileId, success: false, error: e.toString()),
          );
        } catch (_) {}
      }
    }

    onStatus(hadErrors ? const RTCStatus.error('部分文件接收失败') : const RTCStatus.finished());
  } catch (e) {
    _logger.warning('WebRTC receive session error', e);
    onStatus(RTCStatus.error(e.toString()));
  } finally {
    if (notificationStarted) {
      try {
        TransferNotification.stop(notificationSessionId);
      } catch (_) {}
    }
  }
}

Future<String> _resolveWritableDestinationDir(String? configured) async {
  if (configured != null && configured.isNotEmpty) {
    var candidate = configured;
    if (candidate.startsWith('content://')) {
      final treePath = ContentUriHelper.getPathFromTreeUri(candidate);
      if (treePath != null && treePath.startsWith('primary:')) {
        candidate = '/storage/emulated/0/${treePath.substring('primary:'.length)}';
      } else {
        _logger.warning('Unsupported content URI destination for WebRTC receive ($configured); falling back to default directory.');
        final fallback = await getDefaultDestinationDirectory();
        await Directory(fallback).create(recursive: true);
        return fallback;
      }
    }
    try {
      await Directory(candidate).create(recursive: true);
      return candidate;
    } catch (e) {
      _logger.warning('Configured destination directory is not writable ($candidate); falling back to default directory.', e);
    }
  }
  final fallback = await getDefaultDestinationDirectory();
  await Directory(fallback).create(recursive: true);
  return fallback;
}

String _sanitizeFileName(String raw) {
  final stripped = raw.replaceAll('\\', '/').split('/').where((seg) => seg.isNotEmpty && seg != '.' && seg != '..').join('_');
  final cleaned = stripped.replaceAll(RegExp(r'[<>:"|?*\x00-\x1f]'), '_').trim();
  return cleaned.isEmpty ? 'received_file' : cleaned;
}

Future<String> _findAvailablePath(String directory, String fileName) async {
  final candidate = p.join(directory, fileName);
  if (!await File(candidate).exists()) {
    return candidate;
  }
  final ext = p.extension(fileName);
  final base = p.basenameWithoutExtension(fileName);
  for (var i = 1; i < 10000; i++) {
    final next = p.join(directory, '$base ($i)$ext');
    if (!await File(next).exists()) {
      return next;
    }
  }
  return p.join(directory, '${DateTime.now().millisecondsSinceEpoch}_$fileName');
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
