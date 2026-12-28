// coverage:ignore-file
// GENERATED CODE - DO NOT MODIFY BY HAND
// dart format off
// ignore_for_file: type=lint
// ignore_for_file: invalid_use_of_protected_member
// ignore_for_file: unused_element, unnecessary_cast, override_on_non_overriding_member
// ignore_for_file: strict_raw_type, inference_failure_on_untyped_parameter

part of 'signaling_provider.dart';

class ChannelConnectionPhaseMapper extends EnumMapper<ChannelConnectionPhase> {
  ChannelConnectionPhaseMapper._();

  static ChannelConnectionPhaseMapper? _instance;
  static ChannelConnectionPhaseMapper ensureInitialized() {
    if (_instance == null) {
      MapperContainer.globals.use(_instance = ChannelConnectionPhaseMapper._());
    }
    return _instance!;
  }

  static ChannelConnectionPhase fromValue(dynamic value) {
    ensureInitialized();
    return MapperContainer.globals.fromValue(value);
  }

  @override
  ChannelConnectionPhase decode(dynamic value) {
    switch (value) {
      case r'disconnected':
        return ChannelConnectionPhase.disconnected;
      case r'connecting':
        return ChannelConnectionPhase.connecting;
      case r'connected':
        return ChannelConnectionPhase.connected;
      case r'authFailed':
        return ChannelConnectionPhase.authFailed;
      case r'error':
        return ChannelConnectionPhase.error;
      default:
        throw MapperException.unknownEnumValue(value);
    }
  }

  @override
  dynamic encode(ChannelConnectionPhase self) {
    switch (self) {
      case ChannelConnectionPhase.disconnected:
        return r'disconnected';
      case ChannelConnectionPhase.connecting:
        return r'connecting';
      case ChannelConnectionPhase.connected:
        return r'connected';
      case ChannelConnectionPhase.authFailed:
        return r'authFailed';
      case ChannelConnectionPhase.error:
        return r'error';
    }
  }
}

extension ChannelConnectionPhaseMapperExtension on ChannelConnectionPhase {
  String toValue() {
    ChannelConnectionPhaseMapper.ensureInitialized();
    return MapperContainer.globals.toValue<ChannelConnectionPhase>(this)
        as String;
  }
}

class ChannelConnectionStatusMapper
    extends ClassMapperBase<ChannelConnectionStatus> {
  ChannelConnectionStatusMapper._();

  static ChannelConnectionStatusMapper? _instance;
  static ChannelConnectionStatusMapper ensureInitialized() {
    if (_instance == null) {
      MapperContainer.globals.use(
        _instance = ChannelConnectionStatusMapper._(),
      );
      ChannelConnectionPhaseMapper.ensureInitialized();
    }
    return _instance!;
  }

  @override
  final String id = 'ChannelConnectionStatus';

  static ChannelConnectionPhase _$phase(ChannelConnectionStatus v) => v.phase;
  static const Field<ChannelConnectionStatus, ChannelConnectionPhase> _f$phase =
      Field('phase', _$phase);
  static String? _$errorMessage(ChannelConnectionStatus v) => v.errorMessage;
  static const Field<ChannelConnectionStatus, String> _f$errorMessage = Field(
    'errorMessage',
    _$errorMessage,
    opt: true,
  );
  static int _$peerCount(ChannelConnectionStatus v) => v.peerCount;
  static const Field<ChannelConnectionStatus, int> _f$peerCount = Field(
    'peerCount',
    _$peerCount,
    opt: true,
    def: 0,
  );

  @override
  final MappableFields<ChannelConnectionStatus> fields = const {
    #phase: _f$phase,
    #errorMessage: _f$errorMessage,
    #peerCount: _f$peerCount,
  };

  static ChannelConnectionStatus _instantiate(DecodingData data) {
    return ChannelConnectionStatus(
      phase: data.dec(_f$phase),
      errorMessage: data.dec(_f$errorMessage),
      peerCount: data.dec(_f$peerCount),
    );
  }

  @override
  final Function instantiate = _instantiate;

  static ChannelConnectionStatus fromJson(Map<String, dynamic> map) {
    return ensureInitialized().decodeMap<ChannelConnectionStatus>(map);
  }

  static ChannelConnectionStatus deserialize(String json) {
    return ensureInitialized().decodeJson<ChannelConnectionStatus>(json);
  }
}

