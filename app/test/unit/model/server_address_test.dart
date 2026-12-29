import 'dart:convert';

import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/persistence/server_address.dart';
import 'package:localsend_app/model/persistence/server_profile.dart';
import 'package:test/test.dart';

void main() {
  group('cleanServerAddressInput', () {
    test('trims whitespace, strips angle brackets/quotes and normalizes fullwidth chars', () {
      expect(cleanServerAddressInput('  203.0.113.42  '), '203.0.113.42');
      expect(cleanServerAddressInput('<https://example.com:3443>'), 'https://example.com:3443');
      expect(cleanServerAddressInput('"wss://example.com"'), 'wss://example.com');
      expect(cleanServerAddressInput('https：／／example．com：3443'), 'https://example.com:3443');
      expect(cleanServerAddressInput('  example . com '), 'example.com');
    });
  });

  group('parseServerAddress bare hosts and host:port', () {
    test('bare IPv4 generates 3443 and default-443 probe URLs', () {
      final r = parseServerAddress('203.0.113.42');
      expect(r.kind, ServerAddressKind.bareHost);
      expect(r.isValid, isTrue);
      expect(r.probeUrls, ['https://203.0.113.42:3443', 'https://203.0.113.42']);
      expect(r.derivedWsUrl, 'wss://203.0.113.42:3443/rmsend/v1/ws');
      expect(r.displayEntry, 'https://203.0.113.42:3443');
    });

    test('bare IPv4 respects custom defaultProbePorts', () {
      final r = parseServerAddress('203.0.113.42', defaultProbePorts: [443]);
      expect(r.probeUrls, ['https://203.0.113.42']);
      expect(r.derivedWsUrl, 'wss://203.0.113.42/rmsend/v1/ws');
    });

    test('bare domain generates both probes and derived wss url', () {
      final r = parseServerAddress('rmsend.example.com');
      expect(r.kind, ServerAddressKind.bareHost);
      expect(r.probeUrls, ['https://rmsend.example.com:3443', 'https://rmsend.example.com']);
      expect(r.derivedWsUrl, 'wss://rmsend.example.com:3443/rmsend/v1/ws');
    });

    test('host:port yields single https probe and matching wss url', () {
      final r = parseServerAddress('example.com:8443');
      expect(r.kind, ServerAddressKind.hostWithPort);
      expect(r.probeUrls, ['https://example.com:8443']);
      expect(r.derivedWsUrl, 'wss://example.com:8443/rmsend/v1/ws');
    });

    test('invalid ports and malformed domains return invalid', () {
      expect(parseServerAddress('example.com:0').kind, ServerAddressKind.invalid);
      expect(parseServerAddress('example.com:65536').kind, ServerAddressKind.invalid);
      expect(parseServerAddress('example.com:abc').kind, ServerAddressKind.invalid);
      expect(parseServerAddress('.example.com').kind, ServerAddressKind.invalid);
      expect(parseServerAddress('example.com.').kind, ServerAddressKind.invalid);
      expect(parseServerAddress('a..b.com').kind, ServerAddressKind.invalid);
      expect(parseServerAddress('').kind, ServerAddressKind.invalid);
      expect(parseServerAddress('   ').kind, ServerAddressKind.invalid);
    });

    test('fullwidth and angle-bracket wrapped input is cleaned before parsing', () {
      final r = parseServerAddress('  <https：／／example．com：8443／>  ');
      expect(r.kind, ServerAddressKind.explicitHttps);
      expect(r.probeUrls, ['https://example.com:8443']);
      expect(r.derivedWsUrl, 'wss://example.com:8443/rmsend/v1/ws');
    });
  });

  group('parseServerAddress explicit https/wss and IPv6', () {
    test('wss:// root and known ws path normalize to https entry and wss derived url', () {
      final root = parseServerAddress('wss://example.com:8443');
      expect(root.kind, ServerAddressKind.explicitHttps);
      expect(root.probeUrls, ['https://example.com:8443']);
      expect(root.derivedWsUrl, 'wss://example.com:8443/rmsend/v1/ws');

      final wsPath = parseServerAddress('wss://example.com/rmsend/v1/ws');
      expect(wsPath.probeUrls, ['https://example.com']);
      expect(wsPath.derivedWsUrl, 'wss://example.com/rmsend/v1/ws');

      final v1Path = parseServerAddress('wss://example.com/v1/ws');
      expect(v1Path.probeUrls, ['https://example.com']);
      expect(v1Path.derivedWsUrl, 'wss://example.com/v1/ws');
    });

    test('explicit https:// keeps custom path on entry and derives ws path', () {
      final r = parseServerAddress('https://example.com:9443/base/');
      expect(r.kind, ServerAddressKind.explicitHttps);
      expect(r.probeUrls, ['https://example.com:9443/base']);
      expect(r.derivedWsUrl, 'wss://example.com:9443/base/rmsend/v1/ws');
    });

    test('wss:// with non-standard ws path keeps path in both entry and ws', () {
      final r = parseServerAddress('wss://example.com/custom/ws');
      expect(r.derivedWsUrl, 'wss://example.com/custom/ws');
      expect(r.probeUrls, ['https://example.com/custom/ws']);
    });

    test('explicit https:// without host is invalid', () {
      expect(parseServerAddress('https://').kind, ServerAddressKind.invalid);
      expect(parseServerAddress('wss:///rmsend/v1/ws').kind, ServerAddressKind.invalid);
    });

    test('computeDerivedWsUrl handles root, /ws suffix and custom subpaths consistently', () {
      expect(ServerAddressParseResult.computeDerivedWsUrl('https://h:3443'), 'wss://h:3443/rmsend/v1/ws');
      expect(ServerAddressParseResult.computeDerivedWsUrl('https://h/base'), 'wss://h/base/rmsend/v1/ws');
      expect(ServerAddressParseResult.computeDerivedWsUrl('wss://h/base'), 'wss://h/base/rmsend/v1/ws');
      expect(ServerAddressParseResult.computeDerivedWsUrl('https://h/custom/ws'), 'wss://h/custom/ws');
      expect(ServerAddressParseResult.computeDerivedWsUrl(null), isNull);
    });

    test('IPv6 forms: [::1], [::1]:3443 and bare 2001:db8::1', () {
      final b1 = parseServerAddress('[::1]');
      expect(b1.kind, ServerAddressKind.bareHost);
      expect(b1.probeUrls, ['https://[::1]:3443', 'https://[::1]']);
      expect(b1.derivedWsUrl, 'wss://[::1]:3443/rmsend/v1/ws');

      final hp = parseServerAddress('[::1]:3443');
      expect(hp.kind, ServerAddressKind.hostWithPort);
      expect(hp.probeUrls, ['https://[::1]:3443']);
      expect(hp.derivedWsUrl, 'wss://[::1]:3443/rmsend/v1/ws');

      final bare = parseServerAddress('2001:db8::1');
      expect(bare.kind, ServerAddressKind.bareHost);
      expect(bare.probeUrls, ['https://[2001:db8::1]:3443', 'https://[2001:db8::1]']);
      expect(bare.derivedWsUrl, 'wss://[2001:db8::1]:3443/rmsend/v1/ws');

      expect(parseServerAddress('[not-ipv6]').kind, ServerAddressKind.invalid);
    });
  });

  group('parseServerAddress plaintext policy and share links', () {
    test('ws:// and http:// are rejected by default', () {
      for (final raw in ['ws://example.com:8080', 'http://example.com', 'HTTP://203.0.113.42']) {
        final r = parseServerAddress(raw);
        expect(r.kind, ServerAddressKind.rejectedPlaintext, reason: raw);
        expect(r.isValid, isFalse);
        expect(r.isPlaintextRejected, isTrue);
        expect(r.errorMessage, contains('仅支持加密连接'));
      }
    });

    test('allowPlaintextForLoopback allows only loopback/private hosts', () {
      final ok = parseServerAddress('http://127.0.0.1:3000', allowPlaintextForLoopback: true);
      expect(ok.isValid, isTrue);
      expect(ok.kind, ServerAddressKind.explicitHttps);
      expect(ok.probeUrls, ['http://127.0.0.1:3000']);
      expect(ok.derivedWsUrl, 'ws://127.0.0.1:3000/rmsend/v1/ws');

      final priv = parseServerAddress('ws://192.168.1.10:8080', allowPlaintextForLoopback: true);
      expect(priv.isValid, isTrue);

      final pub = parseServerAddress('http://203.0.113.42:3000', allowPlaintextForLoopback: true);
      expect(pub.kind, ServerAddressKind.rejectedPlaintext);
      expect(pub.isValid, isFalse);
    });

    test('rmsend://server?d=... with claimCode parses PlainServerUri and normalizes https to wss', () {
      final link = buildServerImportUriWithClaimCode(
        serverUrl: 'https://example.com:3443',
        name: 'My Server',
        claimCode: 'CLAIM-99',
      );
      final r = parseServerAddress(link);
      expect(r.kind, ServerAddressKind.serverPlainUri);
      expect(r.isExistingShareLink, isTrue);
      expect(r.plainServer, isNotNull);
      expect(r.plainServer!.claimCode, 'CLAIM-99');
      expect(r.plainServer!.profile.name, 'My Server');
      expect(r.plainServer!.profile.serverUrl, 'wss://example.com:3443/rmsend/v1/ws');
      expect(r.plainServer!.profile.entryUrl, 'https://example.com:3443');
      expect(r.derivedWsUrl, 'wss://example.com:3443/rmsend/v1/ws');
    });

    test('ServerProfile.fromJson normalizes https serverUrl and preserves https entryUrl', () {
      final p = ServerProfile.fromJson({
        'id': 'p1',
        'name': 'S',
        'serverUrl': 'https://example.com:3443/',
        'serverToken': 'tok',
      });
      expect(p.serverUrl, 'wss://example.com:3443/rmsend/v1/ws');
      expect(p.entryUrl, 'https://example.com:3443');

      expect(ServerProfile.wsUrlFromEntry('https://example.com:3443'), 'wss://example.com:3443/rmsend/v1/ws');
      expect(ServerProfile.entryUrlFromWs('wss://example.com:3443/rmsend/v1/ws'), 'https://example.com:3443');
    });

    test('rmsend://server?e=... returns encryptedServerPayload without calling rust crypto', () {
      final r = parseServerAddress('rmsend://server?e=encryptedPayload123');
      expect(r.kind, ServerAddressKind.serverEncryptedUri);
      expect(r.encryptedServerPayload, 'encryptedPayload123');
      expect(r.isExistingShareLink, isTrue);
    });

    test('rmsend://channel?d=... from ChannelConfig.toShareUri parses as channelShareUri', () {
      const ch = ChannelConfig(
        id: 'c1',
        name: 'Share Ch',
        serverUrl: 'wss://example.com/rmsend/v1/ws',
        channelId: 'room-1',
        password: 'pw',
        serverToken: 'stok',
        revision: 4,
        keyVersion: 2,
        serverManaged: true,
      );
      final uri = ch.toShareUri(includePersonalFlag: false);
      final r = parseServerAddress(uri);
      expect(r.kind, ServerAddressKind.channelShareUri);
      expect(r.channelShare, isNotNull);
      expect(r.channelShare!.name, 'Share Ch');
      expect(r.channelShare!.channelId, 'room-1');
      expect(r.channelShare!.password, 'pw');
      expect(r.channelShare!.revision, 4);
      expect(r.channelShare!.keyVersion, 2);
      expect(r.channelShare!.serverManaged, isTrue);
    });

    test('malformed rmsend:// links return invalid', () {
      for (final bad in [
        'rmsend://server',
        'rmsend://server?d=',
        'rmsend://server?d=%25invalidbase64',
        'rmsend://channel?d=',
        'rmsend://channel?d=AAAA',
        'rmsend://other?d=abc',
      ]) {
        final r = parseServerAddress(bad);
        expect(r.kind, ServerAddressKind.invalid, reason: bad);
        expect(r.isValid, isFalse);
      }
    });
  });

  group('Model new-field JSON compatibility', () {
    test('ServerProfile defaults and copyWithNullable clearing', () {
      final oldJson = {
        'id': 'sp1',
        'name': 'Legacy',
        'serverUrl': 'wss://example.com/rmsend/v1/ws',
      };
      final p = ServerProfile.fromJson(oldJson);
      expect(p.serverId, isNull);
      expect(p.deviceId, isNull);
      expect(p.role, isNull);
      expect(p.configRevision, 0);
      expect(p.entryUrl, isNull);
      expect(p.isControlPlaneManaged, isFalse);

      final full = p.copyWith(serverId: 'srv-9', deviceId: 'dev-1', role: 'owner', configRevision: 7, entryUrl: 'https://example.com');
      expect(full.isControlPlaneOwner, isTrue);
      final json = full.toJson();
      expect(json['configRevision'], 7);
      final back = ServerProfile.fromJson(json);
      expect(back.serverId, 'srv-9');
      expect(back.deviceId, 'dev-1');
      expect(back.role, 'owner');
      expect(back.configRevision, 7);
      expect(back.entryUrl, 'https://example.com');

      final cleared = full.copyWithNullable(clearServerId: true, clearDeviceId: true, clearRole: true, clearEntryUrl: true);
      expect(cleared.serverId, isNull);
      expect(cleared.deviceId, isNull);
      expect(cleared.role, isNull);
      expect(cleared.entryUrl, isNull);
      expect(cleared.configRevision, 7);
    });

    test('ChannelConfig toJson/fromJson round-trip and legacy defaults', () {
      final legacyMap = <String, dynamic>{
        'id': 'ch-local',
        'name': 'Legacy Ch',
        'serverUrl': 'wss://example.com/rmsend/v1/ws',
        'channelId': 'room',
      };
      final legacy = ChannelConfigMapper.fromJson(legacyMap);
      expect(legacy.serverProfileId, isNull);
      expect(legacy.revision, 0);
      expect(legacy.keyVersion, 0);
      expect(legacy.serverManaged, isFalse);

      const managed = ChannelConfig(
        id: 'ch-2',
        name: 'Managed',
        serverUrl: 'wss://example.com/rmsend/v1/ws',
        channelId: 'room2',
        serverProfileId: 'sp1',
        revision: 12,
        keyVersion: 3,
        serverManaged: true,
      );
      final encoded = managed.toJson();
      expect(encoded['revision'], 12);
      expect(encoded['keyVersion'], 3);
      expect(encoded['serverManaged'], isTrue);
      final decoded = ChannelConfigMapper.fromJson(encoded);
      expect(decoded.revision, 12);
      expect(decoded.keyVersion, 3);
      expect(decoded.serverManaged, isTrue);
      expect(decoded.serverProfileId, 'sp1');

      // base64 payload sanity check for buildServerImportUriWithClaimCode
      final link = buildServerImportUriWithClaimCode(serverUrl: 'https://h', name: 'n', claimCode: 'c');
      final b64 = Uri.parse(link).queryParameters['d']!;
      final map = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(b64)))) as Map<String, dynamic>;
      expect(map['claimCode'], 'c');
    });
  });
}
