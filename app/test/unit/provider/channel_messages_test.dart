import 'package:localsend_app/model/persistence/channel_text_message.dart';
import 'package:localsend_app/model/persistence/server_profile.dart';
import 'package:localsend_app/model/persistence/trusted_lan_clipboard_device.dart';
import 'package:localsend_app/model/state/nearby_devices_state.dart';
import 'package:localsend_app/pages/tabs/chat_tab.dart';
import 'package:localsend_app/provider/favorites_provider.dart';
import 'package:localsend_app/provider/logging/discovery_logs_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/provider/network/webrtc/clipboard_sync_service.dart';
import 'package:localsend_app/provider/network/webrtc/webrtc_sender.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:mockito/mockito.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:test/test.dart';

class _FakeIsolateController extends Fake implements IsolateController {}

class _FakeFavoritesService extends Fake implements FavoritesService {}

class _FakeDiscoveryLogger extends Fake implements DiscoveryLogger {}

class _FakePersistenceService extends Fake implements PersistenceService {
  bool autoSync = false;
  bool syncOnResume = true;
  bool autoCopyIncoming = true;
  bool quickPushNotif = false;
  List<ChannelTextMessage> savedMessages = [];
  List<TrustedLanClipboardDevice> trustedDevices = [];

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

  @override
  List<ChannelTextMessage> getChannelMessages() => List<ChannelTextMessage>.from(savedMessages);

  @override
  Future<void> setChannelMessages(List<ChannelTextMessage> messages) async {
    savedMessages = List<ChannelTextMessage>.from(messages);
  }

  @override
  List<TrustedLanClipboardDevice> getTrustedLanClipboardDevices() => List<TrustedLanClipboardDevice>.from(trustedDevices);

  @override
  Future<void> setTrustedLanClipboardDevices(List<TrustedLanClipboardDevice> devices) async {
    trustedDevices = List<TrustedLanClipboardDevice>.from(devices);
  }

  @override
  bool isClipboardQuickPushNotificationEnabled() => quickPushNotif;

  @override
  Future<void> setClipboardQuickPushNotificationEnabled(bool enabled) async {
    quickPushNotif = enabled;
  }

  @override
  bool isShizukuBackgroundClipboardEnabled() => false;

  @override
  Future<void> setShizukuBackgroundClipboardEnabled(bool enabled) async {}

  @override
  List<ServerProfile> getServerProfiles() => const [];

  @override
  Future<void> setServerProfiles(List<ServerProfile> profiles) async {}

  @override
  bool isServerProfilesMigrated() => true;

  @override
  Future<void> setServerProfilesMigrated(bool value) async {}

  @override
  String? getLastServerProfileId() => null;

  @override
  Future<void> setLastServerProfileId(String? id) async {}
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

  test('enforces per-room 100 message cap without evicting other rooms', () {
    final container = createContainer();
    final notifier = container.redux(channelMessagesProvider);

    notifier.dispatch(AddChannelTextMessageAction(_msg(id: 'other-1', isClipboard: false, isPersonalChannel: false, channelConfigId: 'ch-b')));
    for (var i = 0; i < 105; i++) {
      notifier.dispatch(AddChannelTextMessageAction(_msg(id: 'a-$i', isClipboard: false, isPersonalChannel: false, channelConfigId: 'ch-a')));
    }

    final state = container.read(channelMessagesProvider);
    final roomA = state.messagesForRoom('ch-a');
    final roomB = state.messagesForRoom('ch-b');

    expect(roomA.length, 100);
    expect(roomA.first.id, 'a-5');
    expect(roomA.last.id, 'a-104');
    expect(roomB.map((m) => m.id).toList(), ['other-1']);
  });

