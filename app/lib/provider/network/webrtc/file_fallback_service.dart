import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart' as dart_crypto;
import 'package:flutter/material.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/network/webrtc/direct_relay_service.dart';
import 'package:localsend_app/provider/receive_history_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart';
import 'package:localsend_app/util/native/cross_file_reader.dart';
import 'package:localsend_app/util/native/incoming_file_saver.dart';
import 'package:localsend_app/widget/wan_transfer_pill.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/rust/api/crypto.dart' as crypto;
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';
import 'package:uuid/uuid.dart';

final _logger = Logger('FileFallback');
const _uuid = Uuid();

/// Hard cap for encrypted small-file fallback over signaling (strictly fallback only).
const maxSignalingFileFallbackBytes = 2 * 1024 * 1024;

/// Cap for instant E2E-encrypted WebSocket fast-path on self-hosted `ws` channels (never public MQTT).
const maxWsFastPathFileBytes = 512 * 1024;
const fallbackChunkSizeBytes = 24 * 1024;
const maxFallbackChunkCount = 100;

final fileFallbackProvider = Provider<FileFallbackService>((ref) => FileFallbackService(ref));

class _IncomingFallbackTransfer {
  final String transferId;
  final String fileName;
  final int size;
  final String sha256Hex;
  final int totalChunks;
  final String senderAlias;
  final String senderId;
  final List<Uint8List?> parts;
  DateTime lastActivityAt;

  _IncomingFallbackTransfer({
    required this.transferId,
    required this.fileName,
    required this.size,
    required this.sha256Hex,
    required this.totalChunks,
    required this.senderAlias,
    required this.senderId,
  }) : parts = List<Uint8List?>.filled(totalChunks, null),
       lastActivityAt = DateTime.now();

  bool get isComplete => parts.every((part) => part != null);
}

/// Encrypted chunked fallback for small files (<= 2 MB) used STRICTLY when
/// WebRTC P2P direct connection fails.
class FileFallbackService {
  final Ref _ref;
  final Map<String, Completer<String?>> _pendingAcks = {};
  final Map<String, _IncomingFallbackTransfer> _incoming = {};

  FileFallbackService(this._ref);

  Future<void> _sendFrame({
    required LsSignalingConnection connection,
    required ChannelConfig config,
    required List<int>? e2eKey,
    String? targetSignalingId,
    required Map<String, dynamic> body,
  }) async {
    final jsonText = jsonEncode(body);
    var encrypted = false;
    var nonce = '';
    var payload = jsonText;

    if (config.password.isNotEmpty && (e2eKey == null || e2eKey.length != 32)) {
      throw StateError('频道加密密钥尚未就绪');
    }
    if (e2eKey != null && e2eKey.length == 32) {
      final sealed = await crypto.encryptChannelText(
        e2EKey: e2eKey,
        channelId: config.channelId.trim(),
        plaintext: jsonText,
      );
      encrypted = true;
      nonce = sealed.nonce;
      payload = sealed.payload;
    }

    await connection.sendRelayText(
      message: WsClientRelayTextMessage(
        messageId: UuidValue.fromString(_uuid.v4()),
        target: targetSignalingId != null ? UuidValue.fromString(targetSignalingId) : null,
        targetToken: null,
        kind: ChannelMessageKind.fileFallback,
        encrypted: encrypted,
        nonce: nonce,
        payload: payload,
        createdAt: BigInt.from(DateTime.now().millisecondsSinceEpoch),
        storeOffline: false,
      ),
    );
  }

  /// Sends an E2E-encrypted control frame over the signaling channel.
  Future<void> sendControlFrame({
    required LsSignalingConnection connection,
    required ChannelConfig config,
    required List<int>? e2eKey,
    String? targetSignalingId,
    required Map<String, dynamic> body,
  }) => _sendFrame(
    connection: connection,
    config: config,
    e2eKey: e2eKey,
    targetSignalingId: targetSignalingId,
    body: body,
  );

  /// Sends an E2E-encrypted channel rename control frame over the signaling channel.
  /// Unicast when [targetSignalingId] is supplied; otherwise broadcast to the room.
  Future<void> sendChannelRename({
    required LsSignalingConnection connection,
    required ChannelConfig config,
    required List<int>? e2eKey,
    required String newName,
    required int updatedAtMs,
    String? targetSignalingId,
  }) async {
    final trimmed = newName.trim();
    if (trimmed.isEmpty || trimmed.length > 64 || updatedAtMs <= 0) {
      return;
    }
    await _sendFrame(
      connection: connection,
      config: config,
      e2eKey: e2eKey,
      targetSignalingId: targetSignalingId,
      body: {
        't': 'channel_rename',
        'tid': _uuid.v4(),
        'name': trimmed,
        'ts': updatedAtMs,
      },
    );
  }

