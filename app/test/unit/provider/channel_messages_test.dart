import 'package:localsend_app/model/persistence/channel_text_message.dart';
import 'package:localsend_app/model/state/nearby_devices_state.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/provider/network/webrtc/clipboard_sync_service.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:mockito/mockito.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:test/test.dart';

class _FakePersistenceService extends Fake implements PersistenceService {
  bool autoSync = false;
  bool syncOnResume = true;
  bool autoCopyIncoming = true;

  @override
  bool isAutoClipboardSyncEnabled() => autoSync;

  @override
  Future<void> setAutoClipboardSyncEnabled(bool value) async {
    autoSync = value;
  }

  @override
  bool isSyncClipboardOnResume() => syncOnResume;

  @override
  Future<void> setSyncClipboardOnResume(bool value) async {
    syncOnResume = value;
  }

  @override
  bool isAutoCopyIncomingClipboard() => autoCopyIncoming;

  @override
  Future<void> setAutoCopyIncomingClipboard(bool value) async {
    autoCopyIncoming = value;
  }
}

ChannelTextMessage _msg({
  required String id,
  required bool isClipboard,
  required bool isPersonalChannel,
  String channelConfigId = 'ch-1',
  bool outgoing = false,
  bool isRead = false,
  DateTime? createdAt,
}) {
  return ChannelTextMessage(
    id: id,
    channelConfigId: channelConfigId,
    channelName: isPersonalChannel ? 'Home' : 'Friend',
    isPersonalChannel: isPersonalChannel,
    senderAlias: 'PC',
    senderFingerprint: 'FP-PC',
    isClipboard: isClipboard,
    text: 'sample-$id',
    createdAt: createdAt ?? DateTime.utc(2026, 12, 27, 12, 0),
    outgoing: outgoing,
    offlineReplayed: false,
    isRead: isRead,
  );
}

Device _device({
  required String fingerprint,
  required String alias,
  String? ip,
  String? signalingId,
  List<DeviceChannel> channels = const [],
}) {
  return Device(
    signalingId: signalingId,
    ip: ip,
    version: '2.2',
    port: 53317,
    https: true,
    fingerprint: fingerprint,
    alias: alias,
    deviceModel: null,
    deviceType: DeviceType.mobile,
    download: false,
    channels: channels,
  );
}

