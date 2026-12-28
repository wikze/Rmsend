import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:dart_mappable/dart_mappable.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/persistence/channel_text_message.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/device_info_provider.dart';
import 'package:localsend_app/provider/http_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/provider/network/webrtc/clipboard_sync_service.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/security_provider.dart';
import 'package:localsend_app/provider/trusted_lan_clipboard_provider.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:localsend_isolates/rust/api/crypto.dart' as crypto;
import 'package:localsend_isolates/rust/api/model.dart' show ProtocolType;
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:uuid/uuid.dart';

part 'channel_messages_provider.mapper.dart';

const _uuid = Uuid();
const _maxMessagesPerRoom = 100;
const _maxTotalMessages = 1000;

List<ChannelTextMessage> _trimMessages(List<ChannelTextMessage> messages) {
  final countsByRoom = <String, int>{};
  final result = <ChannelTextMessage>[];
  for (final msg in messages) {
    final count = countsByRoom[msg.channelConfigId] ?? 0;
    if (count >= _maxMessagesPerRoom) {
      continue;
    }
    countsByRoom[msg.channelConfigId] = count + 1;
    result.add(msg);
    if (result.length >= _maxTotalMessages) {
      break;
    }
  }
  return result;
}

/// Synthetic room ID for direct LAN text messages (compatible with official LocalSend).
const lanChatChannelId = '__lan__';

/// Maximum plaintext UTF-8 size so AEAD tag + base64 stays within the server's 64 KiB cap.
const maxChannelTextUtf8Bytes = 48 * 1024;

class ChatRoomSelection {
  final String? roomId;
  final String? peerKey;

  const ChatRoomSelection({this.roomId, this.peerKey});
}

final chatSelectionProvider = NotifierProvider<ChatSelectionNotifier, ChatRoomSelection>((ref) {
  return ChatSelectionNotifier();
});

class ChatSelectionNotifier extends Notifier<ChatRoomSelection> {
  @override
  ChatRoomSelection init() => const ChatRoomSelection();

  void selectRoom(String roomId, {String? peerKey}) {
    state = ChatRoomSelection(roomId: roomId, peerKey: peerKey);
  }
}

final chatRoomOrderProvider = NotifierProvider<ChatRoomOrderNotifier, List<String>>((ref) {
  return ChatRoomOrderNotifier(ref.read(persistenceProvider));
});

/// Persisted custom order for chat rooms. When empty, rooms use the default
/// tier order: LAN first, then personal channels, then shared channels.
class ChatRoomOrderNotifier extends Notifier<List<String>> {
  final PersistenceService _persistence;

  ChatRoomOrderNotifier(this._persistence);

  @override
  List<String> init() => _persistence.getChatRoomOrder();

  Future<void> setOrder(List<String> roomIds) async {
    final cleaned = List<String>.unmodifiable(roomIds);
    state = cleaned;
    await _persistence.setChatRoomOrder(cleaned);
  }

  Future<void> resetOrder() async {
    state = const [];
    await _persistence.setChatRoomOrder(const []);
  }
}

/// Sorts chat rooms using [savedOrder] when provided, falling back to
/// tier order: LAN (`0`) -> personal channels (`1`) -> shared channels (`2`).
/// Rooms not listed in [savedOrder] are appended in default tier order, and
/// stale IDs in [savedOrder] are ignored.
List<T> sortChatRooms<T>({
  required List<T> rooms,
  required String Function(T) idOf,
  required bool Function(T) isLanOf,
  required bool Function(T) isPersonalOf,
  required List<String> savedOrder,
}) {
  int tier(T room) => isLanOf(room) ? 0 : (isPersonalOf(room) ? 1 : 2);

  List<T> sortByTier(List<T> list) {
    final indexed = list.indexed.toList();
    indexed.sort((a, b) {
      final tierCmp = tier(a.$2).compareTo(tier(b.$2));
      return tierCmp != 0 ? tierCmp : a.$1.compareTo(b.$1);
    });
    return indexed.map((e) => e.$2).toList();
  }

  if (savedOrder.isEmpty) {
    return sortByTier(rooms);
  }

  final orderMap = <String, int>{
    for (var i = 0; i < savedOrder.length; i++) savedOrder[i]: i,
  };
  final ordered = <T>[];
  final remaining = <T>[];
  for (final room in rooms) {
    if (orderMap.containsKey(idOf(room))) {
      ordered.add(room);
    } else {
      remaining.add(room);
    }
  }
  ordered.sort((a, b) => orderMap[idOf(a)]!.compareTo(orderMap[idOf(b)]!));
  return [...ordered, ...sortByTier(remaining)];
}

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

  int get chatUnreadCount => messages.where((m) => !m.isClipboard && !m.outgoing && !m.isRead).length;

  int unreadCountForRoom(String roomId) => messages.where((m) => m.channelConfigId == roomId && !m.outgoing && !m.isRead).length;

  int chatUnreadCountForRoom(String roomId) =>
      messages.where((m) => !m.isClipboard && m.channelConfigId == roomId && !m.outgoing && !m.isRead).length;

  /// Returns messages belonging to [roomId] in chronological order (oldest first).
  List<ChannelTextMessage> messagesForRoom(String roomId) => messages.where((m) => m.channelConfigId == roomId).toList().reversed.toList();

  /// Returns non-clipboard chat messages belonging to [roomId] in chronological order (oldest first).
  List<ChannelTextMessage> chatMessagesForRoom(String roomId) =>
      messages.where((m) => !m.isClipboard && m.channelConfigId == roomId).toList().reversed.toList();

  ChannelTextMessage? latestMessageForRoom(String roomId) => messages.firstWhereOrNull((m) => m.channelConfigId == roomId);

  ChannelTextMessage? latestChatMessageForRoom(String roomId) => messages.firstWhereOrNull((m) => !m.isClipboard && m.channelConfigId == roomId);
}

