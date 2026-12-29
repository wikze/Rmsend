import 'dart:async';

import 'package:localsend_isolates/model/dto/file_dto.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';

class _IncomingTransferActionEntry {
  final FutureOr<void> Function() onAccept;
  final FutureOr<void> Function() onDecline;

  const _IncomingTransferActionEntry({
    required this.onAccept,
    required this.onDecline,
  });
}

final Map<String, _IncomingTransferActionEntry> _activeActions = {};

void registerIncomingTransferActions({
  required String sessionId,
  required FutureOr<void> Function() onAccept,
  required FutureOr<void> Function() onDecline,
}) {
  _activeActions[sessionId] = _IncomingTransferActionEntry(
    onAccept: onAccept,
    onDecline: onDecline,
  );
}

void unregisterIncomingTransferActions(String sessionId) {
  _activeActions.remove(sessionId);
}

Future<void> dispatchIncomingTransferAction(String sessionId, String action) async {
  final entry = _activeActions[sessionId];
  if (entry == null) {
    return;
  }
  if (action == 'accept') {
    await entry.onAccept();
  } else if (action == 'decline') {
    await entry.onDecline();
  }
}

int webrtcLiveNotificationId(String sessionId) => 100000 + (sessionId.hashCode & 0x1fffffff);

int lanLiveNotificationId(String sessionId) => 100000 + ((sessionId.hashCode ^ 0x55aa55aa) & 0x1fffffff);

String formatIncomingFileSummary(List<FileDto> files) {
  if (files.isEmpty) {
    return '请求发送文件';
  }
  final totalBytes = files.fold<int>(0, (sum, f) => sum + f.size);
  if (files.length == 1) {
    return '${files.first.fileName} (${totalBytes.asReadableFileSize})';
  }
  return '${files.length} 个文件 (${totalBytes.asReadableFileSize})';
}
