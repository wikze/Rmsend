import 'dart:async';

import 'package:collection/collection.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:refena_flutter/refena_flutter.dart';

/// Persisted list of user-configured signaling channels (personal and shared).
final channelsProvider = ReduxProvider<ChannelsService, List<ChannelConfig>>((ref) {
  return ChannelsService(ref.read(persistenceProvider), ref);
});

class ChannelsService extends ReduxNotifier<List<ChannelConfig>> {
  final PersistenceService _persistence;
  final Ref _ref;

  ChannelsService(this._persistence, this._ref);

  @override
  List<ChannelConfig> init() => _persistence.getChannels();

  /// Directly updates state after external persistence write (used by control-plane sync).
  Future<void> applyExternalList(List<ChannelConfig> next) async {
    await _persistence.setChannels(next);
    await _ref.redux(channelsProvider).dispatchAsync(ApplyServerSyncChannelsAction(next));
  }
}

class AddChannelAction extends AsyncReduxAction<ChannelsService, List<ChannelConfig>> with GlobalActions {
  final ChannelConfig channel;

  AddChannelAction(this.channel);

  @override
  Future<List<ChannelConfig>> reduce() async {
    final next = [...state, channel];
    await notifier._persistence.setChannels(next);
    return next;
  }

  @override
  void after() {
    notifier._ref.redux(signalingProvider).dispatch(SyncSignalingChannelsAction());
  }
}

class UpdateChannelAction extends AsyncReduxAction<ChannelsService, List<ChannelConfig>> with GlobalActions {
  final ChannelConfig channel;
  ChannelConfig? _renamedChannel;

  UpdateChannelAction(this.channel);

  @override
  Future<List<ChannelConfig>> reduce() async {
    _renamedChannel = null;
    final previous = state.firstWhereOrNull((e) => e.id == channel.id);
    final trimmedName = channel.name.trim();
    ChannelConfig effective = channel;
    if (previous != null && previous.name.trim() != trimmedName && trimmedName.isNotEmpty) {
      var nextTs = DateTime.now().millisecondsSinceEpoch;
      if (nextTs <= previous.nameUpdatedAt) {
        nextTs = previous.nameUpdatedAt + 1;
      }
      effective = channel.copyWith(name: trimmedName, nameUpdatedAt: nextTs);
      _renamedChannel = effective;
    }
    final next = state.map((e) => e.id == effective.id ? effective : e).toList();
    await notifier._persistence.setChannels(next);
    return next;
  }

  @override
  void after() {
    notifier._ref.redux(signalingProvider).dispatch(SyncSignalingChannelsAction());
    final renamed = _renamedChannel;
    if (renamed != null) {
      notifier._ref
          .redux(nearbyDevicesProvider)
          .dispatch(
            RenameChannelSignalingDevicesAction(
              channelConfigId: renamed.id,
              channelName: renamed.name,
            ),
          );
      unawaited(broadcastChannelRename(notifier._ref, renamed));
    }
  }
}

/// Applies a remote peer's channel rename without re-broadcasting (prevents ping-pong loops).
class ApplyRemoteChannelRenameAction extends AsyncReduxAction<ChannelsService, List<ChannelConfig>> {
  final String channelConfigId;
  final String name;
  final int updatedAt;
  bool _applied = false;

  ApplyRemoteChannelRenameAction({
    required this.channelConfigId,
    required this.name,
    required this.updatedAt,
  });

  @override
  Future<List<ChannelConfig>> reduce() async {
    _applied = false;
    final trimmed = name.trim();
    if (trimmed.isEmpty || updatedAt <= 0) {
      return state;
    }
    final existing = state.firstWhereOrNull((e) => e.id == channelConfigId);
    if (existing == null || updatedAt <= existing.nameUpdatedAt) {
      return state;
    }
    _applied = true;
    final updated = existing.copyWith(name: trimmed, nameUpdatedAt: updatedAt);
    final next = state.map((e) => e.id == channelConfigId ? updated : e).toList();
    await notifier._persistence.setChannels(next);
    return next;
  }

  @override
  void after() {
    if (!_applied) {
      return;
    }
    notifier._ref
        .redux(nearbyDevicesProvider)
        .dispatch(
          RenameChannelSignalingDevicesAction(
            channelConfigId: channelConfigId,
            channelName: name.trim(),
          ),
        );
  }
}

class RemoveChannelAction extends AsyncReduxAction<ChannelsService, List<ChannelConfig>> with GlobalActions {
  final String channelConfigId;

  RemoveChannelAction(this.channelConfigId);

  @override
  Future<List<ChannelConfig>> reduce() async {
    final next = state.where((e) => e.id != channelConfigId).toList();
    await notifier._persistence.setChannels(next);
    return next;
  }

  @override
  void after() {
    notifier._ref.redux(signalingProvider).dispatch(SyncSignalingChannelsAction());
  }
}

/// Atomically replaces the channel list with a server-synchronized result and restarts signaling loops.
class ApplyServerSyncChannelsAction extends AsyncReduxAction<ChannelsService, List<ChannelConfig>> with GlobalActions {
  final List<ChannelConfig> nextChannels;

  ApplyServerSyncChannelsAction(this.nextChannels);

  @override
  Future<List<ChannelConfig>> reduce() async {
    await notifier._persistence.setChannels(nextChannels);
    return nextChannels;
  }

  @override
  void after() {
    notifier._ref.redux(signalingProvider).dispatch(SyncSignalingChannelsAction());
  }
}

class ToggleChannelAction extends AsyncReduxAction<ChannelsService, List<ChannelConfig>> with GlobalActions {
  final String channelConfigId;
  final bool enabled;

  ToggleChannelAction({
    required this.channelConfigId,
    required this.enabled,
  });

  @override
  Future<List<ChannelConfig>> reduce() async {
    final next = state.map((e) => e.id == channelConfigId ? e.copyWith(enabled: enabled) : e).toList();
    await notifier._persistence.setChannels(next);
    return next;
  }

  @override
  void after() {
    notifier._ref.redux(signalingProvider).dispatch(SyncSignalingChannelsAction());
  }
}
