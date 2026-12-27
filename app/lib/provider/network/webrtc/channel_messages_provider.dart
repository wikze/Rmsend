import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:dart_mappable/dart_mappable.dart';
import 'package:localsend_app/model/persistence/channel_text_message.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/device_info_provider.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/security_provider.dart';
import 'package:localsend_isolates/rust/api/crypto.dart' as crypto;
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:uuid/uuid.dart';

part 'channel_messages_provider.mapper.dart';

const _uuid = Uuid();
const _maxChannelMessages = 100;

/// Maximum plaintext UTF-8 size so AEAD tag + base64 stays within the server's 64 KiB cap.
const maxChannelTextUtf8Bytes = 48 * 1024;

@MappableClass()
class ChannelMessagesState with ChannelMessagesStateMappable {
  /// Newest-first list of relayed text messages and personal clipboard entries.
  final List<ChannelTextMessage> messages;
  final bool autoClipboardSyncEnabled;
  final bool autoCopyIncomingClipboard;

  const ChannelMessagesState({
    required this.messages,
    required this.autoClipboardSyncEnabled,
    required this.autoCopyIncomingClipboard,
  });

  int get unreadCount => messages.where((m) => !m.outgoing && !m.isRead).length;
}

final channelMessagesProvider = ReduxProvider<ChannelMessagesService, ChannelMessagesState>((ref) {
  return ChannelMessagesService(ref.read(persistenceProvider));
});

class ChannelMessagesService extends ReduxNotifier<ChannelMessagesState> {
  final PersistenceService _persistence;

  ChannelMessagesService(this._persistence);

  @override
  ChannelMessagesState init() => ChannelMessagesState(
    messages: const [],
    autoClipboardSyncEnabled: _persistence.isAutoClipboardSyncEnabled(),
    autoCopyIncomingClipboard: _persistence.isAutoCopyIncomingClipboard(),
  );
}

class AddChannelTextMessageAction extends ReduxAction<ChannelMessagesService, ChannelMessagesState> {
  final ChannelTextMessage message;

  AddChannelTextMessageAction(this.message);

  @override
  ChannelMessagesState reduce() {
    // Hard privacy boundary: clipboard entries may only ever live on personal channels.
    if (message.isClipboard && !message.isPersonalChannel) {
      return state;
    }
    if (state.messages.any((m) => m.id == message.id)) {
      return state;
    }
    final next = [message, ...state.messages];
    return state.copyWith(
      messages: next.length > _maxChannelMessages ? next.sublist(0, _maxChannelMessages) : next,
    );
  }
}

class MarkAllChannelMessagesReadAction extends ReduxAction<ChannelMessagesService, ChannelMessagesState> {
  @override
  ChannelMessagesState reduce() {
    if (state.unreadCount == 0) {
      return state;
    }
    return state.copyWith(
      messages: state.messages.map((m) => m.isRead ? m : m.copyWith(isRead: true)).toList(),
    );
  }
}

class ClearChannelMessagesAction extends ReduxAction<ChannelMessagesService, ChannelMessagesState> {
  @override
  ChannelMessagesState reduce() => state.copyWith(messages: const []);
}

class SetAutoClipboardSyncAction extends AsyncReduxAction<ChannelMessagesService, ChannelMessagesState> {
  final bool enabled;

  SetAutoClipboardSyncAction(this.enabled);

  @override
  Future<ChannelMessagesState> reduce() async {
    await notifier._persistence.setAutoClipboardSyncEnabled(enabled);
    return state.copyWith(autoClipboardSyncEnabled: enabled);
  }
}

class SetAutoCopyIncomingClipboardAction extends AsyncReduxAction<ChannelMessagesService, ChannelMessagesState> {
  final bool enabled;

  SetAutoCopyIncomingClipboardAction(this.enabled);

