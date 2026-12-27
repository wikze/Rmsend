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
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';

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
  final String _webrtcPrivateKey;
  final Ref _ref;
  bool _decided = false;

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
       _webrtcPrivateKey = webrtcPrivateKey,
       _ref = ref;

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
    final controller = await state.connection.acceptOffer(
      iceServers: notifier._channelConfig.toIceServers(),
      offer: state.offer,
      privateKey: notifier._webrtcPrivateKey,
    );

    controller.listenStatus().listen((status) {
      dispatch(_SetStatusAction(status));
    });

    return state.copyWith(
      controller: controller,
    );
  }

  @override
  void after() {
    // ignore: discarded_futures
    dispatchAsync(_AcceptOfferAction());
  }
}

class _AcceptOfferAction extends AsyncReduxAction<WebRTCReceiveService, WebRTCReceiveState> {
  @override
  Future<WebRTCReceiveState> reduce() async {
    final controller = state.controller;
    if (controller == null) {
      return state;
    }

    final files = await controller.listenFiles();
    final convertedFiles = files.map((e) => e.toFileDto()).toList();
    final filesById = {for (final f in convertedFiles) f.id: f};

    void popIfPossible() {
      final ctx = Routerino.context;
      if (Navigator.of(ctx).canPop()) {
        Navigator.of(ctx).pop();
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
          if (notifier._decided) return;
          notifier._decided = true;
          final selectedMap = Map<String, String>.from(notifier._ref.read(selectedReceivingFilesProvider));
          unawaited(
            _receiveSelectedFiles(
              controller: controller,
              selectedMap: selectedMap,
              filesById: filesById,
              senderAlias: current.offer.peer.alias,
              ref: notifier._ref,
              onStatus: (s) => dispatch(_SetStatusAction(s)),
            ),
          );
        },
        onDecline: () {
          if (notifier._decided) return;
          notifier._decided = true;
          unawaited(controller.decline());
          popIfPossible();
        },
        onClose: popIfPossible,
      );
    });

    // ignore: use_build_context_synchronously
    Routerino.context.notifier(selectedReceivingFilesProvider).setFiles(convertedFiles);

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
  try {
    final latestSettings = ref.read(settingsProvider);
    final selectedIds = selectedMap.keys.toSet();
    await controller.sendSelection(selection: selectedIds);
    onStatus(const RTCStatus.sending());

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
        await controller.sendFileStatus(
          status: RTCSendFileResponse(id: fileId, success: false, error: e.toString()),
        );
      }
    }

    onStatus(hadErrors ? const RTCStatus.error('部分文件接收失败') : const RTCStatus.finished());
  } catch (e) {
    _logger.warning('WebRTC receive session error', e);
    onStatus(RTCStatus.error(e.toString()));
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