mixin ChannelConnectionStatusMappable {
  String serialize() {
    return ChannelConnectionStatusMapper.ensureInitialized()
        .encodeJson<ChannelConnectionStatus>(this as ChannelConnectionStatus);
  }

  Map<String, dynamic> toJson() {
    return ChannelConnectionStatusMapper.ensureInitialized()
        .encodeMap<ChannelConnectionStatus>(this as ChannelConnectionStatus);
  }

  ChannelConnectionStatusCopyWith<
    ChannelConnectionStatus,
    ChannelConnectionStatus,
    ChannelConnectionStatus
  >
  get copyWith =>
      _ChannelConnectionStatusCopyWithImpl<
        ChannelConnectionStatus,
        ChannelConnectionStatus
      >(this as ChannelConnectionStatus, $identity, $identity);
  @override
  String toString() {
    return ChannelConnectionStatusMapper.ensureInitialized().stringifyValue(
      this as ChannelConnectionStatus,
    );
  }

  @override
  bool operator ==(Object other) {
    return ChannelConnectionStatusMapper.ensureInitialized().equalsValue(
      this as ChannelConnectionStatus,
      other,
    );
  }

  @override
  int get hashCode {
    return ChannelConnectionStatusMapper.ensureInitialized().hashValue(
      this as ChannelConnectionStatus,
    );
  }
}

extension ChannelConnectionStatusValueCopy<$R, $Out>
    on ObjectCopyWith<$R, ChannelConnectionStatus, $Out> {
  ChannelConnectionStatusCopyWith<$R, ChannelConnectionStatus, $Out>
  get $asChannelConnectionStatus => $base.as(
    (v, t, t2) => _ChannelConnectionStatusCopyWithImpl<$R, $Out>(v, t, t2),
  );
}

abstract class ChannelConnectionStatusCopyWith<
  $R,
  $In extends ChannelConnectionStatus,
  $Out
>
    implements ClassCopyWith<$R, $In, $Out> {
  $R call({
    ChannelConnectionPhase? phase,
    String? errorMessage,
    int? peerCount,
  });
  ChannelConnectionStatusCopyWith<$R2, $In, $Out2> $chain<$R2, $Out2>(
    Then<$Out2, $R2> t,
  );
}

