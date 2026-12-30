import 'package:localsend_app/model/persistence/channel_config.dart';

import 'package:localsend_app/provider/control_plane/control_plane_client.dart';

/// Deterministic local ID for a server-managed channel so reconnects never duplicate rows.
String managedChannelLocalId(String profileId, String channelId) => 'srv_${profileId}_$channelId';

/// Builds or updates a local [ChannelConfig] from a server [RemoteChannel],
/// preserving purely local preferences (`enabled`, `isPersonal`, custom ICE overrides).
ChannelConfig applyRemoteChannelToLocal({
  required ChannelConfig? existing,
  required RemoteChannel remote,
  required String profileId,
  required String serverUrl,
  required String serverToken,
}) {
  final name = remote.name.trim().isNotEmpty ? remote.name.trim() : remote.channelId;
  final base =
      existing ??
      ChannelConfig(
        id: managedChannelLocalId(profileId, remote.channelId),
        name: name,
        serverUrl: serverUrl,
        channelId: remote.channelId,
      );
  final nameChanged = base.name.trim() != name;
  var nameUpdatedAt = base.nameUpdatedAt;
  if (nameChanged) {
    final now = DateTime.now().millisecondsSinceEpoch;
    nameUpdatedAt = now > nameUpdatedAt ? now : nameUpdatedAt + 1;
  }
  return ChannelConfig(
    id: base.id,
    name: name,
    serverUrl: serverUrl,
    channelId: remote.channelId,
    password: remote.password,
    serverToken: serverToken,
    isPersonal: base.isPersonal,
    enabled: base.enabled,
    stunServers: base.stunServers,
    turnUrl: base.turnUrl,
    turnUsername: base.turnUsername,
    turnCredential: base.turnCredential,
    serverProfileId: profileId,
    revision: remote.revision,
    keyVersion: remote.keyVersion,
    serverManaged: true,
    transport: 'ws',
    nameUpdatedAt: nameUpdatedAt,
  );
}

/// Reconciles the full server snapshot with local channels.
///
/// - Only channels owned by this server (`serverManaged == true` and `serverProfileId == profileId`)
///   are reconciled against the registry; local-only legacy channels and friend-shared channels
///   are left untouched.
/// - Tombstones and missing managed channels are removed and never resurrected.
class SnapshotMergeResult {
  final List<ChannelConfig> channels;
  final Set<String> deletedChannelIds;

  const SnapshotMergeResult({
    required this.channels,
    required this.deletedChannelIds,
  });
}

SnapshotMergeResult mergeFullSnapshot({
  required String profileId,
  required String serverUrl,
  required String serverToken,
  required List<ChannelConfig> localChannels,
  required List<RemoteChannel> remoteChannels,
  required List<String> tombstoneChannelIds,
  Set<String> previouslyDeletedIds = const {},
}) {
  final deleted = <String>{...previouslyDeletedIds, ...tombstoneChannelIds};
  final remoteActive = <String, RemoteChannel>{};
  for (final r in remoteChannels) {
    if (r.isDeleted) {
      deleted.add(r.channelId);
    } else {
      remoteActive[r.channelId] = r;
    }
  }

  final normServerUrl = ChannelConfig.normalizeServerUrl(serverUrl);
  final managedLocalByChannelId = <String, ChannelConfig>{};
  final importedManagedByChannelId = <String, ChannelConfig>{};
  final legacyByChannelId = <String, ChannelConfig>{};
  final others = <ChannelConfig>[];
  for (final ch in localChannels) {
    if (ch.serverManaged && ch.serverProfileId == profileId) {
      // Collapse accidental duplicates by preferring deterministic local id, otherwise first seen.
      if (!managedLocalByChannelId.containsKey(ch.channelId)) {
        managedLocalByChannelId[ch.channelId] = ch;
      }
    } else if (isImportedServerManagedChannel(ch, normServerUrl)) {
      // Channel imported from a control-plane share link: serverManaged is already
      // true, but no local ServerProfile is linked yet. Adopt it in place by
      // channelId (keeping ChannelConfig.id / chat history) instead of letting it
      // fall into `others` and adding a duplicate managed row.
      if (!importedManagedByChannelId.containsKey(ch.channelId)) {
        importedManagedByChannelId[ch.channelId] = ch;
      }
    } else if (!ch.serverManaged &&
        ch.transport == 'ws' &&
        !ch.serverToken.startsWith('tkt_') &&
        (ch.serverProfileId == profileId || ChannelConfig.normalizeServerUrl(ch.serverUrl) == normServerUrl)) {
      // Legacy local channel on this server: adopt it (preserves ChannelConfig.id and chat history).
      legacyByChannelId[ch.channelId] = ch;
    } else {
      others.add(ch);
    }
  }

  // Legacy channels that were NOT matched by the server registry must NEVER disappear.
  final matchedLegacyIds = <String>{};
  for (final cid in remoteActive.keys) {
    final l = legacyByChannelId[cid];
    if (l != null) matchedLegacyIds.add(l.id);
  }
  for (final legacy in legacyByChannelId.values) {
    if (!matchedLegacyIds.contains(legacy.id)) {
      others.add(legacy);
    }
  }

  // Imported server-managed channels that the registry did not list are local data:
  // never drop them silently. They simply stay unattached until a matching remote
  // channel shows up again.
  final matchedImportedIds = <String>{};
  for (final cid in remoteActive.keys) {
    final imported = importedManagedByChannelId[cid];
    if (imported != null) matchedImportedIds.add(imported.id);
  }
  for (final imported in importedManagedByChannelId.values) {
    if (!matchedImportedIds.contains(imported.id)) {
      others.add(imported);
    }
  }

  final resultManaged = <ChannelConfig>[];
  for (final entry in remoteActive.entries) {
    final cid = entry.key;
    if (deleted.contains(cid)) continue;
    final existing = managedLocalByChannelId[cid] ?? importedManagedByChannelId[cid] ?? legacyByChannelId[cid];
    resultManaged.add(
      applyRemoteChannelToLocal(
        existing: existing,
        remote: entry.value,
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
      ),
    );
  }

  return SnapshotMergeResult(
    channels: [...others, ...resultManaged],
    deletedChannelIds: deleted,
  );
}