void main() {
  RefenaContainer createContainer() {
    return RefenaContainer(
      overrides: [
        persistenceProvider.overrideWithValue(_FakePersistenceService()),
      ],
    );
  }

  test('deduplicates messages and tracks unread count', () {
    final container = createContainer();
    container.redux(channelMessagesProvider).dispatch(AddChannelTextMessageAction(_msg(id: 'm1', isClipboard: false, isPersonalChannel: false)));
    container.redux(channelMessagesProvider).dispatch(AddChannelTextMessageAction(_msg(id: 'm1', isClipboard: false, isPersonalChannel: false)));
    container
        .redux(channelMessagesProvider)
        .dispatch(AddChannelTextMessageAction(_msg(id: 'm2', isClipboard: false, isPersonalChannel: true, outgoing: true, isRead: true)));

    final s1 = container.read(channelMessagesProvider);
    expect(s1.messages.length, 2);
    expect(s1.unreadCount, 1);

    container.redux(channelMessagesProvider).dispatch(MarkAllChannelMessagesReadAction());
    expect(container.read(channelMessagesProvider).unreadCount, 0);

    container.redux(channelMessagesProvider).dispatch(ClearChannelMessagesAction());
    expect(container.read(channelMessagesProvider).messages, isEmpty);
  });

  test('strictly rejects clipboard sync messages on shared channels', () {
    final container = createContainer();

    // Shared channel clipboard MUST be dropped.
    container
        .redux(channelMessagesProvider)
        .dispatch(AddChannelTextMessageAction(_msg(id: 'clip-shared', isClipboard: true, isPersonalChannel: false)));
    expect(container.read(channelMessagesProvider).messages, isEmpty);

    // Personal channel clipboard IS accepted.
    container
        .redux(channelMessagesProvider)
        .dispatch(AddChannelTextMessageAction(_msg(id: 'clip-personal', isClipboard: true, isPersonalChannel: true)));
    expect(container.read(channelMessagesProvider).messages.length, 1);
    expect(container.read(channelMessagesProvider).messages.first.id, 'clip-personal');

    // LAN room clipboard MUST also be dropped.
    container
        .redux(channelMessagesProvider)
        .dispatch(AddChannelTextMessageAction(_msg(id: 'clip-lan', isClipboard: true, isPersonalChannel: false, channelConfigId: lanChatChannelId)));
    expect(container.read(channelMessagesProvider).messages.length, 1);
  });

  test('filters messages, unread counts, read/clear actions per room', () {
    final container = createContainer();
    final notifier = container.redux(channelMessagesProvider);

    notifier.dispatch(AddChannelTextMessageAction(_msg(id: 'a1', isClipboard: false, isPersonalChannel: true, channelConfigId: 'ch-a')));
    notifier.dispatch(
      AddChannelTextMessageAction(_msg(id: 'a2', isClipboard: false, isPersonalChannel: true, channelConfigId: 'ch-a', outgoing: true, isRead: true)),
    );
    notifier.dispatch(AddChannelTextMessageAction(_msg(id: 'b1', isClipboard: false, isPersonalChannel: false, channelConfigId: 'ch-b')));
    notifier.dispatch(AddChannelTextMessageAction(_msg(id: 'l1', isClipboard: false, isPersonalChannel: false, channelConfigId: lanChatChannelId)));

    final state = container.read(channelMessagesProvider);
    expect(state.unreadCount, 3);
    expect(state.unreadCountForRoom('ch-a'), 1);
    expect(state.unreadCountForRoom('ch-b'), 1);
    expect(state.unreadCountForRoom(lanChatChannelId), 1);

    // Chronological ordering: oldest first.
    expect(state.messagesForRoom('ch-a').map((m) => m.id).toList(), ['a1', 'a2']);
    expect(state.latestMessageForRoom('ch-a')?.id, 'a2');

    // Mark only room ch-a as read.
    notifier.dispatch(MarkRoomMessagesReadAction('ch-a'));
    final afterRead = container.read(channelMessagesProvider);
    expect(afterRead.unreadCountForRoom('ch-a'), 0);
    expect(afterRead.unreadCountForRoom('ch-b'), 1);
    expect(afterRead.unreadCountForRoom(lanChatChannelId), 1);

    // Clear only room ch-b.
    notifier.dispatch(ClearRoomMessagesAction('ch-b'));
    final afterClear = container.read(channelMessagesProvider);
    expect(afterClear.messagesForRoom('ch-b'), isEmpty);
    expect(afterClear.messagesForRoom('ch-a').length, 2);
    expect(afterClear.messagesForRoom(lanChatChannelId).length, 1);
  });

  test('NearbyDevicesState separates lanDevices and publicDevices with LAN-first merge', () {
    final lanOnly = _device(
      fingerprint: 'FP-LAN',
      alias: 'Office PC',
      ip: '192.168.1.10',
      channels: const [HttpChannel(host: '192.168.1.10', port: 53317, https: true)],
    );
    final dualLan = _device(
      fingerprint: 'FP-DUAL',
      alias: 'My Phone',
      ip: '192.168.1.20',
      channels: const [HttpChannel(host: '192.168.1.20', port: 53317, https: true)],
    );
    const sigCh1 = SignalingChannel(
      signalingServer: 'wss://example.com/v1/ws',
      channelConfigId: 'ch-1',
      channelName: 'Home',
      isPersonal: true,
    );
    const sigCh2 = SignalingChannel(
      signalingServer: 'wss://example.com/v1/ws',
      channelConfigId: 'ch-2',
      channelName: 'Friends',
      isPersonal: false,
    );
    final dualSig1 = _device(
      fingerprint: 'FP-DUAL',
      alias: 'My Phone',
      signalingId: 'sig-dual',
      channels: [sigCh1],
    );
    final dualSig2 = _device(
      fingerprint: 'FP-DUAL',
      alias: 'My Phone',
      signalingId: 'sig-dual',
      channels: [sigCh2],
    );
    final publicOnly = _device(
      fingerprint: 'FP-PUB',
      alias: 'Remote Tablet',
      signalingId: 'sig-pub',
      channels: [sigCh1],
    );

    final state = NearbyDevicesState(
      runningFavoriteScan: false,
      runningIps: const {},
      devices: {
        'FP-LAN': lanOnly,
        'FP-DUAL': dualLan,
      },
      signalingDevices: {
        'FP-DUAL': {dualSig1, dualSig2},
        'FP-PUB': {publicOnly},
      },
    );

    expect(state.lanDevices.map((d) => d.fingerprint).toSet(), {'FP-LAN', 'FP-DUAL'});
    expect(state.publicDevices.map((d) => d.fingerprint).toSet(), {'FP-DUAL', 'FP-PUB'});

    final mergedDual = state.publicDevices.firstWhere((d) => d.fingerprint == 'FP-DUAL');
    expect(mergedDual.ip, '192.168.1.20');
    expect(mergedDual.signalingId, 'sig-dual');
    expect(mergedDual.channels.whereType<SignalingChannel>().map((c) => c.channelConfigId).toSet(), {'ch-1', 'ch-2'});

    final pubOnlyResult = state.publicDevices.firstWhere((d) => d.fingerprint == 'FP-PUB');
    expect(pubOnlyResult.ip, isNull);
    expect(pubOnlyResult.signalingId, 'sig-pub');
  });

  test('continuous clipboard polling defaults off and resume sync defaults on', () async {
    final container = createContainer();
    expect(container.read(channelMessagesProvider).autoClipboardSyncEnabled, isFalse);
    expect(container.read(syncClipboardOnResumeProvider), isTrue);

    await container.notifier(syncClipboardOnResumeProvider).setEnabled(false);
    expect(container.read(syncClipboardOnResumeProvider), isFalse);

    final watcher = container.read(clipboardSyncProvider);
    expect(watcher.isPollingActive, isFalse);
  });

  test('chat room helpers exclude clipboard sync entries from timeline and unread counts', () {
    final container = createContainer();
    final notifier = container.redux(channelMessagesProvider);

    notifier.dispatch(AddChannelTextMessageAction(_msg(id: 'c1', isClipboard: false, isPersonalChannel: true, channelConfigId: 'ch-p')));
    notifier.dispatch(AddChannelTextMessageAction(_msg(id: 'clip1', isClipboard: true, isPersonalChannel: true, channelConfigId: 'ch-p')));

    final state = container.read(channelMessagesProvider);
    expect(state.messages.length, 2);
    expect(state.chatMessagesForRoom('ch-p').map((m) => m.id).toList(), ['c1']);
    expect(state.latestChatMessageForRoom('ch-p')?.id, 'c1');
    expect(state.chatUnreadCount, 1);
    expect(state.chatUnreadCountForRoom('ch-p'), 1);
  });
}