  test('persists chat messages across restarts while excluding clipboard entries', () async {
    final persistence = _FakePersistenceService();
    final container1 = RefenaContainer(
      overrides: [persistenceProvider.overrideWithValue(persistence)],
    );

    container1
        .redux(channelMessagesProvider)
        .dispatch(AddChannelTextMessageAction(_msg(id: 'chat-1', isClipboard: false, isPersonalChannel: true, channelConfigId: 'ch-p')));
    container1
        .redux(channelMessagesProvider)
        .dispatch(AddChannelTextMessageAction(_msg(id: 'clip-1', isClipboard: true, isPersonalChannel: true, channelConfigId: 'ch-p')));
    await Future<void>.delayed(Duration.zero);

    expect(persistence.savedMessages.map((m) => m.id).toList(), ['chat-1']);

    final container2 = RefenaContainer(
      overrides: [persistenceProvider.overrideWithValue(persistence)],
    );
    final restored = container2.read(channelMessagesProvider).messages;
    expect(restored.map((m) => m.id).toList(), ['chat-1']);
  });

  test('UnregisterSignalingDeviceAction removes empty fingerprint map entries', () {
    final container = RefenaContainer(
      overrides: [
        nearbyDevicesProvider.overrideWithNotifier(
          (ref) => NearbyDevicesService(
            isolateController: _FakeIsolateController(),
            favoriteService: _FakeFavoritesService(),
            discoveryLogs: _FakeDiscoveryLogger(),
          ),
        ),
      ],
    );

    final dev = _device(
      fingerprint: 'FP-GONE',
      alias: 'Temp Peer',
      signalingId: 'sig-1',
      channels: const [
        SignalingChannel(
          signalingServer: 'wss://example.com/v1/ws',
          channelConfigId: 'ch-1',
          channelName: 'Home',
          isPersonal: true,
        ),
      ],
    );

    container.redux(nearbyDevicesProvider).dispatch(RegisterSignalingDeviceAction(dev));
    expect(container.read(nearbyDevicesProvider).signalingDevices.containsKey('FP-GONE'), isTrue);

    container.redux(nearbyDevicesProvider).dispatch(UnregisterSignalingDeviceAction('sig-1'));
    expect(container.read(nearbyDevicesProvider).signalingDevices, isEmpty);
  });

  test('RegisterSignalingDeviceAction replaces stale signalingId on same channel while keeping other channels', () {
    final container = RefenaContainer(
      overrides: [
        nearbyDevicesProvider.overrideWithNotifier(
          (ref) => NearbyDevicesService(
            isolateController: _FakeIsolateController(),
            favoriteService: _FakeFavoritesService(),
            discoveryLogs: _FakeDiscoveryLogger(),
          ),
        ),
      ],
    );
    const ch1 = SignalingChannel(
      signalingServer: 'wss://example.com/v1/ws',
      channelConfigId: 'ch-1',
      channelName: 'Room 1',
      isPersonal: false,
    );
    const ch2 = SignalingChannel(
      signalingServer: 'wss://example.com/v1/ws',
      channelConfigId: 'ch-2',
      channelName: 'Room 2',
      isPersonal: false,
    );

    final oldCh1 = _device(
      fingerprint: 'FP-PEER',
      alias: 'Remote PC',
      signalingId: 'sig-ch1-old',
      channels: [ch1],
    );
    final peerCh2 = _device(
      fingerprint: 'FP-PEER',
      alias: 'Remote PC',
      signalingId: 'sig-ch2-live',
      channels: [ch2],
    );
    final newCh1 = _device(
      fingerprint: 'FP-PEER',
      alias: 'Remote PC',
      signalingId: 'sig-ch1-new',
      channels: [ch1],
    );

    final notifier = container.redux(nearbyDevicesProvider);
    notifier.dispatch(RegisterSignalingDeviceAction(oldCh1));
    notifier.dispatch(RegisterSignalingDeviceAction(peerCh2));
    notifier.dispatch(RegisterSignalingDeviceAction(newCh1));

    final state = container.read(nearbyDevicesProvider);
    expect(state.signalingIdForChannel('FP-PEER', 'ch-1'), 'sig-ch1-new');
    expect(state.signalingIdForChannel('FP-PEER', 'ch-2'), 'sig-ch2-live');
    expect(state.signalingDevices['FP-PEER']!.map((d) => d.signalingId).toSet(), {'sig-ch1-new', 'sig-ch2-live'});
  });

