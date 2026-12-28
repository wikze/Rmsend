import 'dart:convert';

import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/favorites_provider.dart';
import 'package:localsend_app/provider/logging/discovery_logs_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/webrtc/file_fallback_service.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/rust/api/model.dart' as rust;
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:mockito/mockito.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:test/test.dart';
import 'package:uuid/uuid.dart';

import '../../mocks.mocks.dart';

class _FakeIsolateController extends Fake implements IsolateController {}

class _FakeFavoritesService extends Fake implements FavoritesService {}

class _FakeDiscoveryLogger extends Fake implements DiscoveryLogger {}

void main() {
  group('ChannelConfig rename metadata', () {
    test('connectionSignature ignores name and nameUpdatedAt changes', () {
      const a = ChannelConfig(
        id: 'ch-1',
        name: 'Old Name',
        serverUrl: 'wss://example.com/v1/ws',
        channelId: 'room1',
        nameUpdatedAt: 100,
      );
      final b = a.copyWith(name: 'New Name', nameUpdatedAt: 200);
      expect(a.connectionSignature, b.connectionSignature);
    });

    test('toShareUri and tryParseShareUri round-trip nameUpdatedAt', () {
      const original = ChannelConfig(
        id: 'ch-1',
        name: 'Synced Name',
        serverUrl: 'wss://example.com/v1/ws',
        channelId: 'room1',
        nameUpdatedAt: 1700000000123,
      );
      final parsed = ChannelConfig.tryParseShareUri(original.toShareUri(includePersonalFlag: false));
      expect(parsed, isNotNull);
      expect(parsed!.name, 'Synced Name');
      expect(parsed.nameUpdatedAt, 1700000000123);
    });
  });

  group('Channel rename sync actions and incoming frames', () {
    late MockPersistenceService persistence;
    late RefenaContainer container;
    late ChannelConfig initialConfig;

    setUp(() {
      persistence = MockPersistenceService();
      initialConfig = const ChannelConfig(
        id: 'ch-1',
        name: 'Initial',
        serverUrl: 'wss://example.com/v1/ws',
        channelId: 'room1',
        nameUpdatedAt: 1000,
      );
      when(persistence.getChannels()).thenReturn([initialConfig]);
      when(persistence.setChannels(any)).thenAnswer((_) async {});
      when(persistence.getWebRtcPrivateKey()).thenReturn(null);

      container = RefenaContainer(
        overrides: [
          persistenceProvider.overrideWithValue(persistence),
          nearbyDevicesProvider.overrideWithNotifier(
            (ref) => NearbyDevicesService(
              isolateController: _FakeIsolateController(),
              favoriteService: _FakeFavoritesService(),
              discoveryLogs: _FakeDiscoveryLogger(),
            ),
          ),
        ],
      );

      final peer = const Device(
        signalingId: '11111111-1111-1111-1111-111111111111',
        ip: null,
        version: '2.1',
        port: -1,
        https: false,
        fingerprint: 'PEER_FP',
        alias: 'Phone',
        deviceModel: 'Pixel',
        deviceType: DeviceType.mobile,
        download: false,
        channels: [
          SignalingChannel(
            signalingServer: 'wss://example.com/v1/ws',
            channelConfigId: 'ch-1',
            channelName: 'Initial',
            isPersonal: false,
          ),
        ],
      );
      container.redux(nearbyDevicesProvider).dispatch(RegisterSignalingDeviceAction(peer));
    });

    test('ApplyRemoteChannelRenameAction applies newer timestamp and updates signaling device label', () async {
      await container
          .redux(channelsProvider)
          .dispatchAsync(
            ApplyRemoteChannelRenameAction(
              channelConfigId: 'ch-1',
              name: 'New Room',
              updatedAt: 2000,
            ),
          );

      expect(container.read(channelsProvider).single.name, 'New Room');
      expect(container.read(channelsProvider).single.nameUpdatedAt, 2000);
      final devices = container.read(nearbyDevicesProvider).publicDevices;
      expect(devices.single.channels.whereType<SignalingChannel>().single.channelName, 'New Room');

      // Older or equal timestamps are ignored.
      await container
          .redux(channelsProvider)
          .dispatchAsync(
            ApplyRemoteChannelRenameAction(
              channelConfigId: 'ch-1',
              name: 'Stale Room',
              updatedAt: 1500,
            ),
          );
      await container
          .redux(channelsProvider)
          .dispatchAsync(
            ApplyRemoteChannelRenameAction(
              channelConfigId: 'ch-1',
              name: 'Same Ts Room',
              updatedAt: 2000,
            ),
          );
      expect(container.read(channelsProvider).single.name, 'New Room');
      expect(container.read(channelsProvider).single.nameUpdatedAt, 2000);
    });

    test('FileFallbackService handles channel_rename frames and ignores invalid/stale ones', () async {
      final service = container.read(fileFallbackProvider);

      WsServerRelayTextMessage makeFrame(Map<String, dynamic> body) {
        return WsServerRelayTextMessage(
          messageId: UuidValue.fromString('22222222-2222-2222-2222-222222222222'),
          sender: ClientInfo(
            id: UuidValue.fromString('11111111-1111-1111-1111-111111111111'),
            alias: 'Phone',
            version: '2.1',
            deviceModel: 'Pixel',
            deviceType: rust.DeviceType.mobile,
            token: 'PEER_FP',
          ),
          kind: ChannelMessageKind.fileFallback,
          encrypted: false,
          nonce: '',
          payload: jsonEncode(body),
          createdAt: BigInt.from(3000),
          offline: false,
        );
      }

      // Invalid empty name & oversized name & stale timestamp should be ignored.
      await service.handleIncomingFrame(
        config: initialConfig,
        connection: null,
        e2eKey: null,
        relayed: makeFrame({'t': 'channel_rename', 'tid': '1', 'name': '   ', 'ts': 5000}),
      );
      await service.handleIncomingFrame(
        config: initialConfig,
        connection: null,
        e2eKey: null,
        relayed: makeFrame({'t': 'channel_rename', 'tid': '2', 'name': 'x' * 65, 'ts': 5000}),
      );
      await service.handleIncomingFrame(
        config: initialConfig,
        connection: null,
        e2eKey: null,
        relayed: makeFrame({'t': 'channel_rename', 'tid': '3', 'name': 'Old', 'ts': 900}),
      );
      await Future<void>.delayed(Duration.zero);
      expect(container.read(channelsProvider).single.name, 'Initial');

      // Valid newer rename updates both channel config and nearby device label.
      await service.handleIncomingFrame(
        config: initialConfig,
        connection: null,
        e2eKey: null,
        relayed: makeFrame({'t': 'channel_rename', 'tid': '4', 'name': '家庭共享', 'ts': 3000}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(container.read(channelsProvider).single.name, '家庭共享');
      expect(container.read(channelsProvider).single.nameUpdatedAt, 3000);
      final devices = container.read(nearbyDevicesProvider).publicDevices;
      expect(devices.single.channels.whereType<SignalingChannel>().single.channelName, '家庭共享');
    });
  });
}
