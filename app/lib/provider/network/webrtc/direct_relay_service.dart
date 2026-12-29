import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/state/wan_transfer_state.dart';
import 'package:localsend_app/pages/receive_page.dart';
import 'package:localsend_app/pages/wan_progress_page.dart';
import 'package:localsend_app/provider/favorites_provider.dart';
import 'package:localsend_app/provider/network/wan_transfer_provider.dart';
import 'package:localsend_app/provider/network/webrtc/file_fallback_service.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/provider/receive_history_provider.dart';
import 'package:localsend_app/provider/selection/selected_receiving_files_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart';
import 'package:localsend_app/util/native/cross_file_reader.dart';
import 'package:localsend_app/util/native/incoming_file_saver.dart';
import 'package:localsend_app/util/native/incoming_transfer_notification.dart';
import 'package:localsend_isolates/model/dto/file_dto.dart' as dart_model;
import 'package:localsend_isolates/model/session_status.dart';
import 'package:localsend_isolates/rust/api/crypto.dart' as crypto;
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';
import 'package:logging/logging.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';
import 'package:uuid/uuid.dart';

final _logger = Logger('DirectRelay');
const _uuid = Uuid();
const _relayChunkSize = 256 * 1024; // 256 KiB plaintext chunks
const _relayBatchSize = 4 * _relayChunkSize; // 1 MiB plaintext per Rust call
const _relayFrameHeaderBytes = 4;
const _relayTagBytes = 16;
final Uint8List _relayEofFrame = Uint8List(_relayFrameHeaderBytes);

final directRelayProvider = Provider<DirectRelayService>((ref) => DirectRelayService(ref));

class DirectRelayUnsupportedException implements Exception {
  final String message;

  const DirectRelayUnsupportedException([this.message = '当前服务器不支持二进制直传']);

  @override
  String toString() => message;
}

class DirectRelayDeclinedException implements Exception {
  const DirectRelayDeclinedException();

  @override
  String toString() => '对方已拒绝接收';
}

class _RelayReceiveCancelled implements Exception {
  const _RelayReceiveCancelled();
}

String _friendlyRelayError(Object error) {
  return error.toString().replaceFirst(RegExp(r'^(Bad state: |Exception: |StateError: )'), '');
}

bool _isAppInForeground() {
  final state = WidgetsBinding.instance.lifecycleState;
  return state == null || state == AppLifecycleState.resumed;
}

/// Converts a signaling WebSocket URL (`ws://.../v1/ws` or `wss://.../rmsend/v1/ws`)
/// into the corresponding HTTP binary relay endpoint (`http://.../v1/relay/<relayId>`).
Uri? buildDirectRelayUri(String serverUrl, String relayId) {
  final uri = Uri.tryParse(serverUrl.trim());
  if (uri == null || uri.host.isEmpty) {
    return null;
  }
  final scheme = switch (uri.scheme.toLowerCase()) {
    'ws' => 'http',
    'wss' => 'https',
    _ => null,
  };
  if (scheme == null) {
    return null;
  }
  var path = uri.path.replaceAll(RegExp(r'/+$'), '');
  if (path.endsWith('/v1/ws')) {
    path = path.substring(0, path.length - '/v1/ws'.length);
  }
  final nextPath = '$path/v1/relay/$relayId';
  return Uri(
    scheme: scheme,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: nextPath,
  );
}

Uint8List _randomBytes(int length) {
  final rng = Random.secure();
  return Uint8List.fromList(List<int>.generate(length, (_) => rng.nextInt(256)));
}