  @override
  Future<ChannelMessagesState> reduce() async {
    await notifier._persistence.setAutoCopyIncomingClipboard(enabled);
    return state.copyWith(autoCopyIncomingClipboard: enabled);
  }
}

/// Sends a text or clipboard message over a connected signaling channel.
///
/// Returns `null` on success or a user-facing error message string on failure.
Future<String?> sendChannelTextMessage({
  required Ref ref,
  required String channelConfigId,
  required String text,
  required ChannelMessageKind kind,
  String? targetSignalingId,
  String? targetFingerprint,
  bool storeOffline = true,
}) async {
  if (text.trim().isEmpty) {
    return '内容不能为空';
  }
  if (utf8.encode(text).length > maxChannelTextUtf8Bytes) {
    return '文本超过 ${maxChannelTextUtf8Bytes ~/ 1024}KB 上限';
  }

  final config = ref.read(channelsProvider).firstWhereOrNull((c) => c.id == channelConfigId);
  if (config == null) {
    return '未找到对应频道';
  }
  // Hard privacy boundary: never allow clipboard sync over shared channels.
  if (kind == ChannelMessageKind.clipboard && !config.isPersonal) {
    return '共享频道禁止自动剪贴板同步';
  }

  final signalingState = ref.read(signalingProvider);
  final connection = signalingState.connections[channelConfigId];
  if (connection == null) {
    return '频道「${config.name}」当前未连接';
  }

  final e2eKey = signalingState.channelE2eKeys[channelConfigId];
  var encrypted = false;
  var nonce = '';
  var payload = text;

  if (e2eKey != null && e2eKey.length == 32) {
    final sealed = await crypto.encryptChannelText(
      e2EKey: e2eKey,
      channelId: config.channelId.trim(),
      plaintext: text,
    );
    encrypted = true;
    nonce = sealed.nonce;
    payload = sealed.payload;
  }

  final messageId = _uuid.v4();
  final now = DateTime.now();

  try {
    await connection.sendRelayText(
      message: WsClientRelayTextMessage(
        messageId: UuidValue.fromString(messageId),
        target: targetSignalingId != null ? UuidValue.fromString(targetSignalingId) : null,
        targetToken: targetFingerprint,
        kind: kind,
        encrypted: encrypted,
        nonce: nonce,
        payload: payload,
        createdAt: BigInt.from(now.millisecondsSinceEpoch),
        storeOffline: storeOffline,
      ),
    );
  } catch (e) {
    return '发送失败：$e';
  }

  final ownAlias = ref.read(deviceFullInfoProvider).alias;
  final ownFingerprint = ref.read(securityProvider).certificateHash;

  ref
      .redux(channelMessagesProvider)
      .dispatch(
        AddChannelTextMessageAction(
          ChannelTextMessage(
            id: messageId,
            channelConfigId: config.id,
            channelName: config.name,
            isPersonalChannel: config.isPersonal,
            senderAlias: ownAlias,
            senderFingerprint: ownFingerprint,
            isClipboard: kind == ChannelMessageKind.clipboard,
            text: text,
            createdAt: now,
            outgoing: true,
            offlineReplayed: false,
            isRead: true,
          ),
        ),
      );

  return null;
}

/// Pushes [text] as a clipboard sync message to every currently connected personal channel.
///
/// Returns the number of personal channels the clipboard was sent to.
Future<int> pushClipboardToPersonalChannels({
  required Ref ref,
  required String text,
}) async {
  final channels = ref.read(channelsProvider);
  final connections = ref.read(signalingProvider).connections;
  var sentCount = 0;

  for (final config in channels) {
    if (!config.enabled || !config.isPersonal || !connections.containsKey(config.id)) {
      continue;
    }
    final error = await sendChannelTextMessage(
      ref: ref,
      channelConfigId: config.id,
      text: text,
      kind: ChannelMessageKind.clipboard,
      storeOffline: true,
    );
    if (error == null) {
      sentCount++;
    }
  }
  return sentCount;
}