class _ChannelConnectionStatusCopyWithImpl<$R, $Out>
    extends ClassCopyWithBase<$R, ChannelConnectionStatus, $Out>
    implements
        ChannelConnectionStatusCopyWith<$R, ChannelConnectionStatus, $Out> {
  _ChannelConnectionStatusCopyWithImpl(super.value, super.then, super.then2);

  @override
  late final ClassMapperBase<ChannelConnectionStatus> $mapper =
      ChannelConnectionStatusMapper.ensureInitialized();
  @override
  $R call({
    ChannelConnectionPhase? phase,
    Object? errorMessage = $none,
    int? peerCount,
  }) => $apply(
    FieldCopyWithData({
      if (phase != null) #phase: phase,
      if (errorMessage != $none) #errorMessage: errorMessage,
      if (peerCount != null) #peerCount: peerCount,
    }),
  );
  @override
  ChannelConnectionStatus $make(CopyWithData data) => ChannelConnectionStatus(
    phase: data.get(#phase, or: $value.phase),
    errorMessage: data.get(#errorMessage, or: $value.errorMessage),
    peerCount: data.get(#peerCount, or: $value.peerCount),
  );

  @override
  ChannelConnectionStatusCopyWith<$R2, ChannelConnectionStatus, $Out2>
  $chain<$R2, $Out2>(Then<$Out2, $R2> t) =>
      _ChannelConnectionStatusCopyWithImpl<$R2, $Out2>($value, $cast, t);
}

class SignalingStateMapper extends ClassMapperBase<SignalingState> {
  SignalingStateMapper._();

  static SignalingStateMapper? _instance;
  static SignalingStateMapper ensureInitialized() {
    if (_instance == null) {
      MapperContainer.globals.use(_instance = SignalingStateMapper._());
      ChannelConnectionStatusMapper.ensureInitialized();
    }
    return _instance!;
  }

  @override
  final String id = 'SignalingState';

  static Map<String, ChannelConnectionStatus> _$statuses(SignalingState v) =>
      v.statuses;
  static const Field<SignalingState, Map<String, ChannelConnectionStatus>>
  _f$statuses = Field('statuses', _$statuses);
  static Map<String, LsSignalingConnection> _$connections(SignalingState v) =>
      v.connections;
  static const Field<SignalingState, Map<String, LsSignalingConnection>>
  _f$connections = Field('connections', _$connections);
  static Map<String, List<int>> _$channelE2eKeys(SignalingState v) =>
      v.channelE2eKeys;
  static const Field<SignalingState, Map<String, List<int>>> _f$channelE2eKeys =
      Field('channelE2eKeys', _$channelE2eKeys);
  static String? _$webrtcPrivateKey(SignalingState v) => v.webrtcPrivateKey;
  static const Field<SignalingState, String> _f$webrtcPrivateKey = Field(
    'webrtcPrivateKey',
    _$webrtcPrivateKey,
  );

  @override
  final MappableFields<SignalingState> fields = const {
    #statuses: _f$statuses,
    #connections: _f$connections,
    #channelE2eKeys: _f$channelE2eKeys,
    #webrtcPrivateKey: _f$webrtcPrivateKey,
  };

  static SignalingState _instantiate(DecodingData data) {
    return SignalingState(
      statuses: data.dec(_f$statuses),
      connections: data.dec(_f$connections),
      channelE2eKeys: data.dec(_f$channelE2eKeys),
      webrtcPrivateKey: data.dec(_f$webrtcPrivateKey),
    );
  }

  @override
  final Function instantiate = _instantiate;

  static SignalingState fromJson(Map<String, dynamic> map) {
    return ensureInitialized().decodeMap<SignalingState>(map);
  }

  static SignalingState deserialize(String json) {
    return ensureInitialized().decodeJson<SignalingState>(json);
  }
}

mixin SignalingStateMappable {
  String serialize() {
    return SignalingStateMapper.ensureInitialized().encodeJson<SignalingState>(
      this as SignalingState,
    );
  }

  Map<String, dynamic> toJson() {
    return SignalingStateMapper.ensureInitialized().encodeMap<SignalingState>(
      this as SignalingState,
    );
  }

  SignalingStateCopyWith<SignalingState, SignalingState, SignalingState>
  get copyWith => _SignalingStateCopyWithImpl<SignalingState, SignalingState>(
    this as SignalingState,
    $identity,
    $identity,
  );
  @override
  String toString() {
    return SignalingStateMapper.ensureInitialized().stringifyValue(
      this as SignalingState,
    );
  }

  @override
  bool operator ==(Object other) {
    return SignalingStateMapper.ensureInitialized().equalsValue(
      this as SignalingState,
      other,
    );
  }

  @override
  int get hashCode {
    return SignalingStateMapper.ensureInitialized().hashValue(
      this as SignalingState,
    );
  }
}

extension SignalingStateValueCopy<$R, $Out>
    on ObjectCopyWith<$R, SignalingState, $Out> {
  SignalingStateCopyWith<$R, SignalingState, $Out> get $asSignalingState =>
      $base.as((v, t, t2) => _SignalingStateCopyWithImpl<$R, $Out>(v, t, t2));
}

abstract class SignalingStateCopyWith<$R, $In extends SignalingState, $Out>
    implements ClassCopyWith<$R, $In, $Out> {
  MapCopyWith<
    $R,
    String,
    ChannelConnectionStatus,
    ChannelConnectionStatusCopyWith<
      $R,
      ChannelConnectionStatus,
      ChannelConnectionStatus
    >
  >
  get statuses;
  MapCopyWith<
    $R,
    String,
    LsSignalingConnection,
    ObjectCopyWith<$R, LsSignalingConnection, LsSignalingConnection>
  >
  get connections;
  MapCopyWith<$R, String, List<int>, ObjectCopyWith<$R, List<int>, List<int>>>
  get channelE2eKeys;
  $R call({
    Map<String, ChannelConnectionStatus>? statuses,
    Map<String, LsSignalingConnection>? connections,
    Map<String, List<int>>? channelE2eKeys,
    String? webrtcPrivateKey,
  });
  SignalingStateCopyWith<$R2, $In, $Out2> $chain<$R2, $Out2>(
    Then<$Out2, $R2> t,
  );
}

class _SignalingStateCopyWithImpl<$R, $Out>
    extends ClassCopyWithBase<$R, SignalingState, $Out>
    implements SignalingStateCopyWith<$R, SignalingState, $Out> {
  _SignalingStateCopyWithImpl(super.value, super.then, super.then2);

  @override
  late final ClassMapperBase<SignalingState> $mapper =
      SignalingStateMapper.ensureInitialized();
  @override
  MapCopyWith<
    $R,
    String,
    ChannelConnectionStatus,
    ChannelConnectionStatusCopyWith<
      $R,
      ChannelConnectionStatus,
      ChannelConnectionStatus
    >
  >
  get statuses => MapCopyWith(
    $value.statuses,
    (v, t) => v.copyWith.$chain(t),
    (v) => call(statuses: v),
  );
  @override
  MapCopyWith<
    $R,
    String,
    LsSignalingConnection,
    ObjectCopyWith<$R, LsSignalingConnection, LsSignalingConnection>
  >
  get connections => MapCopyWith(
    $value.connections,
    (v, t) => ObjectCopyWith(v, $identity, t),
    (v) => call(connections: v),
  );
  @override
  MapCopyWith<$R, String, List<int>, ObjectCopyWith<$R, List<int>, List<int>>>
  get channelE2eKeys => MapCopyWith(
    $value.channelE2eKeys,
    (v, t) => ObjectCopyWith(v, $identity, t),
    (v) => call(channelE2eKeys: v),
  );
  @override
  $R call({
    Map<String, ChannelConnectionStatus>? statuses,
    Map<String, LsSignalingConnection>? connections,
    Map<String, List<int>>? channelE2eKeys,
    Object? webrtcPrivateKey = $none,
  }) => $apply(
    FieldCopyWithData({
      if (statuses != null) #statuses: statuses,
      if (connections != null) #connections: connections,
      if (channelE2eKeys != null) #channelE2eKeys: channelE2eKeys,
      if (webrtcPrivateKey != $none) #webrtcPrivateKey: webrtcPrivateKey,
    }),
  );
  @override
  SignalingState $make(CopyWithData data) => SignalingState(
    statuses: data.get(#statuses, or: $value.statuses),
    connections: data.get(#connections, or: $value.connections),
    channelE2eKeys: data.get(#channelE2eKeys, or: $value.channelE2eKeys),
    webrtcPrivateKey: data.get(#webrtcPrivateKey, or: $value.webrtcPrivateKey),
  );

  @override
  SignalingStateCopyWith<$R2, SignalingState, $Out2> $chain<$R2, $Out2>(
    Then<$Out2, $R2> t,
  ) => _SignalingStateCopyWithImpl<$R2, $Out2>($value, $cast, t);
}