String _hexLower(Uint8List bytes) {
  final buf = StringBuffer();
  for (final b in bytes) {
    buf.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return buf.toString();
}

/// Builds one wire frame: a 4-byte big-endian ciphertext length followed by
/// the ciphertext (+16-byte Poly1305 tag). Header and ciphertext share one
/// buffer so the upload loop can issue a single [HttpClientRequest.add] per
/// chunk instead of two small writes.
Uint8List buildRelayFrame(Uint8List cipher) {
  final frame = Uint8List(_relayFrameHeaderBytes + cipher.length);
  ByteData.sublistView(frame).setUint32(0, cipher.length, Endian.big);
  frame.setRange(_relayFrameHeaderBytes, frame.length, cipher);
  return frame;
}

/// Exact number of bytes the relay upload body occupies on the wire for a
/// plaintext of [plainTextLength] bytes, including every frame header, AEAD
/// tag and the trailing 4-byte zero-length EOF frame.
///
/// Only use this for a length that is known to be exact (in-memory bytes or a
/// regular file's stat size); an inaccurate Content-Length would truncate or
/// stall the request on providers that misreport content:// sizes.
int relayEncodedLength(int plainTextLength) {
  if (plainTextLength <= 0) {
    return _relayFrameHeaderBytes;
  }
  final chunks = (plainTextLength + _relayChunkSize - 1) ~/ _relayChunkSize;
  return plainTextLength + chunks * (_relayFrameHeaderBytes + _relayTagBytes) + _relayFrameHeaderBytes;
}

/// Returns the exact plaintext byte count of [file] when it can be established
/// locally, or null when the size must be treated as untrusted (Android
/// content:// providers may report a size that differs from the actual bytes).
Future<int?> resolveExactRelayPlaintextLength(CrossFile file) async {
  final rawBytes = file.bytes;
  if (rawBytes != null) {
    return rawBytes.length;
  }
  final path = file.path;
  if (path == null || path.isEmpty || path.startsWith('content://')) {
    return null;
  }
  try {
    return await File(path).length();
  } catch (_) {
    return null;
  }
}

String _sanitizeFileName(String raw) {
  final stripped = raw.replaceAll('\\', '/').split('/').where((seg) => seg.isNotEmpty && seg != '.' && seg != '..').join('_');
  final cleaned = stripped.replaceAll(RegExp(r'[<>:"|?*\x00-\x1f]'), '_').trim();
  return cleaned.isEmpty ? 'received_file' : cleaned;
}

class _PendingRelaySession {
  final Completer<List<String>?> acceptCompleter = Completer<List<String>?>();
  final Completer<String?> doneCompleter = Completer<String?>();

  /// Set when the receiver reports a failure before ever accepting the offer
  /// (for example its accept frame could not be sent). The sender then fails
  /// fast with this reason instead of waiting for the 60 s accept timeout.
  String? preAcceptError;
}

/// End-to-end encrypted direct HTTP binary streaming relay over the user's own
/// signaling server (`/v1/relay/{id}` or `/rmsend/v1/relay/{id}`).
///
/// The server never sees plaintext file contents or encryption keys, never writes
/// to disk, and immediately prompts the receiver with the confirmation UI +
/// Android Live Updates notification without any ICE hole-punching delay.
class DirectRelayService {
  final Ref _ref;
  final Map<String, _PendingRelaySession> _pending = {};
  final Map<String, _IncomingRelaySession> _incomingRelays = {};

  DirectRelayService(this._ref);

  void _removeIncoming(_IncomingRelaySession session) {
    if (identical(_incomingRelays[session.tid], session)) {
      _incomingRelays.remove(session.tid);
    }
  }

  Future<void> sendFilesViaDirectRelay({
    required LsSignalingConnection connection,
    required ChannelConfig channelConfig,
    required List<int>? e2eKey,
    required String targetSignalingId,
    required List<CrossFile> files,
    required WanTransferSession session,
    String? tid,
  }) async {
    final relayTid = tid ?? _uuid.v4();
    final transferKey = _randomBytes(32);
    final noncePrefix = _randomBytes(4);
    final relayToken = _hexLower(_randomBytes(32));

    final sessionFiles = session.value.files;
    final fileEntries = <({String id, CrossFile file, String mime})>[];
    for (var i = 0; i < files.length; i++) {
      final file = files[i];
      fileEntries.add((
        id: i < sessionFiles.length ? sessionFiles[i].id : _uuid.v4(),
        file: file,
        mime: lookupMimeType(file.name) ?? 'application/octet-stream',
      ));
    }

    final pending = _PendingRelaySession();
    _pending[relayTid] = pending;
    final fallback = _ref.read(fileFallbackProvider);
    var offerSent = false;
    var succeeded = false;
    HttpClient? activeClient;
    HttpClientRequest? activeRequest;
    CrossFileChunkReader? activeReader;

    unawaited(
      session.cancelFuture.then((_) {
        final reader = activeReader;
        if (reader != null) {
          // Do not wait for a stalled content:// read before aborting the HTTP
          // request: cancel() wakes nextChunk() with null immediately.
          unawaited(reader.cancel());
        }
        try {
          activeRequest?.abort();
        } catch (_) {}
        try {
          activeClient?.close(force: true);
        } catch (_) {}
      }),
    );

    try {
      if (session.isCancelled || session.isTerminal) {
        return;
      }
      session.setRoute('服务器直传');
      session.setPhase(WanTransferPhase.waitingAccept);
      await fallback.sendControlFrame(
        connection: connection,
        config: channelConfig,
        e2eKey: e2eKey,
        targetSignalingId: targetSignalingId,
        body: {
          't': 'relay_offer',
          'tid': relayTid,
          'token': relayToken,
          'key': base64Encode(transferKey),
          'np': base64Encode(noncePrefix),
          'files': [
            for (final entry in fileEntries)
              {
                'id': entry.id,
                'name': p.basename(entry.file.name),
                'size': entry.file.size,
                'mime': entry.mime,
              },
          ],
        },
      );
      offerSent = true;
      if (session.isCancelled) {
        return;
      }

      final selectedIds =
          await Future.any<List<String>?>([
            pending.acceptCompleter.future,
            session.cancelFuture.then<List<String>?>((_) => null),
          ]).timeout(
            const Duration(seconds: 60),
            onTimeout: () => throw StateError('等待对方确认超时'),
          );
      if (session.isCancelled) {
        return;
      }
      if (selectedIds == null) {
        throw const DirectRelayDeclinedException();
      }
      final preAcceptError = pending.preAcceptError;
      if (preAcceptError != null) {
        throw StateError(preAcceptError);
      }
      if (selectedIds.isEmpty) {
        throw StateError('对方未选择任何文件');
      }

      session.restrictToFiles(selectedIds.toSet());
      session.setPhase(WanTransferPhase.transferring);
      final selectedEntries = fileEntries.where((e) => selectedIds.contains(e.id)).toList();
      final denom = selectedEntries.fold<int>(0, (sum, e) => sum + e.file.size);
      final effectiveDenom = denom > 0 ? denom : 1;
      var overallSent = 0;

      final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
      activeClient = client;
      try {
        for (var idx = 0; idx < selectedEntries.length; idx++) {
          if (session.isCancelled) {
            return;
          }
          final entry = selectedEntries[idx];
          final relayId = '${relayTid}_$idx';
          final uri = buildDirectRelayUri(channelConfig.serverUrl, relayId);
          if (uri == null) {
            throw const DirectRelayUnsupportedException('无法解析服务器直传地址');
          }

          // Only pin Content-Length when the plaintext size is locally exact.
          // content:// providers may report a size that differs from the
          // actual stream length; those requests stay chunked so they can
          // never be truncated or stalled by an inaccurate header.
          final exactPlainLength = await resolveExactRelayPlaintextLength(entry.file);
          final request = await client.postUrl(uri);
          activeRequest = request;
          if (exactPlainLength != null) {
            request.contentLength = relayEncodedLength(exactPlainLength);
          }
          request.headers.set('x-relay-token', relayToken);
          request.headers.set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
          if (channelConfig.serverToken.trim().isNotEmpty) {
            request.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${channelConfig.serverToken.trim()}');
          }

          var chunkIndex = 0;
          var fileSent = 0;
          final reader = CrossFileChunkReader.open(entry.file, bufferSize: wanSourceBufferSize);
          activeReader = reader;
          try {
            while (true) {
              if (session.isCancelled) {
                request.abort();
                return;
              }
              // Read and encrypt up to 1 MiB (four 256 KiB AEAD blocks) per
              // Rust call: the core splits it into identical wire frames, so
              // Dart<->Rust round trips drop by 4x and each frame is still
              // written together with its 4-byte length header.
              final chunk = await reader.nextChunk(_relayBatchSize);
              if (chunk == null) {
                break;
              }
              if (session.isCancelled) {
                request.abort();
                return;
              }
              final frames = await crypto.encryptRelayFrames(
                key: transferKey,
                noncePrefix: noncePrefix,
                firstChunkIndex: BigInt.from(chunkIndex),
                aad: relayId,
                plaintext: chunk,
              );
              chunkIndex += (chunk.length + _relayChunkSize - 1) ~/ _relayChunkSize;
              request.add(frames);
              overallSent += chunk.length;
              fileSent += chunk.length;
              session.reportProgress(
                overallSent.clamp(0, effectiveDenom),
                currentFileId: entry.id,
                currentFileTransferredBytes: fileSent > entry.file.size ? entry.file.size : fileSent,
              );
            }
          } finally {
            if (identical(activeReader, reader)) {
              activeReader = null;
            }
            await reader.cancel();
          }
          if (session.isCancelled) {
            return;
          }
          if (exactPlainLength != null && fileSent != exactPlainLength) {
            request.abort();
            throw StateError('文件内容在上传期间发生变化，请重试');
          }

          // EOF sentinel (0-length frame). No explicit flush: close() sends
          // the buffered tail and ends the request in one go.
          request.add(_relayEofFrame);
          final response = await request.close();
          activeRequest = null;
          await response.drain<void>();
          if (response.statusCode == HttpStatus.notFound) {
            throw const DirectRelayUnsupportedException();
          }
          if (response.statusCode < 200 || response.statusCode >= 300) {
            throw StateError('服务器直传失败 (HTTP ${response.statusCode})');
          }
        }
      } finally {
        activeClient = null;
        client.close(force: true);
      }
      if (session.isCancelled) {
        return;
      }

      session.setPhase(WanTransferPhase.verifying);
      final doneErr =
          await Future.any<String?>([
            pending.doneCompleter.future,
            session.cancelFuture.then<String?>((_) => null),
          ]).timeout(
            const Duration(seconds: 30),
            onTimeout: () => '等待对方接收完成确认超时',
          );
      if (session.isCancelled) {
        return;
      }
      if (doneErr != null) {
        throw StateError(doneErr);
      }
      succeeded = true;
      session.complete();
    } finally {
      _pending.remove(relayTid);
      if (offerSent && !succeeded) {
        // Best effort: tell the receiver to abort its pending prompt / partial
        // file instead of waiting for the server's 45 s relay timeout.
        try {
          // Best effort must never hold the original error hostage to a
          // back-pressured signaling writer.
          await fallback
              .sendControlFrame(
                connection: connection,
                config: channelConfig,
                e2eKey: e2eKey,
                targetSignalingId: targetSignalingId,
                body: {
                  't': 'relay_cancel',
                  'tid': relayTid,
                },
              )
              .timeout(const Duration(seconds: 2));
        } catch (e) {
          _logger.warning('Failed sending relay_cancel for $relayTid', e);
        }
      }
    }
  }

  Future<void> handleIncomingControlFrame({
    required ChannelConfig config,
    required List<int>? e2eKey,
    required WsServerRelayTextMessage relayed,
    required Map<String, dynamic> map,
  }) async {
    final type = map['t'] as String?;
    final tid = map['tid'] as String?;
    if (type == null || tid == null || tid.isEmpty) {
      return;
    }

    switch (type) {
      case 'relay_accept':
        final pending = _pending[tid];
        if (pending != null && !pending.acceptCompleter.isCompleted) {
          final rawIds = map['ids'];
          final ids = rawIds is List ? rawIds.whereType<String>().toList() : <String>[];
          pending.acceptCompleter.complete(ids);
        }
      case 'relay_decline':
        final pending = _pending[tid];
        if (pending != null && !pending.acceptCompleter.isCompleted) {
          pending.acceptCompleter.complete(null);
        }
      case 'relay_done':
        final pending = _pending[tid];
        if (pending != null) {
          final ok = map['ok'] == true;
          final error = ok ? null : ((map['err'] as String?) ?? '对方接收失败');
          if (!ok && !pending.acceptCompleter.isCompleted) {
            // Receiver failed before sending relay_accept: wake up the sender's
            // accept await immediately with the real reason.
            pending.preAcceptError = error ?? '对方接收失败';
            pending.acceptCompleter.complete(const <String>[]);
          }
          if (!pending.doneCompleter.isCompleted) {
            pending.doneCompleter.complete(error);
          }
        }
      case 'relay_cancel':
        await _incomingRelays[tid]?.cancelFromPeer();
      case 'relay_offer':
        await _handleRelayOffer(
          config: config,
          e2eKey: e2eKey,
          relayed: relayed,
          map: map,
          tid: tid,
        );
    }
  }

  Future<void> _handleRelayOffer({
    required ChannelConfig config,
    required List<int>? e2eKey,
    required WsServerRelayTextMessage relayed,
    required Map<String, dynamic> map,
    required String tid,
  }) async {
    if (_incomingRelays.containsKey(tid)) {
      return;
    }
    final relayToken = (map['token'] as String?) ?? '';
    final keyB64 = (map['key'] as String?) ?? '';
    final npB64 = (map['np'] as String?) ?? '';
    final rawFiles = map['files'];
    if (relayToken.isEmpty || keyB64.isEmpty || npB64.isEmpty || rawFiles is! List || rawFiles.isEmpty) {
      return;
    }

    final Uint8List transferKey;
    final Uint8List noncePrefix;
    try {
      transferKey = base64Decode(keyB64);
      noncePrefix = base64Decode(npB64);
    } catch (_) {
      return;
    }
    if (transferKey.length != 32 || noncePrefix.length != 4) {
      return;
    }

    final files = <dart_model.FileDto>[];
    for (final item in rawFiles) {
      if (item is! Map) continue;
      final id = item['id'] as String?;
      final name = item['name'] as String?;
      final size = (item['size'] as num?)?.toInt();
      final mime = (item['mime'] as String?) ?? 'application/octet-stream';
      if (id == null || name == null || size == null || size < 0) continue;
      files.add(
        dart_model.FileDto(
          id: id,
          fileName: name,
          size: size,
          fileType: dart_model.decodeFromMime(mime),
          hash: null,
          preview: null,
          metadata: null,
        ),
      );
    }
    if (files.isEmpty) {
      return;
    }

    final senderAlias = relayed.sender.alias;
    final senderId = relayed.sender.id.uuid;
    final settings = _ref.read(settingsProvider);
    final favorites = _ref.read(favoritesProvider);
    final autoAccept = settings.quickSave || (settings.quickSaveFromFavorites && favorites.any((f) => f.fingerprint == relayed.sender.token));

    final incoming = _IncomingRelaySession(
      service: this,
      tid: tid,
      config: config,
      e2eKey: e2eKey,
      senderId: senderId,
      senderAlias: senderAlias,
      relayToken: relayToken,
      transferKey: transferKey,
      noncePrefix: noncePrefix,
      files: files,
      liveNotificationId: webrtcLiveNotificationId(tid),
      summary: formatIncomingFileSummary(files),
    );
    _incomingRelays[tid] = incoming;

    if (autoAccept) {
      unawaited(incoming.startAccept({for (final f in files) f.id: f.fileName}, closePrompt: false));
      return;
    }

    final vm = ViewProvider((ref) {
      return ReceivePageVm(
        status: SessionStatus.waiting,
        sender: relayed.sender.toDevice(config),
        showSenderInfo: true,
        files: files,
        message: null,
        onAccept: () {
          final selectedMap = Map<String, String>.from(_ref.read(selectedReceivingFilesProvider));
          unawaited(incoming.startAccept(selectedMap));
        },
        onDecline: () => incoming.declineOffer(),
        onClose: () {
          incoming.markPageClosed();
          incoming.popIfPossible();
        },
      );
    });

    final ctx = Routerino.context;
    ctx.notifier(selectedReceivingFilesProvider).setFiles(files);
    registerIncomingTransferActions(
      sessionId: tid,
      onAccept: () => incoming.startAccept({for (final f in files) f.id: f.fileName}),
      onDecline: () => incoming.declineOffer(popPrompt: true),
    );
    unawaited(
      showTransferLiveNotificationAndroid(
        notificationId: incoming.liveNotificationId,
        sessionId: tid,
        phase: 'waiting',
        title: '收到文件 · $senderAlias',
        body: incoming.summary,
        shortText: '收到文件',
        showActions: true,
      ),
    );
    // ignore: unawaited_futures
    ctx.push(() => ReceivePage(vm));
  }
}

/// Cancellable state of one incoming direct-relay offer / reception.
class _IncomingRelaySession {
  final DirectRelayService service;
  final String tid;
  final ChannelConfig config;
  final List<int>? e2eKey;
  final String senderId;
  final String senderAlias;
  final String relayToken;
  final Uint8List transferKey;
  final Uint8List noncePrefix;
  final List<dart_model.FileDto> files;
  final int liveNotificationId;
  final String summary;

  bool _decided = false;
  bool _finished = false;
  bool _pageClosed = false;

  /// `null` while running; `'peer'` for sender cancellation; `'user'` for
  /// receiver cancellation; `'declined'` for an explicit decline.
  String? _cancelReason;
  HttpClient? _client;
  HttpClientRequest? _activeRequest;
  IncomingFileHandle? _activeTarget;
  WanTransferSession? _wan;

  _IncomingRelaySession({
    required this.service,
    required this.tid,
    required this.config,
    required this.e2eKey,
    required this.senderId,
    required this.senderAlias,
    required this.relayToken,
    required this.transferKey,
    required this.noncePrefix,
    required this.files,
    required this.liveNotificationId,
    required this.summary,
  });

  Ref get _ref => service._ref;

  Future<void> _sendControl(Map<String, dynamic> body) {
    // Never keep the connection object that delivered relay_offer: the
    // signaling loop replaces it whenever the WAN WebSocket reconnects.
    // Resolve the live connection at send time and wait for a fresh one if the
    // previous socket was already closed (for example after MIUI froze us).
    return sendViaCurrentSignalingConnection<void>(
      _ref,
      config.id,
      (connection) => _ref
          .read(fileFallbackProvider)
          .sendControlFrame(
            connection: connection,
            config: config,
            e2eKey: e2eKey,
            targetSignalingId: senderId,
            body: body,
          ),
      operation: 'DirectRelay ${body['t']}',
      // A user/peer cancellation while we wait for reconnection should abort
      // relay_accept instead of accepting a transfer the user closed. Decline
      // and completion notices must still be sendable after _cancelReason is set.
      isCancelled: () => body['t'] == 'relay_accept' && _cancelReason != null,
    );
  }

  void markPageClosed() {
    _pageClosed = true;
  }

  void popIfPossible() {
    if (_pageClosed) {
      return;
    }
    final ctx = Routerino.context;
    if (Navigator.of(ctx).canPop()) {
      Navigator.of(ctx).pop();
    }
  }

  void _finishAndUnregister() {
    _finished = true;
    service._removeIncoming(this);
  }

  Future<void> _sendRelayDecline() async {
    try {
      await _sendControl({'t': 'relay_decline', 'tid': tid});
    } catch (e) {
      _logger.warning('Failed sending relay_decline', e);
    }
  }

  /// Sender cancelled (`relay_cancel`): close the pending prompt or abort the
  /// running reception immediately, deleting any partial / 0-byte file.
  Future<void> cancelFromPeer() async {
    if (_finished || _cancelReason != null) {
      return;
    }
    _cancelReason = 'peer';
    if (!_decided) {
      _decided = true;
      _finishAndUnregister();
      unregisterIncomingTransferActions(tid);
      unawaited(cancelTransferLiveNotificationAndroid(notificationId: liveNotificationId));
      popIfPossible();
      _pageClosed = true;
      return;
    }
    _wan?.markCancelled(reason: '对方已取消发送');
    try {
      _activeRequest?.abort();
    } catch (_) {}
    try {
      _client?.close(force: true);
    } catch (_) {}
  }

  /// Receiver tapped "取消接收" on the progress page.
  Future<void> _cancelByUser() async {
    if (_finished || _cancelReason != null) {
      return;
    }
    _cancelReason = 'user';
    try {
      _activeRequest?.abort();
    } catch (_) {}
    try {
      _client?.close(force: true);
    } catch (_) {}
  }

  void declineOffer({bool popPrompt = false}) {
    if (_finished) {
      return;
    }
    unregisterIncomingTransferActions(tid);
    unawaited(cancelTransferLiveNotificationAndroid(notificationId: liveNotificationId));
    if (popPrompt) {
      popIfPossible();
    }
    _pageClosed = true;
    if (!_decided) {
      _decided = true;
      _cancelReason = 'declined';
      _finishAndUnregister();
      unawaited(_sendRelayDecline());
    }
  }

  Future<void> startAccept(Map<String, String> selectedMap, {bool closePrompt = true}) async {
    if (_decided || _finished) {
      return;
    }
    _decided = true;
    unregisterIncomingTransferActions(tid);
    if (closePrompt) {
      popIfPossible();
    } else {
      _pageClosed = true;
    }

    final selectedEntries = files.where((f) => selectedMap.containsKey(f.id)).toList();
    if (selectedEntries.isEmpty) {
      _cancelReason = 'declined';
      _finishAndUnregister();
      unawaited(cancelTransferLiveNotificationAndroid(notificationId: liveNotificationId));
      unawaited(_sendRelayDecline());
      return;
    }

    final names = selectedEntries.map((f) => selectedMap[f.id] ?? f.fileName).join('、');
    final totalBytes = selectedEntries.fold<int>(0, (sum, f) => sum + f.size);
    final wanService = _ref.read(wanTransferProvider);
    final wan = wanService.createSession(
      sessionId: tid,
      direction: WanTransferDirection.receive,
      peerAlias: senderAlias,
      channelName: config.name,
      routeLabel: '服务器直传',
      phase: WanTransferPhase.preparing,
      files: [
        for (final meta in selectedEntries)
          WanTransferFileState(
            id: meta.id,
            name: selectedMap[meta.id] ?? meta.fileName,
            size: meta.size,
            fileType: meta.fileType,
          ),
      ],
    );
    _wan = wan;
    wan.onCancel = () => unawaited(_cancelByUser());

    if (closePrompt || _isAppInForeground()) {
      unawaited(Routerino.context.push(() => WanProgressPage(sessionId: tid)));
    }
    unawaited(
      showTransferLiveNotificationAndroid(
        notificationId: liveNotificationId,
        sessionId: tid,
        phase: 'progress',
        title: '正在接收 · $senderAlias',
        body: summary,
        shortText: '0%',
        progress: 0,
      ),
    );

    var receivedBytes = 0;
    var lastLiveUpdate = DateTime.fromMillisecondsSinceEpoch(0);
    String? errorText;

    try {
      try {
        await _sendControl({
          't': 'relay_accept',
          'tid': tid,
          'ids': [for (final meta in selectedEntries) meta.id],
        });
        if (_cancelReason != null) {
          throw const _RelayReceiveCancelled();
        }
        wan.setPhase(WanTransferPhase.transferring);

        final latestSettings = _ref.read(settingsProvider);
        final destinationDir = await resolveIncomingDestinationDirectory(latestSettings.destination);
        final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
        _client = client;
        try {
          for (var idx = 0; idx < selectedEntries.length; idx++) {
            if (_cancelReason != null) {
              throw const _RelayReceiveCancelled();
            }
            final meta = selectedEntries[idx];
            final relayId = '${tid}_$idx';
            final uri = buildDirectRelayUri(config.serverUrl, relayId);
            if (uri == null) {
              throw StateError('无法解析服务器直传地址');
            }

            final req = await client.getUrl(uri);
            _activeRequest = req;
            req.headers.set('x-relay-token', relayToken);
            if (config.serverToken.trim().isNotEmpty) {
              req.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${config.serverToken.trim()}');
            }
            final resp = await req.close();
            _activeRequest = null;
            if (resp.statusCode < 200 || resp.statusCode >= 300) {
              await resp.drain<void>();
              throw StateError('下载直传流失败 (HTTP ${resp.statusCode})');
            }

            final safeName = _sanitizeFileName(selectedMap[meta.id] ?? meta.fileName);
            final target = await openIncomingFile(destinationDirectory: destinationDir, fileName: safeName);
            _activeTarget = target;
            try {
              if (_cancelReason != null) {
                throw const _RelayReceiveCancelled();
              }
              final reader = RelayFrameStreamReader(resp);
              try {
                var chunkIndex = 0;
                var fileReceived = 0;
                while (true) {
                  final lenBytes = await reader.readExact(4);
                  if (lenBytes == null) {
                    throw StateError('直传流意外中断');
                  }
                  final frameLen = ByteData.sublistView(lenBytes).getUint32(0, Endian.big);
                  if (frameLen == 0) {
                    break;
                  }
                  if (frameLen > _relayChunkSize + 1024) {
                    throw StateError('非法直传帧长度：$frameLen');
                  }
                  final cipher = await reader.readExact(frameLen);
                  if (cipher == null) {
                    throw StateError('直传帧数据不完整');
                  }
                  final plain = await crypto.decryptRelayChunk(
                    key: transferKey,
                    noncePrefix: noncePrefix,
                    chunkIndex: BigInt.from(chunkIndex++),
                    aad: relayId,
                    ciphertext: cipher,
                  );
                  if (_cancelReason != null) {
                    throw const _RelayReceiveCancelled();
                  }
                  await target.add(plain);
                  receivedBytes += plain.length;
                  fileReceived += plain.length;
                  wan.reportProgress(
                    receivedBytes,
                    currentFileId: meta.id,
                    currentFileTransferredBytes: fileReceived,
                  );

                  final now = DateTime.now();
                  if (now.difference(lastLiveUpdate) >= const Duration(milliseconds: 500)) {
                    lastLiveUpdate = now;
                    final pct = wan.value.progressPercent;
                    final speed = wan.value.speedBytesPerSec;
                    final speedText = speed != null && speed > 0 ? ' · ${speed.asReadableFileSize}/s' : '';
                    unawaited(
                      showTransferLiveNotificationAndroid(
                        notificationId: liveNotificationId,
                        sessionId: tid,
                        phase: 'progress',
                        title: '正在接收 · $senderAlias',
                        body: '$pct% · ${receivedBytes.asReadableFileSize} / ${totalBytes.asReadableFileSize}$speedText',
                        shortText: '$pct%',
                        progress: totalBytes > 0 ? pct : null,
                      ),
                    );
                  }
                }
              } finally {
                // Release the HTTP response subscription on every exit path
                // (EOF sentinel, cancel, decrypt error) before closing client.
                await reader.cancel();
              }

              await target.finish();
              _activeTarget = null;
              final savePath = target.displayPath;
              final savedName = target.fileName;
              wan.markFileSaved(meta.id, savedPath: savePath, savedName: savedName);

              if (latestSettings.saveToHistory) {
                await _ref
                    .redux(receiveHistoryProvider)
                    .dispatchAsync(
                      AddHistoryEntryAction(
                        entryId: meta.id,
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
            } catch (e) {
              await target.abort();
              _activeTarget = null;
              rethrow;
            }
          }
        } finally {
          _activeRequest = null;
          _client = null;
          client.close(force: true);
        }
      } on _RelayReceiveCancelled {
        _logger.info('Direct relay receive cancelled ($_cancelReason) tid=$tid');
      } catch (e) {
        if (_cancelReason == null) {
          errorText = _friendlyRelayError(e);
          _logger.warning('Direct relay receive failed', e);
          wan.fail(errorText);
        } else {
          _logger.info('Direct relay receive aborted after cancel ($_cancelReason) tid=$tid');
        }
      }
    } finally {
      final dangling = _activeTarget;
      _activeTarget = null;
      if (dangling != null) {
        await dangling.abort();
      }
      _finishAndUnregister();
    }

    try {
      if (_cancelReason == null) {
        if (errorText == null && !wan.isTerminal) {
          wan.setPhase(WanTransferPhase.verifying);
          try {
            await _sendControl({'t': 'relay_done', 'tid': tid, 'ok': true}).timeout(const Duration(seconds: 2));
          } catch (e) {
            _logger.warning('Failed sending relay_done ack', e);
          }
          if (!wan.isTerminal && _cancelReason == null) {
            wan.complete();
            unawaited(
              showTransferLiveNotificationAndroid(
                notificationId: liveNotificationId,
                sessionId: tid,
                phase: 'finished',
                title: '文件接收完成 · $senderAlias',
                body: names,
              ),
            );
          }
        } else {
          try {
            await _sendControl({
              't': 'relay_done',
              'tid': tid,
              'ok': false,
              'err': ?errorText,
            }).timeout(const Duration(seconds: 2));
          } catch (e) {
            _logger.warning('Failed sending relay_done ack', e);
          }
          unawaited(
            showTransferLiveNotificationAndroid(
              notificationId: liveNotificationId,
              sessionId: tid,
              phase: 'error',
              title: '文件接收失败 · $senderAlias',
              body: errorText ?? names,
            ),
          );
        }
      } else if (_cancelReason == 'user') {
        try {
          await _sendControl({
            't': 'relay_done',
            'tid': tid,
            'ok': false,
            'err': '对方已取消接收',
          }).timeout(const Duration(seconds: 2));
        } catch (e) {
          _logger.warning('Failed sending relay_done after local cancel', e);
        }
        unawaited(
          showTransferLiveNotificationAndroid(
            notificationId: liveNotificationId,
            sessionId: tid,
            phase: 'error',
            title: '传输已取消 · $senderAlias',
            body: '已取消接收',
          ),
        );
      } else if (_cancelReason == 'peer') {
        unawaited(
          showTransferLiveNotificationAndroid(
            notificationId: liveNotificationId,
            sessionId: tid,
            phase: 'error',
            title: '传输已取消 · $senderAlias',
            body: '对方已取消发送',
          ),
        );
      }
    } finally {
      wan.markFlowDone();
    }
  }
}

/// Pull-based frame reader for the relay response stream.
///
/// Incoming HTTP chunks are kept in a queue and consumed in place: reading the
/// 4-byte frame header never copies or re-coalesces the rest of the buffered
/// ciphertext, and a multi-chunk frame is copied exactly once into its result.
class RelayFrameStreamReader {
  final StreamIterator<List<int>> _iter;
  final ListQueue<Uint8List> _chunks = ListQueue<Uint8List>();
  int _headOffset = 0;
  int _buffered = 0;
  bool _closed = false;

  RelayFrameStreamReader(Stream<List<int>> stream) : _iter = StreamIterator<List<int>>(stream);

  /// Number of bytes received from the stream but not yet returned by
  /// [readExact].
  int get bufferedBytes => _buffered;

  /// Cancels the underlying response stream subscription early. Safe to call
  /// after the stream already ended or after a previous cancel.
  Future<void> cancel() async {
    if (_closed) {
      return;
    }
    _closed = true;
    _chunks.clear();
    _headOffset = 0;
    _buffered = 0;
    try {
      await _iter.cancel();
    } catch (_) {}
  }

  /// Returns exactly [count] bytes, or null when the stream ends before that
  /// many bytes are available (leaving any partial data discarded).
  ///
  /// The returned [Uint8List] may be a zero-copy view into an internal chunk,
  /// so callers must consume it before the next [readExact] or [cancel] call
  /// and must not mutate it.
  Future<Uint8List?> readExact(int count) async {
    if (count < 0) {
      throw ArgumentError.value(count, 'count');
    }
    if (count == 0) {
      return Uint8List(0);
    }
    while (_buffered < count) {
      if (_closed) {
        return null;
      }
      final bool hasMore;
      try {
        hasMore = await _iter.moveNext();
      } catch (_) {
        _closed = true;
        _chunks.clear();
        _headOffset = 0;
        _buffered = 0;
        rethrow;
      }
      if (!hasMore) {
        _closed = true;
        if (_buffered < count) {
          // Incomplete tail frame: report EOF and drop the partial bytes.
          _chunks.clear();
          _headOffset = 0;
          _buffered = 0;
          return null;
        }
        break;
      }
      final current = _iter.current;
      if (current.isEmpty) {
        continue;
      }
      final chunk = current is Uint8List ? current : Uint8List.fromList(current);
      _chunks.addLast(chunk);
      _buffered += chunk.length;
    }

    final head = _chunks.first;
    final headAvailable = head.length - _headOffset;
    if (headAvailable >= count) {
      // Common case: the requested slice lies inside the first queued chunk.
      // Return a view; no copy and the remaining bytes stay untouched.
      final view = Uint8List.sublistView(head, _headOffset, _headOffset + count);
      _headOffset += count;
      _buffered -= count;
      if (_headOffset == head.length) {
        _chunks.removeFirst();
        _headOffset = 0;
      }
      return view;
    }

    // The requested slice spans several network chunks: copy the exact number
    // of requested bytes once into a contiguous result.
    final out = Uint8List(count);
    var written = 0;
    while (written < count) {
      final chunk = _chunks.first;
      final available = chunk.length - _headOffset;
      final take = available < count - written ? available : count - written;
      out.setRange(written, written + take, chunk, _headOffset);
      written += take;
      _headOffset += take;
      _buffered -= take;
      if (_headOffset == chunk.length) {
        _chunks.removeFirst();
        _headOffset = 0;
      }
    }
    return out;
  }
}
