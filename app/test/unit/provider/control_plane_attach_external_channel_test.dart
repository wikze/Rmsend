import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/persistence/server_profile.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/control_plane/control_plane_service.dart';
import 'package:localsend_app/provider/control_plane/device_identity_service.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:refena_flutter/refena_flutter.dart';

class _FakePersistenceService extends Fake implements PersistenceService {
  List<ChannelConfig> channels = [];
  List<ServerProfile> profiles = [];
  bool migrated = true;
  String? lastProfileId;
  int setChannelsCalls = 0;

  @override
  List<ChannelConfig> getChannels() => List<ChannelConfig>.from(channels);

  @override
  Future<void> setChannels(List<ChannelConfig> next) async {
    setChannelsCalls++;
    channels = List<ChannelConfig>.from(next);
  }

  @override
  List<ServerProfile> getServerProfiles() => List<ServerProfile>.from(profiles);

  @override
  Future<void> setServerProfiles(List<ServerProfile> next) async {
    profiles = List<ServerProfile>.from(next);
  }

  @override
  bool isServerProfilesMigrated() => migrated;

  @override
  Future<void> setServerProfilesMigrated(bool value) async {
    migrated = value;
  }

  @override
  String? getLastServerProfileId() => lastProfileId;

  @override
  Future<void> setLastServerProfileId(String? id) async {
    lastProfileId = id;
  }
}

class _FakeIdentity extends Fake implements DeviceIdentityService {}

class _RecordingControlPlaneService extends ControlPlaneService {
  _RecordingControlPlaneService(super.ref, super.persistence, super.identity);

  final List<(String, bool)> syncCalls = [];
  SyncResultSummary syncResult = const SyncResultSummary(ok: true, message: 'synced');

  @override
  Future<SyncResultSummary> syncFromServer(String profileId, {bool forceFull = false}) async {
    syncCalls.add((profileId, forceFull));
    return syncResult;
  }
}

const _serverUrl = 'wss://sync.example.com/rmsend/v1/ws';

ChannelConfig _importedChannel({String id = 'imported-1', String channelId = 'room-imp'}) {
  return ChannelConfig(
    id: id,
    name: 'Imported',
    serverUrl: _serverUrl,
    channelId: channelId,
    password: 'pw',
    serverManaged: true,
    serverProfileId: null,
    enabled: false,
  );
}

ServerProfile _owner() => const ServerProfile(
  id: 'owner-1',
  name: 'My Server',
  serverUrl: _serverUrl,
  serverId: 'srv-1',
  deviceId: 'dev-1',
  role: 'owner',
  entryUrl: 'https://sync.example.com',
);

ServerProfile _pending() => const ServerProfile(
  id: 'pending-1',
  name: 'My Server',
  serverUrl: _serverUrl,
  serverId: 'srv-1',
  role: 'pending',
  entryUrl: 'https://sync.example.com',
);

void main() {
  late _FakePersistenceService persistence;
  late RefenaContainer container;
  late _RecordingControlPlaneService service;

  setUp(() {
    persistence = _FakePersistenceService()
      ..channels = [_importedChannel()]
      ..profiles = [_owner(), _pending()];
    container = RefenaContainer(
      overrides: [
        persistenceProvider.overrideWithValue(persistence),
        controlPlaneProvider.overrideWithNotifier(
          (ref) => _RecordingControlPlaneService(ref, persistence, _FakeIdentity()),
        ),
      ],
    );
    service = container.notifier(controlPlaneProvider) as _RecordingControlPlaneService;
  });

  tearDown(() {
    container.disposeContainer();
  });

  test('owner attach writes serverProfileId on the channel and triggers a forced full sync', () async {
    final res = await service.attachExternalChannel('imported-1', _owner());

    expect(res.ok, isTrue);
    expect(service.syncCalls, [('owner-1', true)]);
    final channels = container.read(channelsProvider);
    expect(channels, hasLength(1));
    expect(channels.single.id, 'imported-1', reason: 'local channel id (chat history key) must be preserved');
    expect(channels.single.serverProfileId, 'owner-1');
    expect(channels.single.serverManaged, isTrue);
    expect(persistence.channels.single.serverProfileId, 'owner-1');
  });

  test('pending attach only links the channel and does not trigger a sync', () async {
    final res = await service.attachExternalChannel('imported-1', _pending());

    expect(res.ok, isTrue);
    expect(res.message, contains('等待'));
    expect(service.syncCalls, isEmpty);
    expect(container.read(channelsProvider).single.serverProfileId, 'pending-1');
    expect(persistence.channels.single.serverProfileId, 'pending-1');
  });

  test('attach returns a readable error when the channel no longer exists', () async {
    final res = await service.attachExternalChannel('missing-channel', _owner());

    expect(res.ok, isFalse);
    expect(res.message, contains('频道已不存在'));
    expect(service.syncCalls, isEmpty);
    expect(container.read(channelsProvider).single.serverProfileId, isNull);
  });

  test('a failed owner sync still keeps the attachment (caller offers retry, never asks for a token again)', () async {
    service.syncResult = const SyncResultSummary(ok: false, message: '网络错误');

    final res = await service.attachExternalChannel('imported-1', _owner());

    expect(res.ok, isFalse);
    expect(res.message, '网络错误');
    expect(container.read(channelsProvider).single.serverProfileId, 'owner-1');
    expect(service.syncCalls, [('owner-1', true)]);
  });

  test('attach uses the latest channel state and is idempotent for the same profile', () async {
    await service.attachExternalChannel('imported-1', _owner());
    final callsAfterFirst = persistence.setChannelsCalls;
    service.syncCalls.clear();

    final res = await service.attachExternalChannel('imported-1', _owner());

    expect(res.ok, isTrue);
    expect(persistence.setChannelsCalls, callsAfterFirst, reason: 'no redundant write when already attached');
    expect(service.syncCalls, [('owner-1', true)]);
  });
}
