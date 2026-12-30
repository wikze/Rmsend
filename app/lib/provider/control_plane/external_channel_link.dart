import 'package:collection/collection.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/persistence/server_profile.dart';
import 'package:localsend_app/provider/control_plane/control_plane_client.dart';
import 'package:localsend_isolates/rust/api/webrtc.dart' as webrtc;

/// Classification of an imported channel link (`serverProfileId == null`).
///
/// The kind only describes what the user can do next. It never grants owner
/// rights: becoming an owner always requires `registerDevice` / an existing
/// owner approval through the existing control-plane onboarding flow.
enum ExternalChannelLinkKind {
  linkedOwner,
  controlPlaneCanApply,
  pendingApproval,
  legacyCanSave,
  legacyNeedsToken,
  guestTicket,
  probeFailed,
}

typedef ExternalCapabilityProbe = Future<DiscoveryResult> Function(String entryUrl);
typedef ExternalSignalingProbe = Future<webrtc.RsSignalingProbeResult> Function(String uri, String? token);

/// Result of resolving what an external channel link is allowed to do.
class ExternalChannelLink {
  final ExternalChannelLinkKind kind;

  /// Matching local server profile (owner / pending application) when present.
  final ServerProfile? profile;

  /// Capability document when the server is a control-plane server.
  final CapabilityDocument? capability;

  /// Failure / status message to show to the user (never contains tokens).
  final String? message;

  /// True when the channel's own (non-ticket) token was rejected with 403.
  final bool tokenRejected;

  const ExternalChannelLink({
    required this.kind,
    this.profile,
    this.capability,
    this.message,
    this.tokenRejected = false,
  });

  bool get isControlPlane => capability != null;
}

/// Resolves the state of an external channel link.
///
/// Order (first hit wins):
/// 1. linkedOwner            local owner profile by URL, or by capability serverId
/// 2. pendingApproval        local pending application for this server
/// 3. controlPlaneCanApply   control-plane server without an owner/pending profile
/// 4. legacyCanSave          legacy server (or unknown server reachable by WS probe)
/// 5. legacyNeedsToken       legacy server requiring/refusing the access token
/// 6. guestTicket            `tkt_` single-channel guest ticket (non control-plane)
/// 7. probeFailed            could not tell what the server is
///
/// Never sends a `tkt_` ticket as a server access token and never modifies data.
Future<ExternalChannelLink> resolveExternalChannelLink({
  required ChannelConfig channel,
  required List<ServerProfile> profiles,
  required ExternalCapabilityProbe probeCapability,
  required ExternalSignalingProbe probeSignaling,
}) async {
  final token = channel.serverToken.trim();
  final isGuestTicket = token.startsWith('tkt_');
  final normUrl = ChannelConfig.normalizeServerUrl(channel.serverUrl);
  final entryUrl = ServerProfile.entryUrlFromWs(channel.serverUrl);

  // 1. A local owner profile on the same normalized server URL is proof enough;
  //    no need to touch the network.
  final ownerByUrl = profiles.firstWhereOrNull(
    (p) => p.isControlPlaneOwner && ChannelConfig.normalizeServerUrl(p.serverUrl) == normUrl,
  );
  if (ownerByUrl != null) {
    return ExternalChannelLink(kind: ExternalChannelLinkKind.linkedOwner, profile: ownerByUrl);
  }

  DiscoveryResult capabilityResult;
  try {
    capabilityResult = await probeCapability(entryUrl);
  } catch (e) {
    capabilityResult = DiscoveryResult.failure(entryUrl, DiscoveryErrorKind.tcp, '探测服务器失败：$e');
  }

  final capability = (capabilityResult.ok && !capabilityResult.isLegacyServer) ? capabilityResult.document : null;
  if (capability != null) {
    final ownerByServerId = profiles.firstWhereOrNull(
      (p) => p.isControlPlaneOwner && p.serverId != null && p.serverId == capability.serverId,
    );
    if (ownerByServerId != null) {
      return ExternalChannelLink(
        kind: ExternalChannelLinkKind.linkedOwner,
        profile: ownerByServerId,
        capability: capability,
      );
    }
    final pending = profiles.firstWhereOrNull((p) => p.role == 'pending' && p.serverId == capability.serverId);
    if (pending != null) {
      return ExternalChannelLink(
        kind: ExternalChannelLinkKind.pendingApproval,
        profile: pending,
        capability: capability,
      );
    }
    // Revoked / other stale profiles do not count as an active owner: the user
    // may apply again through the normal device registration flow.
    return ExternalChannelLink(kind: ExternalChannelLinkKind.controlPlaneCanApply, capability: capability);
  }

  // The capability probe failed or answered as a legacy server.
  final pendingByUrl = profiles.firstWhereOrNull(
    (p) => p.role == 'pending' && ChannelConfig.normalizeServerUrl(p.serverUrl) == normUrl,
  );
  if (pendingByUrl != null) {
    return ExternalChannelLink(kind: ExternalChannelLinkKind.pendingApproval, profile: pendingByUrl);
  }

  if (isGuestTicket) {
    return ExternalChannelLink(
      kind: ExternalChannelLinkKind.guestTicket,
      message: capabilityResult.ok ? null : capabilityResult.message,
    );
  }

  // Legacy (or unknown) server: the WS read/write probe decides whether the
  // link's own token is already sufficient.
  webrtc.RsSignalingProbeResult signaling;
  try {
    signaling = await probeSignaling(channel.serverUrl, token.isEmpty ? null : token);
  } catch (e) {
    signaling = webrtc.RsSignalingProbeResult(ok: false, latencyMs: 0, message: '探测频道服务失败：$e');
  }
  if (signaling.ok) {
    return const ExternalChannelLink(kind: ExternalChannelLinkKind.legacyCanSave);
  }
  if (_probeRequiresAccessToken(signaling)) {
    return ExternalChannelLink(
      kind: ExternalChannelLinkKind.legacyNeedsToken,
      message: signaling.message,
      tokenRejected: token.isNotEmpty,
    );
  }
  final message = capabilityResult.ok ? signaling.message : capabilityResult.message;
  return ExternalChannelLink(
    kind: ExternalChannelLinkKind.probeFailed,
    message: message.isEmpty ? '无法判断服务器类型，请检查网络后重试' : message,
  );
}

