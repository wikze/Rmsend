import 'package:localsend_app/model/persistence/channel_config.dart';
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

  UpdateChannelAction(this.channel);

  @override
  Future<List<ChannelConfig>> reduce() async {
    final next = state.map((e) => e.id == channel.id ? channel : e).toList();
    await notifier._persistence.setChannels(next);
    return next;
  }

  @override
  void after() {
    notifier._ref.redux(signalingProvider).dispatch(SyncSignalingChannelsAction());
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
