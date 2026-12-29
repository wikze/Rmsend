import 'dart:async';

import 'package:collection/collection.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/persistence/server_profile.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:uuid/uuid.dart';

const _uuid = Uuid();

final serverProfilesProvider = NotifierProvider<ServerProfilesNotifier, List<ServerProfile>>((ref) {
  return ServerProfilesNotifier(ref.read(persistenceProvider), ref);
});

class ServerProfilesNotifier extends Notifier<List<ServerProfile>> {
  final PersistenceService _persistence;
  final Ref? _ref;

  ServerProfilesNotifier(this._persistence, [this._ref]);

  String? get lastUsedProfileId => _persistence.getLastServerProfileId();

  @override
  List<ServerProfile> init() {
    final existing = _persistence.getServerProfiles();
    if (_persistence.isServerProfilesMigrated()) {
      return existing;
    }

    // One-time seamless migration: extract unique self-hosted WS server configs
    // from existing channels (excluding guest-ticketed external channels).
    final channels = _persistence.getChannels();
    if (channels.isEmpty) {
      unawaited(_persistence.setServerProfilesMigrated(true));
      return existing;
    }

    final profiles = [...existing];
    final byNormalizedUrl = <String, ServerProfile>{
      for (final p in profiles) ChannelConfig.normalizeServerUrl(p.serverUrl): p,
    };
    var channelsChanged = false;
    final updatedChannels = <ChannelConfig>[];

    for (final ch in channels) {
      if (ch.transport != 'ws' || ch.serverToken.startsWith('tkt_') || ch.serverManaged) {
        updatedChannels.add(ch);
        continue;
      }
      final norm = ChannelConfig.normalizeServerUrl(ch.serverUrl);
      var profile = byNormalizedUrl[norm];
      if (profile == null) {
        final uri = Uri.tryParse(ch.serverUrl.trim());
        final name = (uri != null && uri.host.isNotEmpty) ? uri.host : ch.name;
        profile = ServerProfile(
          id: _uuid.v4(),
          name: name,
          serverUrl: ch.serverUrl.trim(),
          serverToken: ch.serverToken.trim(),
          stunServers: ch.stunServers,
          turnUrl: ch.turnUrl.trim(),
          turnUsername: ch.turnUsername.trim(),
          turnCredential: ch.turnCredential,
          createdAtMs: DateTime.now().millisecondsSinceEpoch,
        );
        profiles.add(profile);
        byNormalizedUrl[norm] = profile;
      }
      if (ch.serverProfileId == null) {
        updatedChannels.add(ch.copyWith(serverProfileId: profile.id));
        channelsChanged = true;
      } else {
        updatedChannels.add(ch);
      }
    }

    unawaited(_persistence.setServerProfiles(profiles));
    unawaited(_persistence.setServerProfilesMigrated(true));
    if (channelsChanged) {
      unawaited(_persistence.setChannels(updatedChannels));
    }
    if (_persistence.getLastServerProfileId() == null && profiles.isNotEmpty) {
      unawaited(_persistence.setLastServerProfileId(profiles.first.id));
    }
    return profiles;
  }

  ServerProfile? findMatchingUrl(String url) {
    final norm = ChannelConfig.normalizeServerUrl(url);
    return state.firstWhereOrNull((p) => ChannelConfig.normalizeServerUrl(p.serverUrl) == norm);
  }

  Future<ServerProfile> addProfile(ServerProfile profile) async {
    final next = [...state, profile];
    state = next;
    await _persistence.setServerProfiles(next);
    await _persistence.setLastServerProfileId(profile.id);
    return profile;
  }

  Future<List<ServerProfile>> updateProfile(
    ServerProfile profile, {
    bool syncLinkedChannels = false,
    String? onlySyncServerUrlOldNorm,
  }) async {
    final old = state.firstWhereOrNull((p) => p.id == profile.id);
    final next = [
      for (final p in state) p.id == profile.id ? profile : p,
    ];
    state = next;
    await _persistence.setServerProfiles(next);

    if (syncLinkedChannels && _ref != null && onlySyncServerUrlOldNorm == null) {
      final oldNorm = old != null ? ChannelConfig.normalizeServerUrl(old.serverUrl) : null;
      final channels = _ref.read(channelsProvider);
      for (final ch in channels) {
        final linkedById = ch.serverProfileId == profile.id;
        final linkedByUrl = ch.serverProfileId == null && oldNorm != null && ChannelConfig.normalizeServerUrl(ch.serverUrl) == oldNorm;
        if (!linkedById && !linkedByUrl) {
          continue;
        }
        await _ref
            .redux(channelsProvider)
            .dispatchAsync(
              UpdateChannelAction(
                ch.copyWith(
                  serverProfileId: profile.id,
                  serverUrl: profile.serverUrl.trim(),
                  serverToken: profile.serverToken.trim(),
                  stunServers: profile.stunServers,
                  turnUrl: profile.turnUrl.trim(),
                  turnUsername: profile.turnUsername.trim(),
                  turnCredential: profile.turnCredential,
                ),
              ),
            );
      }
    } else if (onlySyncServerUrlOldNorm != null && _ref != null) {
      // Update only server-managed channels belonging to this profile when entry URL changes;
      // unrelated legacy/personal channels must not be overwritten.
      final channels = _ref.read(channelsProvider);
      for (final ch in channels) {
        if (ch.serverManaged && ch.serverProfileId == profile.id) {
          await _ref
              .redux(channelsProvider)
              .dispatchAsync(
                UpdateChannelAction(
                  ch.copyWith(
                    serverUrl: profile.serverUrl.trim(),
                    serverToken: profile.serverToken.trim(),
                  ),
                ),
              );
        }
      }
    }
    return next;
  }

  /// Replaces local channels belonging to [profileId] (or matching legacy channel ids)
  /// with a reconciled set, persisting directly without triggering per-channel rename broadcasts.
  Future<void> applySyncedChannels(ServerProfile profile, List<ChannelConfig> nextChannels) async {
    await _persistence.setChannels(nextChannels);
    if (_ref != null) {
      await _ref.notifier(channelsProvider).applyExternalList(nextChannels);
    }
  }

  Future<void> removeProfile(String id) async {
    final next = state.where((p) => p.id != id).toList();
    if (next.length == state.length) {
      return;
    }
    state = next;
    await _persistence.setServerProfiles(next);
    if (_persistence.getLastServerProfileId() == id) {
      await _persistence.setLastServerProfileId(next.firstOrNull?.id);
    }
  }

  Future<void> setLastUsedProfileId(String id) async {
    await _persistence.setLastServerProfileId(id);
  }
}
