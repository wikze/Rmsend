import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart' as dart_crypto;
import 'package:flutter/material.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/receive_history_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart';
import 'package:localsend_app/util/native/directories.dart';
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
const _fallbackChunkSize = 30 * 1024;
const _maxFallbackChunks = 100;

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
  final DateTime createdAt;

  _IncomingFallbackTransfer({
    required this.transferId,
    required this.fileName,
    required this.size,
    required this.sha256Hex,
    required this.totalChunks,
    required this.senderAlias,
    required this.senderId,
  }) : parts = List<Uint8List?>.filled(totalChunks, null),
       createdAt = DateTime.now();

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
  }) async {
    final totalSize = files.fold<int>(0, (sum, f) => sum + f.size);
    if (totalSize > maxSignalingFileFallbackBytes) {
      throw ArgumentError('文件超过 2MB 托底上限（当前 ${(totalSize / (1024 * 1024)).toStringAsFixed(2)} MB）');
    }
    final denom = totalSize > 0 ? totalSize : 1;
    var overallSent = 0;

    for (final file in files) {
      if (isCancelled()) return;
      final rawBytes = file.bytes != null
          ? (file.bytes is Uint8List ? file.bytes! as Uint8List : Uint8List.fromList(file.bytes!))
          : (file.path != null ? await File(file.path!).readAsBytes() : Uint8List(0));
      if (rawBytes.length > maxSignalingFileFallbackBytes) {
        throw ArgumentError('文件 ${file.name} 超过 2MB 托底上限');
      }

      final digest = dart_crypto.sha256.convert(rawBytes).toString();
      final totalChunks = rawBytes.isEmpty ? 1 : ((rawBytes.length + _fallbackChunkSize - 1) ~/ _fallbackChunkSize);
      if (totalChunks > _maxFallbackChunks) {
        throw ArgumentError('文件分片数超过上限');
      }

      final tid = _uuid.v4();
      final ackCompleter = Completer<String?>();
      _pendingAcks[tid] = ackCompleter;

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

        for (var i = 0; i < totalChunks; i++) {
          if (isCancelled()) return;
          final start = i * _fallbackChunkSize;
          final end = (start + _fallbackChunkSize < rawBytes.length) ? start + _fallbackChunkSize : rawBytes.length;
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

          // Gentle pacing so public MQTT brokers don't throttle burst publishes.
          if (i % 3 == 2) {
            await Future<void>.delayed(const Duration(milliseconds: 12));
          }
        }

        final err = await ackCompleter.future.timeout(
          const Duration(seconds: 15),
          onTimeout: () => '等待对方确认超时',
        );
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
        if (completer != null && !completer.isCompleted) {
          final ok = map['ok'] == true;
          completer.complete(ok ? null : ((map['err'] as String?) ?? '对方接收失败'));
        }
      case 'meta':
        final rawName = (map['name'] as String?) ?? 'file.bin';
        final size = (map['size'] as num?)?.toInt() ?? -1;
        final sha = (map['sha256'] as String?) ?? '';
        final chunks = (map['chunks'] as num?)?.toInt() ?? 0;
        if (size < 0 || size > maxSignalingFileFallbackBytes || chunks < 1 || chunks > _maxFallbackChunks || sha.length != 64) {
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
      case 'chunk':
        final transfer = _incoming[tid];
        if (transfer == null) return;
        final idx = (map['idx'] as num?)?.toInt() ?? -1;
        final b64 = map['data'] as String?;
        if (idx < 0 || idx >= transfer.totalChunks || b64 == null) return;
        try {
          transfer.parts[idx] = base64Decode(b64);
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

    String savedPath;
    String savedName;
    try {
      final settings = _ref.read(settingsProvider);
      final destDir = settings.destination ?? await getDefaultDestinationDirectory();
      await Directory(destDir).create(recursive: true);
      final resolved = _uniqueFilePath(destDir, transfer.fileName);
      await File(resolved).writeAsBytes(bytes, flush: true);
      savedPath = resolved;
      savedName = p.basename(resolved);
    } catch (e) {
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
      title: '小文件已托底接收 · ${transfer.senderAlias}',
      body: savedName,
      copyText: savedPath,
      notificationId: transfer.transferId.hashCode & 0x7fffffff,
    );

    final ctx = Routerino.context;
    if (ctx.mounted) {
      ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(
        SnackBar(content: Text('已通过加密信令托底接收：$savedName')),
      );
    }
  }

  String _uniqueFilePath(String dir, String fileName) {
    var candidate = p.join(dir, fileName);
    if (!File(candidate).existsSync()) {
      return candidate;
    }
    final ext = p.extension(fileName);
    final base = p.basenameWithoutExtension(fileName);
    for (var i = 1; i < 1000; i++) {
      candidate = p.join(dir, '$base ($i)$ext');
      if (!File(candidate).existsSync()) {
        return candidate;
      }
    }
    return p.join(dir, '${DateTime.now().millisecondsSinceEpoch}_$fileName');
  }

  void _purgeExpired() {
    final now = DateTime.now();
    _incoming.removeWhere((_, t) => now.difference(t.createdAt) > const Duration(seconds: 60));
  }
}