  Future<void> sendFilesViaSignalingFallback({
    required LsSignalingConnection connection,
    required ChannelConfig channelConfig,
    required List<int>? e2eKey,
    required String targetSignalingId,
    required List<CrossFile> files,
    required void Function(String fileName, int sentBytes, int totalBytes) onProgress,
    required bool Function() isCancelled,
    Future<void>? cancelFuture,
    bool fastPath = false,
  }) async {
    final totalSize = files.fold<int>(0, (sum, f) => sum + f.size);
    if (totalSize > maxSignalingFileFallbackBytes) {
      throw ArgumentError('文件超过 2MB 托底上限（当前 ${(totalSize / (1024 * 1024)).toStringAsFixed(2)} MB）');
    }
    final denom = totalSize > 0 ? totalSize : 1;
    var overallSent = 0;

    for (final file in files) {
      if (isCancelled()) return;
      final rawBytes = await CrossFileByteSource.readAllCapped(file, maxBytes: maxSignalingFileFallbackBytes);

      final digest = dart_crypto.sha256.convert(rawBytes).toString();
      final totalChunks = rawBytes.isEmpty ? 1 : ((rawBytes.length + fallbackChunkSizeBytes - 1) ~/ fallbackChunkSizeBytes);
      if (totalChunks > maxFallbackChunkCount) {
        throw ArgumentError('文件分片数超过上限');
      }

      final tid = _uuid.v4();
      final ackCompleter = Completer<String?>();
      _pendingAcks[tid] = ackCompleter;
      final sendStartedAt = DateTime.now();
      _logger.info('Fallback send meta: tid=$tid size=${rawBytes.length} chunks=$totalChunks fastPath=$fastPath');
      final metaDelay = fastPath ? const Duration(milliseconds: 5) : const Duration(milliseconds: 30);
      final chunkDelay = fastPath
          ? const Duration(milliseconds: 4)
          : (channelConfig.transport == 'mqtt' ? const Duration(milliseconds: 35) : const Duration(milliseconds: 12));
      // A WebSocket send only enqueues locally; delivery over a cellular relay
      // can take much longer than the 142 ms it takes to enqueue 21 chunks.
      // Scale the fast-path deadline with payload size (12s base + ~16 KiB/s)
      // so a slow relay can still finish instead of triggering a duplicate P2P send.
      final scaledFastPathMs = 12000 + rawBytes.length ~/ 16;
      final fastPathTimeoutMs = scaledFastPathMs < 15000 ? 15000 : (scaledFastPathMs > 45000 ? 45000 : scaledFastPathMs);
      final ackTimeout = fastPath ? Duration(milliseconds: fastPathTimeoutMs) : const Duration(seconds: 25);

      try {
        await _sendFrame(
          connection: connection,
          config: channelConfig,
          e2eKey: e2eKey,
          targetSignalingId: targetSignalingId,
          body: {
            't': 'meta',
            'tid': tid,
            'name': p.basename(file.name),
            'size': rawBytes.length,
            'sha256': digest,
            'chunks': totalChunks,
          },
        );

        await Future<void>.delayed(metaDelay);

        for (var i = 0; i < totalChunks; i++) {
          if (isCancelled()) return;
          final start = i * fallbackChunkSizeBytes;
          final end = (start + fallbackChunkSizeBytes < rawBytes.length) ? start + fallbackChunkSizeBytes : rawBytes.length;
          final slice = rawBytes.isEmpty ? Uint8List(0) : Uint8List.sublistView(rawBytes, start, end);

          await _sendFrame(
            connection: connection,
            config: channelConfig,
            e2eKey: e2eKey,
            targetSignalingId: targetSignalingId,
            body: {
              't': 'chunk',
              'tid': tid,
              'idx': i,
              'data': base64Encode(slice),
            },
          );

          overallSent += slice.length;
          onProgress(file.name, overallSent, denom);

          // Pace every chunk so neither public MQTT brokers nor WS queues drop QoS-0 bursts.
          if (i + 1 < totalChunks) {
            await Future<void>.delayed(chunkDelay);
          }
        }

        final enqueuedMs = DateTime.now().difference(sendStartedAt).inMilliseconds;
        _logger.info('Fallback chunks enqueued: tid=$tid in ${enqueuedMs}ms, waiting ack (timeout ${ackTimeout.inSeconds}s)');
        final err =
            await Future.any<String?>([
              ackCompleter.future,
              if (cancelFuture != null) cancelFuture.then<String?>((_) => '__cancelled__'),
            ]).timeout(
              ackTimeout,
              onTimeout: () => '等待对方确认超时',
            );
        if ((cancelFuture != null && isCancelled()) || err == '__cancelled__') {
          _logger.info('Fallback send cancelled: tid=$tid totalMs=${DateTime.now().difference(sendStartedAt).inMilliseconds}');
          return;
        }
        _logger.info('Fallback ack result: tid=$tid ok=${err == null} err=$err totalMs=${DateTime.now().difference(sendStartedAt).inMilliseconds}');
        if (err != null) {
          throw StateError(err);
        }
      } finally {
        _pendingAcks.remove(tid);
      }
    }
  }