/// Applies incremental events from [SyncResponse.events] onto the current local list.
SnapshotMergeResult mergeIncrementalEvents({
  required String profileId,
  required String serverUrl,
  required String serverToken,
  required List<ChannelConfig> localChannels,
  required List<SyncEvent> events,
  Set<String> previouslyDeletedIds = const {},
}) {
  final deleted = <String>{...previouslyDeletedIds};
  final normServerUrl = ChannelConfig.normalizeServerUrl(serverUrl);
  final list = [...localChannels];

  for (final event in events) {
    final cid = event.channelId ?? (event.payload['channelId'] as String?);
    switch (event.op) {
      case 'channel.created':
      case 'channel.updated':
        if (cid == null || cid.isEmpty) break;
        final deletedAt = (event.payload['deletedAt'] as num?)?.toInt();
        if (deletedAt != null) {
          deleted.add(cid);
          list.removeWhere(
            (c) => c.serverManaged && c.serverProfileId == profileId && c.channelId == cid,
          );
          break;
        }
        // If deleted in a later event within same batch, still apply in order and let later delete remove it.
        deleted.remove(cid);
        var idx = list.indexWhere(
          (c) => c.serverManaged && c.serverProfileId == profileId && c.channelId == cid,
        );
        if (idx < 0) {
          // Adopt an imported control-plane channel (serverManaged with no local
          // profile yet) in place, keeping its local id for chat history.
          idx = list.indexWhere(
            (c) => c.channelId == cid && isImportedServerManagedChannel(c, normServerUrl),
          );
        }
        if (idx < 0) {
          // Adopt matching legacy channel from this server in place (keep local id for chat history).
          idx = list.indexWhere(
            (c) =>
                !c.serverManaged &&
                c.transport == 'ws' &&
                !c.serverToken.startsWith('tkt_') &&
                c.channelId == cid &&
                (c.serverProfileId == profileId || ChannelConfig.normalizeServerUrl(c.serverUrl) == normServerUrl),
          );
        }
        // If payload lacks plaintext password (e.g. rename-only event from older server), keep local password
        // (works for both already-managed and on-the-fly adopted legacy channels).
        final password = event.payload['password'] as String?;
        final effectivePassword = (password != null && password.isNotEmpty) ? password : (idx >= 0 ? list[idx].password : '');
        final remote = RemoteChannel(
          channelId: cid,
          name: (event.payload['name'] as String?) ?? cid,
          password: effectivePassword,
          keyVersion: (event.payload['keyVersion'] as num?)?.toInt() ?? 1,
          revision: event.revision,
          updatedAt: (event.payload['updatedAt'] as num?)?.toInt() ?? 0,
        );
        final next = applyRemoteChannelToLocal(
          existing: idx >= 0 ? list[idx] : null,
          remote: remote,
          profileId: profileId,
          serverUrl: serverUrl,
          serverToken: serverToken,
        );
        if (idx >= 0) {
          list[idx] = next;
        } else {
          list.add(next);
        }
        break;
      case 'channel.deleted':
        if (cid == null || cid.isEmpty) break;
        deleted.add(cid);
        // Remove managed channels on global delete. (Locally-adopted legacy channels also carry serverManaged=true.)
        list.removeWhere(
          (c) => c.serverManaged && c.serverProfileId == profileId && c.channelId == cid,
        );
        break;
      default:
        break;
    }
  }

  return SnapshotMergeResult(channels: list, deletedChannelIds: deleted);
}

/// True for a channel imported from a control-plane share link: already marked
/// [ChannelConfig.serverManaged], but still without a linked local server profile.
/// Such channels belong to the current server and must be adopted by channelId.
bool isImportedServerManagedChannel(ChannelConfig ch, String normalizedServerUrl) {
  return ch.serverManaged &&
      ch.serverProfileId == null &&
      ch.transport == 'ws' &&
      ChannelConfig.normalizeServerUrl(ch.serverUrl) == normalizedServerUrl;
}
