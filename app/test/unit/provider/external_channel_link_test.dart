import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/persistence/server_profile.dart';
import 'package:localsend_app/provider/control_plane/control_plane_client.dart';
import 'package:localsend_app/provider/control_plane/external_channel_link.dart';
import 'package:localsend_isolates/rust/api/webrtc.dart' as webrtc;
import 'package:test/test.dart';

const _url = 'wss://sync.example.com/rmsend/v1/ws';
const _entry = 'https://sync.example.com';

ChannelConfig _channel({
  String serverUrl = _url,
  String serverToken = '',
  bool serverManaged = true,
}) {
  return ChannelConfig(
    id: 'local-1',
    name: 'Family',
    serverUrl: serverUrl,
    channelId: 'room-a',
    password: 'pw',
    serverToken: serverToken,
    serverManaged: serverManaged,
    revision: 3,
    keyVersion: 1,
  );
}

ServerProfile _owner({String id = 'owner-1', String? serverId = 'srv-1', String serverUrl = _url}) {
  return ServerProfile(
    id: id,
    name: 'My Server',
    serverUrl: serverUrl,
    serverId: serverId,
    deviceId: 'dev-1',
    role: 'owner',
    entryUrl: _entry,
  );
}

ServerProfile _pending({String id = 'pending-1', String? serverId = 'srv-1', String serverUrl = _url}) {
  return ServerProfile(
    id: id,
    name: 'My Server',
    serverUrl: serverUrl,
    serverId: serverId,
    role: 'pending',
    entryUrl: _entry,
  );
}

CapabilityDocument _cap([String serverId = 'srv-1']) => CapabilityDocument(serverId: serverId, apiVersion: 1, claim: 'closed');
webrtc.RsSignalingProbeResult _probeOk() => const webrtc.RsSignalingProbeResult(ok: true, statusCode: 200, latencyMs: 5, message: 'ok');
webrtc.RsSignalingProbeResult _probe403([String message = '服务器已启用访问令牌保护，请填写访问令牌 (403)']) =>
    webrtc.RsSignalingProbeResult(ok: false, statusCode: 403, latencyMs: 5, message: message);
webrtc.RsSignalingProbeResult _probeFail() =>
    const webrtc.RsSignalingProbeResult(ok: false, statusCode: 500, latencyMs: 5, message: '服务器返回异常状态码 (500)');