  Future<void> handleIncomingFrame({
    required ChannelConfig config,
    required LsSignalingConnection? connection,
    required List<int>? e2eKey,
    required WsServerRelayTextMessage relayed,
  }) async {
    _purgeExpired();

    if (config.password.isNotEmpty && !relayed.encrypted) {
      _logger.warning('Rejected unencrypted fallback frame on password-protected channel ${config.name}');
      return;
    }

    String jsonText;
    if (relayed.encrypted) {
      if (e2eKey == null || e2eKey.length != 32) {
        return;
      }
      try {
        jsonText = await crypto.decryptChannelText(
          e2EKey: e2eKey,
          channelId: config.channelId.trim(),
          nonce: relayed.nonce,
          payload: relayed.payload,
        );
      } catch (e) {
        _logger.warning('Failed to decrypt fallback frame', e);
        return;
      }
    } else {
      jsonText = relayed.payload;
    }

    Map<String, dynamic> map;
    try {
      final decoded = jsonDecode(jsonText);
      if (decoded is! Map<String, dynamic>) return;
      map = decoded;
    } catch (_) {
      return;
    }

    final type = map['t'] as String?;
    final tid = map['tid'] as String?;
    if (type == null || tid == null || tid.isEmpty) return;

    switch (type) {
      case 'relay_offer':
      case 'relay_accept':
      case 'relay_decline':
      case 'relay_done':
      case 'relay_cancel':
        await _ref
            .read(directRelayProvider)
            .handleIncomingControlFrame(
              config: config,
              // Incoming sessions resolve the live signaling connection at
              // send time; never retain an offer-time connection snapshot.
              e2eKey: e2eKey,
              relayed: relayed,
              map: map,
            );
      case 'channel_rename':
        final rawName = (map['name'] as String?)?.trim() ?? '';
        final ts = (map['ts'] as num?)?.toInt() ?? 0;
        if (rawName.isEmpty || rawName.length > 64 || ts <= 0) {
          return;
        }
        final latest = _ref.read(channelsProvider).firstWhereOrNull((c) => c.id == config.id);
        if (latest != null && ts > latest.nameUpdatedAt) {
          unawaited(
            _ref
                .redux(channelsProvider)
                .dispatchAsync(
                  ApplyRemoteChannelRenameAction(
                    channelConfigId: latest.id,
                    name: rawName,
                    updatedAt: ts,
                  ),
                ),
          );
        }
      case 'ack':
        final completer = _pendingAcks[tid];
        _logger.info('Fallback ack frame: tid=$tid ok=${map['ok'] == true} err=${map['err']}');
        if (completer != null && !completer.isCompleted) {
          final ok = map['ok'] == true;
          completer.complete(ok ? null : ((map['err'] as String?) ?? '对方接收失败'));
        }
      case 'meta':
        final rawName = (map['name'] as String?) ?? 'file.bin';
        final size = (map['size'] as num?)?.toInt() ?? -1;
        final sha = (map['sha256'] as String?) ?? '';
        final chunks = (map['chunks'] as num?)?.toInt() ?? 0;
        if (size < 0 || size > maxSignalingFileFallbackBytes || chunks < 1 || chunks > maxFallbackChunkCount || sha.length != 64) {
          return;
        }
        final safeName = p.basename(rawName).trim();
        _incoming[tid] = _IncomingFallbackTransfer(
          transferId: tid,
          fileName: safeName.isEmpty ? 'file.bin' : safeName,
          size: size,
          sha256Hex: sha,
          totalChunks: chunks,
          senderAlias: relayed.sender.alias,
          senderId: relayed.sender.id.uuid,
        );
        _logger.info('Fallback recv meta: tid=$tid size=$size chunks=$chunks');
      case 'chunk':
        final transfer = _incoming[tid];
        if (transfer == null) return;
        final idx = (map['idx'] as num?)?.toInt() ?? -1;
        final b64 = map['data'] as String?;
        if (idx < 0 || idx >= transfer.totalChunks || b64 == null) return;
        try {
          transfer.parts[idx] = base64Decode(b64);
          transfer.lastActivityAt = DateTime.now();
          if (idx == 0 || idx == transfer.totalChunks - 1) {
            _logger.info('Fallback recv chunk: tid=$tid idx=$idx/${transfer.totalChunks}');
          }
        } catch (_) {
          return;
        }
        if (!transfer.isComplete) return;
        _incoming.remove(tid);
        await _finalizeIncomingTransfer(
          config: config,
          connection: connection,
          e2eKey: e2eKey,
          transfer: transfer,
        );
    }
  }