final syncClipboardOnResumeProvider = NotifierProvider<SyncClipboardOnResumeNotifier, bool>((ref) {
  return SyncClipboardOnResumeNotifier(ref.read(persistenceProvider));
});

class SyncClipboardOnResumeNotifier extends Notifier<bool> {
  final PersistenceService _persistence;

  SyncClipboardOnResumeNotifier(this._persistence);

  @override
  bool init() => _persistence.isSyncClipboardOnResume();

  Future<void> setEnabled(bool value) async {
    await _persistence.setSyncClipboardOnResume(value);
    state = value;
  }
}

final channelMessagesProvider = ReduxProvider<ChannelMessagesService, ChannelMessagesState>((ref) {
  return ChannelMessagesService(ref.read(persistenceProvider), ref);
});

class ChannelMessagesService extends ReduxNotifier<ChannelMessagesState> {
  final PersistenceService _persistence;
  final Ref? _ref;

  ChannelMessagesService(this._persistence, [this._ref]);

  @override
  ChannelMessagesState init() => ChannelMessagesState(
    messages: _trimMessages(_persistence.getChannelMessages()),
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
    final next = _trimMessages([message, ...state.messages]);
    if (!message.isClipboard) {
      unawaited(notifier._persistence.setChannelMessages(next));
    }
    return state.copyWith(messages: next);
  }
}

class MarkAllChannelMessagesReadAction extends ReduxAction<ChannelMessagesService, ChannelMessagesState> {
  @override
  ChannelMessagesState reduce() {
    if (state.unreadCount == 0) {
      return state;
    }
    final next = state.messages.map((m) => m.isRead ? m : m.copyWith(isRead: true)).toList();
    unawaited(notifier._persistence.setChannelMessages(next));
    return state.copyWith(messages: next);
  }
}

class ClearChannelMessagesAction extends ReduxAction<ChannelMessagesService, ChannelMessagesState> {
  @override
  ChannelMessagesState reduce() {
    unawaited(notifier._persistence.setChannelMessages(const []));
    return state.copyWith(messages: const []);
  }
}

class MarkRoomMessagesReadAction extends ReduxAction<ChannelMessagesService, ChannelMessagesState> {
  final String roomId;

  MarkRoomMessagesReadAction(this.roomId);

  @override
  ChannelMessagesState reduce() {
    if (state.unreadCountForRoom(roomId) == 0) {
      return state;
    }
    final next = state.messages.map((m) => m.channelConfigId == roomId && !m.isRead ? m.copyWith(isRead: true) : m).toList();
    unawaited(notifier._persistence.setChannelMessages(next));
    return state.copyWith(messages: next);
  }
}

class ClearRoomMessagesAction extends ReduxAction<ChannelMessagesService, ChannelMessagesState> {
  final String roomId;

  ClearRoomMessagesAction(this.roomId);

  @override
  ChannelMessagesState reduce() {
    final next = state.messages.where((m) => m.channelConfigId != roomId).toList();
    if (next.length == state.messages.length) {
      return state;
    }
    unawaited(notifier._persistence.setChannelMessages(next));
    return state.copyWith(messages: next);
  }
}

class SetAutoClipboardSyncAction extends AsyncReduxAction<ChannelMessagesService, ChannelMessagesState> {
  final bool enabled;