bool _probeRequiresAccessToken(webrtc.RsSignalingProbeResult res) {
  if (res.statusCode == 403) return true;
  const needles = ['访问令牌', 'SERVER_ACCESS_TOKEN', 'UNAUTHORIZED'];
  return needles.any(res.message.contains);
}

/// In-memory (never persisted) cache for external channel link resolutions.
///
/// The key includes the normalized server URL, the channel token and a digest of
/// local owner/pending profiles so that role changes (e.g. approval) never read a
/// stale result within the TTL.
class ExternalChannelLinkCache {
  ExternalChannelLinkCache({
    this.ttl = const Duration(minutes: 5),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final Duration ttl;
  final DateTime Function() _clock;
  final Map<String, ExternalChannelLinkCacheEntry> _entries = {};

  String _key(ChannelConfig channel, List<ServerProfile> profiles) {
    final profileSignature = profiles
        .where((p) => p.isControlPlaneOwner || p.role == 'pending')
        .map((p) => '${p.id}|${p.role}|${p.serverId ?? ''}')
        .join(',');
    return '${ChannelConfig.normalizeServerUrl(channel.serverUrl)}|${channel.serverToken.trim()}|$profileSignature';
  }

  ExternalChannelLink? lookup(ChannelConfig channel, List<ServerProfile> profiles) {
    final key = _key(channel, profiles);
    final entry = _entries[key];
    if (entry == null) return null;
    if (_clock().difference(entry.storedAt) > ttl) {
      _entries.remove(key);
      return null;
    }
    return entry.link;
  }

  void store(ChannelConfig channel, List<ServerProfile> profiles, ExternalChannelLink link) {
    _entries[_key(channel, profiles)] = ExternalChannelLinkCacheEntry(link: link, storedAt: _clock());
  }

  int get length => _entries.length;

  void clear() => _entries.clear();
}

class ExternalChannelLinkCacheEntry {
  final ExternalChannelLink link;
  final DateTime storedAt;

  const ExternalChannelLinkCacheEntry({required this.link, required this.storedAt});
}

final externalChannelLinkCache = ExternalChannelLinkCache();

/// Cached variant of [resolveExternalChannelLink] used by the UI.
Future<ExternalChannelLink> resolveExternalChannelLinkCached({
  required ChannelConfig channel,
  required List<ServerProfile> profiles,
  required ExternalCapabilityProbe probeCapability,
  required ExternalSignalingProbe probeSignaling,
  bool forceRefresh = false,
}) async {
  if (!forceRefresh) {
    final hit = externalChannelLinkCache.lookup(channel, profiles);
    if (hit != null) return hit;
  }
  final link = await resolveExternalChannelLink(
    channel: channel,
    profiles: profiles,
    probeCapability: probeCapability,
    probeSignaling: probeSignaling,
  );
  externalChannelLinkCache.store(channel, profiles, link);
  return link;
}