  Future<void> _finalizeIncomingTransfer({
    required ChannelConfig config,
    required LsSignalingConnection? connection,
    required List<int>? e2eKey,
    required _IncomingFallbackTransfer transfer,
  }) async {
    Future<void> sendAck(bool ok, [String? err]) async {
      if (connection == null) return;
      try {
        final stopwatch = Stopwatch()..start();
        await _sendFrame(
          connection: connection,
          config: config,
          e2eKey: e2eKey,
          targetSignalingId: transfer.senderId,
          body: {
            't': 'ack',
            'tid': transfer.transferId,
            'ok': ok,
            'err': ?err,
          },
        );
        _logger.info('Fallback ack enqueued: tid=${transfer.transferId} ok=$ok in ${stopwatch.elapsedMilliseconds}ms');
      } catch (e) {
        _logger.warning('Failed to send fallback ack', e);
      }
    }

    final builder = BytesBuilder(copy: false);
    for (final part in transfer.parts) {
      builder.add(part!);
    }
    final bytes = builder.takeBytes();
    if (bytes.length != transfer.size) {
      await sendAck(false, '文件大小校验失败');
      return;
    }
    final actualSha = dart_crypto.sha256.convert(bytes).toString();
    if (actualSha != transfer.sha256Hex) {
      await sendAck(false, '文件 SHA-256 校验失败');
      return;
    }
    _logger.info('Fallback verified: tid=${transfer.transferId} size=${bytes.length}; saving');

    String savedPath;
    String savedName;
    IncomingFileHandle? target;
    final saveStartedAt = DateTime.now();
    try {
      final settings = _ref.read(settingsProvider);
      final destDir = await resolveIncomingDestinationDirectory(settings.destination);
      target = await openIncomingFile(destinationDirectory: destDir, fileName: transfer.fileName);
      await target.add(bytes);
      await target.finish();
      savedPath = target.displayPath;
      savedName = target.fileName;
      _logger.info('Fallback file saved: name=$savedName path=$savedPath in ${DateTime.now().difference(saveStartedAt).inMilliseconds}ms');
    } catch (e) {
      if (target != null) {
        await target.abort();
      }
      _logger.severe('Failed to save fallback file', e);
      await sendAck(false, '保存文件失败：$e');
      return;
    }

    await _ref
        .redux(receiveHistoryProvider)
        .dispatchAsync(
          AddHistoryEntryAction(
            entryId: transfer.transferId,
            fileName: savedName,
            fileType: FileType.other,
            path: savedPath,
            savedToGallery: false,
            isMessage: false,
            fileSize: bytes.length,
            senderAlias: transfer.senderAlias,
            timestamp: DateTime.now(),
          ),
        );

    await sendAck(true);

    await showMessageNotificationAndroid(
      title: '小文件已接收 · ${transfer.senderAlias}',
      body: savedName,
      copyText: savedPath,
      notificationId: transfer.transferId.hashCode & 0x7fffffff,
    );

    final ctx = Routerino.context;
    if (ctx.mounted) {
      showResultSnackBar(
        context: ctx,
        icon: Icons.check_circle_outline,
        iconColor: Theme.of(ctx).colorScheme.primary,
        text: '已接收小文件：$savedName',
      );
    }
  }

  void _purgeExpired() {
    final now = DateTime.now();
    _incoming.removeWhere((_, t) => now.difference(t.lastActivityAt) > const Duration(seconds: 120));
  }
}
