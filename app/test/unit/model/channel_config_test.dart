import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/state/nearby_devices_state.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:test/test.dart';

void main() {
  group('ChannelConfig validation', () {
    test('validates channel IDs', () {
      expect(ChannelConfig.isValidChannelId('home-private_01'), isTrue);
      expect(ChannelConfig.isValidChannelId('a'), isTrue);
      expect(ChannelConfig.isValidChannelId(''), isFalse);
      expect(ChannelConfig.isValidChannelId('has space'), isFalse);
      expect(ChannelConfig.isValidChannelId('中文'), isFalse);
      expect(ChannelConfig.isValidChannelId('a' * 65), isFalse);
    });

    test('validates server URLs', () {
      expect(ChannelConfig.isValidServerUrl('wss://rmsend.example.com/v1/ws'), isTrue);
      expect(ChannelConfig.isValidServerUrl('ws://127.0.0.1:3000/v1/ws'), isTrue);
      expect(ChannelConfig.isValidServerUrl('https://rmsend.example.com/v1/ws'), isFalse);
      expect(ChannelConfig.isValidServerUrl('wss://'), isFalse);
    });
  });

  group('ChannelConfig share URI', () {
    const sample = ChannelConfig(
      id: 'local-id',
      name: 'My Private',
      serverUrl: 'wss://rmsend.example.com/v1/ws',
      channelId: 'vault_1',
      password: 'secret-password',
      serverToken: 'srv-tok',
      isPersonal: true,
      enabled: true,
      stunServers: ['stun:1.2.3.4:3478'],
      turnUrl: 'turn:1.2.3.4:3478',
      turnUsername: 'rmsend',
      turnCredential: 'turn-pass',
    );

    test('strips isPersonal by default when includePersonalFlag is false', () {
      final uri = sample.toShareUri(includePersonalFlag: false);
      expect(uri, startsWith('rmsend://channel?d='));
      final parsed = ChannelConfig.tryParseShareUri(uri);
      expect(parsed, isNotNull);
      expect(parsed!.name, 'My Private');
      expect(parsed.serverUrl, sample.serverUrl);
      expect(parsed.channelId, sample.channelId);
      expect(parsed.password, sample.password);
      expect(parsed.serverToken, sample.serverToken);
      expect(parsed.isPersonal, isFalse);
      expect(parsed.stunServers, ['stun:1.2.3.4:3478']);
      expect(parsed.turnUrl, 'turn:1.2.3.4:3478');
      expect(parsed.turnUsername, 'rmsend');
      expect(parsed.turnCredential, 'turn-pass');
    });

    test('preserves isPersonal when includePersonalFlag is true', () {
      final uri = sample.toShareUri(includePersonalFlag: true);
      final parsed = ChannelConfig.tryParseShareUri(uri);
      expect(parsed, isNotNull);
      expect(parsed!.isPersonal, isTrue);
    });

    test('rejects invalid URIs', () {
      expect(ChannelConfig.tryParseShareUri('https://example.com'), isNull);
      expect(ChannelConfig.tryParseShareUri('rmsend://channel?d=not-valid-base64!!!'), isNull);
      expect(ChannelConfig.tryParseShareUri('rmsend://other?d=e30'), isNull);
    });

    test('strips TURN credentials when includeTurn is false while keeping STUN', () {
      final uri = sample.toShareUri(includePersonalFlag: false, includeTurn: false);
      final parsed = ChannelConfig.tryParseShareUri(uri);
      expect(parsed, isNotNull);
      expect(parsed!.stunServers, ['stun:1.2.3.4:3478']);
      expect(parsed.turnUrl, isEmpty);
      expect(parsed.turnUsername, isEmpty);
      expect(parsed.turnCredential, isEmpty);
    });
  });

  group('ChannelConfig matchesEndpoint', () {
    test('normalizes host case and trailing slashes', () {
      const a = ChannelConfig(
        id: 'id-1',
        name: 'Home',
        serverUrl: 'WSS://Rmsend.Example.COM/v1/ws///',
        channelId: 'vault_1',
      );
      const b = ChannelConfig(
        id: 'id-2',
        name: 'Home Copy',
        serverUrl: 'wss://rmsend.example.com/v1/ws',
        channelId: 'vault_1',
      );
      const diffChannel = ChannelConfig(
        id: 'id-3',
        name: 'Other',
        serverUrl: 'wss://rmsend.example.com/v1/ws',
        channelId: 'vault_2',
      );
      const diffHost = ChannelConfig(
        id: 'id-4',
        name: 'Other Host',
        serverUrl: 'wss://other.example.com/v1/ws',
        channelId: 'vault_1',
      );

      expect(a.matchesEndpoint(b), isTrue);
      expect(a.matchesEndpoint(diffChannel), isFalse);
      expect(a.matchesEndpoint(diffHost), isFalse);
    });
  });

  group('ChannelConfig toIceServers', () {
    test('builds STUN-only and STUN+TURN configs', () {
      const stunOnly = ChannelConfig(
        id: '1',
        name: 'A',
        serverUrl: 'wss://a.example.com/v1/ws',
        channelId: 'ch1',
        stunServers: ['stun:stun.example.com:3478'],
      );
      final s1 = stunOnly.toIceServers();
      expect(s1.length, 1);
      expect(s1[0].urls, ['stun:stun.example.com:3478']);
      expect(s1[0].username, isNull);

      const withTurn = ChannelConfig(
        id: '2',
        name: 'B',
        serverUrl: 'wss://b.example.com/v1/ws',
        channelId: 'ch2',
        stunServers: ['stun:stun.example.com:3478'],
        turnUrl: 'turn:turn.example.com:3478',
        turnUsername: 'user',
        turnCredential: 'pass',
      );
      final s2 = withTurn.toIceServers();
      expect(s2.length, 2);
      expect(s2[1].urls, ['turn:turn.example.com:3478']);
      expect(s2[1].username, 'user');
      expect(s2[1].credential, 'pass');
    });

    test('normalizes bare STUN and multi-entry TURN URLs', () {
      expect(ChannelConfig.normalizeStunUrl('stun.miwifi.com:3478'), 'stun:stun.miwifi.com:3478');
      expect(ChannelConfig.normalizeStunUrl('STUNS:stun.example.com:5349'), 'STUNS:stun.example.com:5349');
      expect(ChannelConfig.normalizeStunUrl('   '), isEmpty);

      expect(
        ChannelConfig.normalizeTurnUrls('free.expressturn.com:3478, free.expressturn.com:3478?transport=tcp\nturns:turn.example.com:443'),
        [
          'turn:free.expressturn.com:3478',
          'turn:free.expressturn.com:3478?transport=tcp',
          'turns:turn.example.com:443',
        ],
      );

      const bareConfig = ChannelConfig(
        id: '3',
        name: 'ExpressTURN',
        serverUrl: 'wss://broker.emqx.io:8084/mqtt',
        channelId: 'ch3',
        stunServers: ['stun.example.com:3478', ''],
        turnUrl: 'free.expressturn.com:3478, free.expressturn.com:3478?transport=tcp',
        turnUsername: 'demo-user',
        turnCredential: 'demo-pass',
      );
      final ice = bareConfig.toIceServers();
      expect(ice.length, 2);
      expect(ice[0].urls, ['stun:stun.example.com:3478']);
      expect(ice[1].urls, [
        'turn:free.expressturn.com:3478',
        'turn:free.expressturn.com:3478?transport=tcp',
      ]);
      expect(ice[1].username, 'demo-user');
      expect(ice[1].credential, 'demo-pass');
    });
  });

  group('NearbyDevicesState LAN-first merge', () {
    test('merges LAN and signaling devices with same fingerprint keeping LAN IP', () {
      const lanDevice = Device(
        signalingId: null,
        ip: '192.168.1.50',
        version: '2.3',
        port: 53317,
        https: true,
        fingerprint: 'FP-123',
        alias: 'Desktop LAN',
        deviceModel: 'Windows',
        deviceType: DeviceType.desktop,
        download: false,
        channels: [HttpChannel(host: '192.168.1.50', port: 53317, https: true)],
      );

      const sigDevice = Device(
        signalingId: 'sig-uuid-1',
        ip: null,
        version: '2.3',
        port: -1,
        https: false,
        fingerprint: 'FP-123',
        alias: 'Desktop Renamed',
        deviceModel: 'Windows',
        deviceType: DeviceType.desktop,
        download: false,
        channels: [
          SignalingChannel(
            signalingServer: 'wss://rmsend.example.com/v1/ws',
            channelConfigId: 'ch-cfg-1',
            channelName: 'Home',
            isPersonal: true,
          ),
        ],
      );

      final state = NearbyDevicesState(
        runningFavoriteScan: false,
        runningIps: const {},
        devices: const {'FP-123': lanDevice},
        signalingDevices: {
          'FP-123': {sigDevice},
        },
      );

      final merged = state.allDevices['FP-123']!;
      expect(merged.ip, '192.168.1.50');
      expect(merged.https, isTrue);
      expect(merged.signalingId, 'sig-uuid-1');
      expect(merged.channels.whereType<HttpChannel>().length, 1);
      expect(merged.channels.whereType<SignalingChannel>().length, 1);
    });
  });
}