void main() {
  group('resolveExternalChannelLink', () {
    test('linkedOwner via local owner profile with same normalized serverUrl does not touch the network', () async {
      var capCalls = 0;
      var sigCalls = 0;
      final res = await resolveExternalChannelLink(
        channel: _channel(serverToken: 'tok'),
        profiles: [_owner()],
        probeCapability: (_) async {
          capCalls++;
          return DiscoveryResult.failure(_entry, DiscoveryErrorKind.tcp, 'no network');
        },
        probeSignaling: (_, _) async {
          sigCalls++;
          return _probeOk();
        },
      );
      expect(res.kind, ExternalChannelLinkKind.linkedOwner);
      expect(res.profile?.id, 'owner-1');
      expect(capCalls, 0);
      expect(sigCalls, 0);
    });

    test('linkedOwner by capability serverId even when the stored URL differs', () async {
      final res = await resolveExternalChannelLink(
        channel: _channel(),
        profiles: [_owner(serverUrl: 'wss://old-host.example.com/ws')],
        probeCapability: (_) async => DiscoveryResult.success(_entry, _cap()),
        probeSignaling: (_, _) async => _probeOk(),
      );
      expect(res.kind, ExternalChannelLinkKind.linkedOwner);
      expect(res.profile?.id, 'owner-1');
      expect(res.capability?.serverId, 'srv-1');
    });

    test('controlPlaneCanApply when capability succeeds and no local owner/pending matches', () async {
      final res = await resolveExternalChannelLink(
        channel: _channel(),
        profiles: const [],
        probeCapability: (_) async => DiscoveryResult.success(_entry, _cap()),
        probeSignaling: (_, _) async => _probeOk(),
      );
      expect(res.kind, ExternalChannelLinkKind.controlPlaneCanApply);
      expect(res.capability?.serverId, 'srv-1');
      expect(res.profile, isNull);
    });

    test('revoked owner profile does not count as active owner -> controlPlaneCanApply', () async {
      final revoked = _owner(id: 'revoked-1').copyWith(role: 'revoked');
      final res = await resolveExternalChannelLink(
        channel: _channel(),
        profiles: [revoked],
        probeCapability: (_) async => DiscoveryResult.success(_entry, _cap()),
        probeSignaling: (_, _) async => _probeOk(),
      );
      expect(res.kind, ExternalChannelLinkKind.controlPlaneCanApply);
    });

    test('pendingApproval when a local pending application matches the capability serverId', () async {
      final res = await resolveExternalChannelLink(
        channel: _channel(),
        profiles: [_pending()],
        probeCapability: (_) async => DiscoveryResult.success(_entry, _cap()),
        probeSignaling: (_, _) async => _probeOk(),
      );
      expect(res.kind, ExternalChannelLinkKind.pendingApproval);
      expect(res.profile?.id, 'pending-1');
    });

    test('pendingApproval by normalized URL when capability probe is unavailable', () async {
      final res = await resolveExternalChannelLink(
        channel: _channel(serverToken: 'tkt_should_not_matter'),
        profiles: [_pending(serverId: null)],
        probeCapability: (_) async => DiscoveryResult.failure(_entry, DiscoveryErrorKind.timeout, 'timeout'),
        probeSignaling: (_, _) async => _probeOk(),
      );
      expect(res.kind, ExternalChannelLinkKind.pendingApproval);
    });

    test('legacyCanSave probes signaling with the channel token and succeeds without any input', () async {
      String? probedToken;
      final res = await resolveExternalChannelLink(
        channel: _channel(serverToken: 'legacy-tok'),
        profiles: const [],
        probeCapability: (_) async => DiscoveryResult.legacy(_entry),
        probeSignaling: (uri, token) async {
          probedToken = token;
          return _probeOk();
        },
      );
      expect(res.kind, ExternalChannelLinkKind.legacyCanSave);
      expect(probedToken, 'legacy-tok');
    });

    test('legacyCanSave when capability probe fails but the WS probe succeeds', () async {
      final res = await resolveExternalChannelLink(
        channel: _channel(serverToken: 'legacy-tok'),
        profiles: const [],
        probeCapability: (_) async => DiscoveryResult.failure(_entry, DiscoveryErrorKind.tcp, 'unreachable well-known'),
        probeSignaling: (_, _) async => _probeOk(),
      );
      expect(res.kind, ExternalChannelLinkKind.legacyCanSave);
    });

    test('legacyNeedsToken with empty token gets 403 and is not marked tokenRejected', () async {
      final res = await resolveExternalChannelLink(
        channel: _channel(),
        profiles: const [],
        probeCapability: (_) async => DiscoveryResult.legacy(_entry),
        probeSignaling: (_, token) async {
          expect(token, isNull);
          return _probe403();
        },
      );
      expect(res.kind, ExternalChannelLinkKind.legacyNeedsToken);
      expect(res.tokenRejected, isFalse);
      expect(res.message, contains('访问令牌'));
    });

    test('legacyNeedsToken with a rejected token from the link is marked tokenRejected', () async {
      final res = await resolveExternalChannelLink(
        channel: _channel(serverToken: 'stale-tok'),
        profiles: const [],
        probeCapability: (_) async => DiscoveryResult.legacy(_entry),
        probeSignaling: (_, token) async {
          expect(token, 'stale-tok');
          return _probe403('服务器访问令牌错误 (403)');
        },
      );
      expect(res.kind, ExternalChannelLinkKind.legacyNeedsToken);
      expect(res.tokenRejected, isTrue);
    });

    test('guestTicket never sends tkt_ as a server access token', () async {
      var sigCalls = 0;
      final res = await resolveExternalChannelLink(
        channel: _channel(serverToken: 'tkt_guest_ticket'),
        profiles: const [],
        probeCapability: (_) async => DiscoveryResult.legacy(_entry),
        probeSignaling: (_, _) async {
          sigCalls++;
          return _probeOk();
        },
      );
      expect(res.kind, ExternalChannelLinkKind.guestTicket);
      expect(sigCalls, 0);
    });

    test('guestTicket also applies when capability probe fails', () async {
      final res = await resolveExternalChannelLink(
        channel: _channel(serverToken: 'tkt_guest_ticket'),
        profiles: const [],
        probeCapability: (_) async => DiscoveryResult.failure(_entry, DiscoveryErrorKind.timeout, 'timeout'),
        probeSignaling: (_, _) async => _probeOk(),
      );
      expect(res.kind, ExternalChannelLinkKind.guestTicket);
    });

    test('a tkt_ channel on a control-plane server is controlPlaneCanApply, not guestTicket', () async {
      final res = await resolveExternalChannelLink(
        channel: _channel(serverToken: 'tkt_guest_ticket'),
        profiles: const [],
        probeCapability: (_) async => DiscoveryResult.success(_entry, _cap()),
        probeSignaling: (_, _) async => _probeOk(),
      );
      expect(res.kind, ExternalChannelLinkKind.controlPlaneCanApply);
    });

    test('probeFailed when capability probe fails and the WS probe fails with a non-auth error', () async {
      final res = await resolveExternalChannelLink(
        channel: _channel(serverToken: 'legacy-tok'),
        profiles: const [],
        probeCapability: (_) async => DiscoveryResult.failure(_entry, DiscoveryErrorKind.tcp, 'connection refused'),
        probeSignaling: (_, _) async => _probeFail(),
      );
      expect(res.kind, ExternalChannelLinkKind.probeFailed);
      expect(res.message, 'connection refused');
    });

    test('probeFailed for legacy server when WS probe fails without 403', () async {
      final res = await resolveExternalChannelLink(
        channel: _channel(serverToken: 'legacy-tok'),
        profiles: const [],
        probeCapability: (_) async => DiscoveryResult.legacy(_entry),
        probeSignaling: (_, _) async => _probeFail(),
      );
      expect(res.kind, ExternalChannelLinkKind.probeFailed);
    });

    test('throwing probes are contained and produce probeFailed', () async {
      final res = await resolveExternalChannelLink(
        channel: _channel(serverToken: 'legacy-tok'),
        profiles: const [],
        probeCapability: (_) async => throw StateError('boom'),
        probeSignaling: (_, _) async => throw StateError('boom again'),
      );
      expect(res.kind, ExternalChannelLinkKind.probeFailed);
    });
  });

  group('ExternalChannelLinkCache', () {
    test('stores for ttl and expires afterwards', () {
      var now = DateTime(2026, 1, 1);
      final cache = ExternalChannelLinkCache(ttl: const Duration(minutes: 5), clock: () => now);
      const keyKind = ExternalChannelLinkKind.legacyCanSave;
      final link = const ExternalChannelLink(kind: keyKind);
      final channel = _channel();
      cache.store(channel, const [], link);
      expect(cache.lookup(channel, const [])?.kind, keyKind);
      now = now.add(const Duration(minutes: 4));
      expect(cache.lookup(channel, const [])?.kind, keyKind);
      now = now.add(const Duration(minutes: 2));
      expect(cache.lookup(channel, const []), isNull);
    });

    test('profile role changes invalidate the lookup key (pending -> owner)', () {
      final cache = ExternalChannelLinkCache();
      final channel = _channel();
      final pending = _pending();
      cache.store(channel, [pending], const ExternalChannelLink(kind: ExternalChannelLinkKind.pendingApproval));
      expect(cache.lookup(channel, [pending])?.kind, ExternalChannelLinkKind.pendingApproval);
      final owner = _owner(id: 'pending-1');
      expect(cache.lookup(channel, [owner]), isNull);
    });
  });
}