  SetAutoClipboardSyncAction(this.enabled);

  @override
  Future<ChannelMessagesState> reduce() async {
    await notifier._persistence.setAutoClipboardSyncEnabled(enabled);
    final next = state.copyWith(autoClipboardSyncEnabled: enabled);
    return next;
  }

  @override
  void after() {
    notifier._ref?.read(clipboardSyncProvider).syncPollingTimer();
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
  String? messageId,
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

  if (config.password.isNotEmpty && (e2eKey == null || e2eKey.length != 32)) {
    return '频道加密密钥尚未就绪，请稍后重试';
  }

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

  final resolvedMessageId = messageId ?? _uuid.v4();
  final now = DateTime.now();

  try {
    await connection.sendRelayText(
      message: WsClientRelayTextMessage(
        messageId: UuidValue.fromString(resolvedMessageId),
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

  // Clipboard sync stays silent in the system clipboard / notifications and does not clutter chat history.
  if (kind != ChannelMessageKind.clipboard) {
    final ownAlias = ref.read(deviceFullInfoProvider).alias;
    final ownFingerprint = ref.read(securityProvider).certificateHash;

    ref
        .redux(channelMessagesProvider)
        .dispatch(
          AddChannelTextMessageAction(
            ChannelTextMessage(
              id: resolvedMessageId,
              channelConfigId: config.id,
              channelName: config.name,
              isPersonalChannel: config.isPersonal,
              senderAlias: ownAlias,
              senderFingerprint: ownFingerprint,
              isClipboard: false,
              text: text,
              createdAt: now,
              outgoing: true,
              offlineReplayed: false,
              isRead: true,
            ),
          ),
        );
  }

  return null;
}

/// Summary of a unified clipboard push across trusted LAN peers and personal channels.
class ClipboardPushResult {
  final int lanCount;
  final int channelCount;
  final String? errorMessage;

  const ClipboardPushResult({
    required this.lanCount,
    required this.channelCount,
    this.errorMessage,
  });

  int get totalCount => lanCount + channelCount;

  String toSummary() {
    if (errorMessage != null) {
      return errorMessage!;
    }
    if (totalCount == 0) {
      return '当前没有可达的信任设备或私人频道';
    }
    final parts = <String>[];
    if (lanCount > 0) {
      parts.add('$lanCount 台局域网设备');
    }
    if (channelCount > 0) {
      parts.add('$channelCount 个私人频道');
    }
    return '已推送剪贴板至 ${parts.join('、')}';
  }
}

/// Pushes [text] as a clipboard sync message to both explicitly trusted LAN
/// devices (HTTPS mTLS only) and connected personal channels, sharing a single
/// [messageId] so dual-reachable peers deduplicate seamlessly.
Future<ClipboardPushResult> pushClipboardToTargets({
  required Ref ref,
  required String text,
}) async {
  if (text.trim().isEmpty) {
    return const ClipboardPushResult(lanCount: 0, channelCount: 0, errorMessage: '内容不能为空');
  }
  if (utf8.encode(text).length > maxChannelTextUtf8Bytes) {
    return const ClipboardPushResult(
      lanCount: 0,
      channelCount: 0,
      errorMessage: '文本超过 ${maxChannelTextUtf8Bytes ~/ 1024}KB 上限',
    );
  }

  final messageId = _uuid.v4();
  final channelCount = await pushClipboardToPersonalChannels(ref: ref, text: text, messageId: messageId);
  final lanCount = await _pushClipboardToTrustedLanDevices(ref: ref, text: text, messageId: messageId);
  return ClipboardPushResult(lanCount: lanCount, channelCount: channelCount);
}

Future<int> _pushClipboardToTrustedLanDevices({
  required Ref ref,
  required String text,
  required String messageId,
}) async {
  final trustedDevices = ref.read(trustedLanClipboardProvider);
  if (trustedDevices.isEmpty) {
    return 0;
  }

  final ownAlias = ref.read(deviceFullInfoProvider).alias;
  final ownFingerprint = ref.read(securityProvider).certificateHash.toUpperCase();
  final nearbyDevices = ref.read(nearbyDevicesProvider).devices.values;
  final httpCollection = ref.read(httpProvider);
  final trustedNotifier = ref.notifier(trustedLanClipboardProvider);

  final futures = trustedDevices.map((trusted) async {
    if (trusted.fingerprint == ownFingerprint) {
      return false;
    }

    Device? live;
    for (final d in nearbyDevices) {
      if (d.fingerprint.toUpperCase() == trusted.fingerprint && d.ip != null && d.https) {
        live = d;
        break;
      }
    }

    final targetIp = live?.ip ?? trusted.lastIp;
    final targetPort = live?.port ?? trusted.lastPort;
    if (targetIp == null || targetIp.isEmpty || targetPort == null || targetPort <= 0) {
      return false;
    }

    if (live != null) {
      trustedNotifier.updateDeviceInfo(
        fingerprint: trusted.fingerprint,
        alias: live.alias,
        ip: live.ip,
        port: live.port,
      );
    }

    try {
      await httpCollection
          .pinnedTo(trusted.fingerprint)
          .sendClipboard(
            protocol: ProtocolType.https,
            ip: targetIp,
            port: targetPort,
            messageId: messageId,
            alias: ownAlias,
            text: text,
          );
      return true;
    } catch (_) {
      // Silently ignore offline peers, upstream LocalSend (404), or untrusted (403).
      return false;
    }
  });

  final results = await Future.wait(futures);
  return results.where((ok) => ok).length;
}

/// Pushes [text] as a clipboard sync message to every currently connected personal channel.
///
/// Returns the number of personal channels the clipboard was sent to.
Future<int> pushClipboardToPersonalChannels({
  required Ref ref,
  required String text,
  String? messageId,
}) async {
  final channels = ref.read(channelsProvider);
  final connections = ref.read(signalingProvider).connections;
  final sharedMessageId = messageId ?? _uuid.v4();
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
      messageId: sharedMessageId,
      storeOffline: true,
    );
    if (error == null) {
      sentCount++;
    }
  }
  return sentCount;
}

/// Sends a text message over the local network (v2 HTTP `.txt` protocol, compatible with official LocalSend).
///
/// The message is added to the [lanChatChannelId] room immediately so the chat UI stays responsive
/// even if the receiver has not enabled quick-save. Background send errors are reported via [onBackgroundError].
/// Returns `null` if dispatched successfully, or an immediate validation error string.
Future<String?> sendLanTextMessage({
  required Ref ref,
  required Device target,
  required String text,
  void Function(String error)? onBackgroundError,
}) async {
  if (text.trim().isEmpty) {
    return '内容不能为空';
  }
  if (target.ip == null) {
    return '目标设备缺少局域网地址';
  }

  final bytes = utf8.encode(text);
  final crossFile = CrossFile(
    name: '${_uuid.v4()}.txt',
    fileType: FileType.text,
    size: bytes.length,
    thumbnail: null,
    asset: null,
    path: null,
    bytes: bytes,
    lastModified: null,
    lastAccessed: null,
  );

  final ownAlias = ref.read(deviceFullInfoProvider).alias;
  final ownFingerprint = ref.read(securityProvider).certificateHash;

  ref
      .redux(channelMessagesProvider)
      .dispatch(
        AddChannelTextMessageAction(
          ChannelTextMessage(
            id: _uuid.v4(),
            channelConfigId: lanChatChannelId,
            channelName: '局域网 → ${target.alias}',
            isPersonalChannel: false,
            senderAlias: ownAlias,
            senderFingerprint: ownFingerprint,
            isClipboard: false,
            text: text,
            createdAt: DateTime.now(),
            outgoing: true,
            offlineReplayed: false,
            isRead: true,
          ),
        ),
      );

  unawaited(
    _runLanTextSend(
      ref: ref,
      target: target,
      crossFile: crossFile,
      onBackgroundError: onBackgroundError,
    ),
  );
  return null;
}

Future<void> _runLanTextSend({
  required Ref ref,
  required Device target,
  required CrossFile crossFile,
  void Function(String error)? onBackgroundError,
}) async {
  final beforeIds = ref.read(sendProvider).keys.toSet();
  try {
    await ref
        .notifier(sendProvider)
        .startSession(
          target: target,
          files: [crossFile],
          background: true,
        );
  } catch (e) {
    onBackgroundError?.call('局域网文本发送失败：$e');
    return;
  }

  final afterSessions = ref.read(sendProvider);
  for (final entry in afterSessions.entries) {
    if (beforeIds.contains(entry.key)) {
      continue;
    }
    final status = entry.value.status;
    final error = switch (status) {
      SessionStatus.declined => '对方拒绝接收文本（${target.alias}）',
      SessionStatus.recipientBusy => '对方正忙（${target.alias}）',
      SessionStatus.tooManyAttempts => '尝试次数过多（${target.alias}）',
      SessionStatus.finishedWithErrors => entry.value.errorMessage ?? '局域网发送出错（${target.alias}）',
      _ => null,
    };
    if (error != null) {
      ref.notifier(sendProvider).closeSession(entry.key);
      onBackgroundError?.call(error);
    }
  }
}
