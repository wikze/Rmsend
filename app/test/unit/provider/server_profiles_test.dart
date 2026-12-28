import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/persistence/server_profile.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/server_profiles_provider.dart';
import 'package:refena_flutter/refena_flutter.dart';

class _FakePersistenceService extends Fake implements PersistenceService {
  List<ChannelConfig> channels = [];
  List<ServerProfile> profiles = [];
  bool migrated = false;
  String? lastProfileId;

  @override
  List<ChannelConfig> getChannels() => List<ChannelConfig>.from(channels);

  @override
  Future<void> setChannels(List<ChannelConfig> next) async {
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

void main() {
  group('ServerProfile', () {
    test('JSON round-trip and plain URI encode/parse', () {
      const profile = ServerProfile(
        id: 'srv-1',
        name: 'My ECS',
        serverUrl: 'wss://rmsend.example.com/v1/ws',
        serverToken: 'secret-token',
        stunServers: ['stun:1.2.3.4:3478'],
        turnUrl: 'turn:1.2.3.4:3478',
        turnUsername: 'rmsend',
        turnCredential: 'turn-pw',
        createdAtMs: 123456,
      );

      final restored = ServerProfile.fromJson(profile.toJson());
      expect(restored.id, 'srv-1');
      expect(restored.name, 'My ECS');
      expect(restored.serverUrl, 'wss://rmsend.example.com/v1/ws');
      expect(restored.serverToken, 'secret-token');
      expect(restored.turnUrl, 'turn:1.2.3.4:3478');

      final uri = profile.toPlainShareUri();
      expect(uri, startsWith('rmsend://server?d='));
      final parsed = ServerProfile.tryParseUri(uri);
      expect(parsed, isA<PlainServerUri>());
      final p = (parsed! as PlainServerUri).profile;
      expect(p.serverUrl, profile.serverUrl);
      expect(p.serverToken, profile.serverToken);
      expect(p.turnUsername, profile.turnUsername);
    });

    test('tryParseUri detects encrypted rmsend://server?e= payload', () {
      final parsed = ServerProfile.tryParseUri('rmsend://server?e=AQIDBAUG');
      expect(parsed, isA<EncryptedServerUri>());
      expect((parsed! as EncryptedServerUri).encodedPayload, 'AQIDBAUG');
      expect(ServerProfile.tryParseUri('rmsend://channel?d=abc'), isNull);
    });
  });

  group('ChannelConfig scoped ticket sharing', () {
    test('toShareUri supports overrideServerToken and imported channel is external', () {
      const ch = ChannelConfig(
        id: 'c-1',
        name: 'Friend Room',
        serverUrl: 'wss://rmsend.example.com/v1/ws',
        channelId: 'room-1',
        password: 'pw',
        serverToken: 'master-token',
        serverProfileId: 'srv-1',
      );
      final uri = ch.toShareUri(
        includePersonalFlag: false,
        includeTurn: false,
        overrideServerToken: 'tkt_scoped_123',
      );
      final imported = ChannelConfig.tryParseShareUri(uri)!;
      expect(imported.serverToken, 'tkt_scoped_123');
      expect(imported.serverProfileId, isNull);
    });
  });

  group('ServerProfilesNotifier', () {
    test('auto-migrates unique legacy channels, ignores guest tickets, and syncs updates', () async {
      final persistence = _FakePersistenceService()
        ..channels = [
          const ChannelConfig(
            id: 'c-1',
            name: 'Home',
            serverUrl: 'wss://my.example.com/v1/ws/',
            channelId: 'home-1',
            serverToken: 'admin-tok',
          ),
          const ChannelConfig(
            id: 'c-2',
            name: 'Work',
            serverUrl: 'wss://my.example.com/v1/ws',
            channelId: 'work-2',
            serverToken: 'admin-tok',
          ),
          const ChannelConfig(
            id: 'c-ext',
            name: 'Friend External',
            serverUrl: 'wss://friend.example.com/v1/ws',
            channelId: 'f-1',
            serverToken: 'tkt_guest_only',
          ),
        ];

      final container = RefenaContainer(
        overrides: [
          persistenceProvider.overrideWithValue(persistence),
        ],
      );

      final profiles = container.read(serverProfilesProvider);
      await Future<void>.delayed(Duration.zero);

      expect(profiles.length, 1);
      expect(profiles.single.serverUrl, 'wss://my.example.com/v1/ws/');
      expect(persistence.migrated, isTrue);

      // Update profile and sync linked channels; external ticketed channel must stay untouched.
      final updatedProfile = profiles.single.copyWith(
        serverUrl: 'wss://new.example.com/v1/ws',
        serverToken: 'new-admin-tok',
      );
      await container.notifier(serverProfilesProvider).updateProfile(updatedProfile, syncLinkedChannels: true);

      final updatedChannels = container.read(channelsProvider);
      expect(updatedChannels.firstWhere((c) => c.id == 'c-1').serverUrl, 'wss://new.example.com/v1/ws');
      expect(updatedChannels.firstWhere((c) => c.id == 'c-2').serverToken, 'new-admin-tok');
      expect(updatedChannels.firstWhere((c) => c.id == 'c-ext').serverUrl, 'wss://friend.example.com/v1/ws');
      expect(updatedChannels.firstWhere((c) => c.id == 'c-ext').serverToken, 'tkt_guest_only');
    });
  });
}