  test('NearbyDevicesState.publicDevicesForChannel returns channel-specific signalingId and preserves LAN merge', () {
    final dualLan = _device(
      fingerprint: 'FP-DUAL',
      alias: 'Remote Phone',
      ip: '192.168.1.33',
      channels: const [HttpChannel(host: '192.168.1.33', port: 53317, https: true)],
    );
    const ch1 = SignalingChannel(
      signalingServer: 'wss://example.com/v1/ws',
      channelConfigId: 'ch-1',
      channelName: 'Room 1',
      isPersonal: true,
    );
    const ch2 = SignalingChannel(
      signalingServer: 'wss://example.com/v1/ws',
      channelConfigId: 'ch-2',
      channelName: 'Room 2',
      isPersonal: false,
    );
    final peerCh1 = _device(
      fingerprint: 'FP-DUAL',
      alias: 'Remote Phone',
      signalingId: 'sig-ch1',
      channels: [ch1],
    );
    final peerCh2 = _device(
      fingerprint: 'FP-DUAL',
      alias: 'Remote Phone',
      signalingId: 'sig-ch2',
      channels: [ch2],
    );

    final state = NearbyDevicesState(
      runningFavoriteScan: false,
      runningIps: const {},
      devices: {'FP-DUAL': dualLan},
      signalingDevices: {
        'FP-DUAL': {peerCh1, peerCh2},
      },
    );

    final ch1Devices = state.publicDevicesForChannel('ch-1');
    final ch2Devices = state.publicDevicesForChannel('ch-2');

    expect(ch1Devices.single.signalingId, 'sig-ch1');
    expect(ch1Devices.single.ip, '192.168.1.33');
    expect(ch1Devices.single.channels.first, ch1);

    expect(ch2Devices.single.signalingId, 'sig-ch2');
    expect(ch2Devices.single.ip, '192.168.1.33');
    expect(ch2Devices.single.channels.first, ch2);

    expect(state.publicDevicesForChannel('ch-missing'), isEmpty);
    expect(state.signalingIdForChannel('FP-DUAL', 'ch-missing'), isNull);
  });

  group('WebRTC transfer stats formatters', () {
    test('formats ETA across seconds, minutes, and hours', () {
      expect(formatWebRtcEta(12), '剩余 12 秒');
      expect(formatWebRtcEta(120), '剩余 2 分');
      expect(formatWebRtcEta(135), '剩余 2 分 15 秒');
      expect(formatWebRtcEta(3720), '剩余 1 小时 2 分');
    });

    test('formats transfer size with optional speed and ETA', () {
      final base = formatWebRtcTransferStats(sentBytes: 1024 * 1024, totalBytes: 10 * 1024 * 1024);
      expect(base, contains('/'));
      expect(base, isNot(contains('/s')));

      final withSpeed = formatWebRtcTransferStats(
        sentBytes: 2 * 1024 * 1024,
        totalBytes: 10 * 1024 * 1024,
        speedBytesPerSec: 1024 * 1024,
      );
      expect(withSpeed, contains('/s'));
      expect(withSpeed, contains('剩余 8 秒'));

      final finished = formatWebRtcTransferStats(
        sentBytes: 10 * 1024 * 1024,
        totalBytes: 10 * 1024 * 1024,
        speedBytesPerSec: 2 * 1024 * 1024,
      );
      expect(finished, contains('/s'));
      expect(finished, isNot(contains('剩余')));
    });
  });

  group('extractMessageUrls', () {
    test('extracts, trims punctuation, balances parentheses, and deduplicates URLs', () {
      const text =
          '看看这个 https://github.com/wikze/Rmsend，还有 https://en.wikipedia.org/wiki/Rust_(programming_language)！'
          '重复链接 (https://github.com/wikze/Rmsend) 和 http://example.com:8080/a?b=1.';
      expect(extractMessageUrls(text), [
        'https://github.com/wikze/Rmsend',
        'https://en.wikipedia.org/wiki/Rust_(programming_language)',
        'http://example.com:8080/a?b=1',
      ]);
      expect(extractMessageUrls('普通文本没有链接'), isEmpty);
    });
  });
}
