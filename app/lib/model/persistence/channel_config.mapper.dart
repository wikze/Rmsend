// coverage:ignore-file
// GENERATED CODE - DO NOT MODIFY BY HAND
// dart format off
// ignore_for_file: type=lint
// ignore_for_file: invalid_use_of_protected_member
// ignore_for_file: unused_element, unnecessary_cast, override_on_non_overriding_member
// ignore_for_file: strict_raw_type, inference_failure_on_untyped_parameter

part of 'channel_config.dart';

class ChannelConfigMapper extends ClassMapperBase<ChannelConfig> {
  ChannelConfigMapper._();

  static ChannelConfigMapper? _instance;
  static ChannelConfigMapper ensureInitialized() {
    if (_instance == null) {
      MapperContainer.globals.use(_instance = ChannelConfigMapper._());
    }
    return _instance!;
  }

  @override
  final String id = 'ChannelConfig';

  static String _$id(ChannelConfig v) => v.id;
  static const Field<ChannelConfig, String> _f$id = Field('id', _$id);
  static String _$name(ChannelConfig v) => v.name;
  static const Field<ChannelConfig, String> _f$name = Field('name', _$name);
  static String _$serverUrl(ChannelConfig v) => v.serverUrl;
  static const Field<ChannelConfig, String> _f$serverUrl = Field(
    'serverUrl',
    _$serverUrl,
  );
  static String _$channelId(ChannelConfig v) => v.channelId;
  static const Field<ChannelConfig, String> _f$channelId = Field(
    'channelId',
    _$channelId,
  );
  static String _$password(ChannelConfig v) => v.password;
  static const Field<ChannelConfig, String> _f$password = Field(
    'password',
    _$password,
    opt: true,
    def: '',
  );
  static String _$serverToken(ChannelConfig v) => v.serverToken;
  static const Field<ChannelConfig, String> _f$serverToken = Field(
    'serverToken',
    _$serverToken,
    opt: true,
    def: '',
  );
  static bool _$isPersonal(ChannelConfig v) => v.isPersonal;
  static const Field<ChannelConfig, bool> _f$isPersonal = Field(
    'isPersonal',
    _$isPersonal,
    opt: true,
    def: false,
  );
  static bool _$enabled(ChannelConfig v) => v.enabled;
  static const Field<ChannelConfig, bool> _f$enabled = Field(
    'enabled',
    _$enabled,
    opt: true,
    def: true,
  );
  static List<String> _$stunServers(ChannelConfig v) => v.stunServers;
  static const Field<ChannelConfig, List<String>> _f$stunServers = Field(
    'stunServers',
    _$stunServers,
    opt: true,
    def: defaultStunServers,
  );
  static String _$turnUrl(ChannelConfig v) => v.turnUrl;
  static const Field<ChannelConfig, String> _f$turnUrl = Field(
    'turnUrl',
    _$turnUrl,
    opt: true,
    def: '',
  );
  static String _$turnUsername(ChannelConfig v) => v.turnUsername;
  static const Field<ChannelConfig, String> _f$turnUsername = Field(
    'turnUsername',
    _$turnUsername,
    opt: true,
    def: '',
  );
  static String _$turnCredential(ChannelConfig v) => v.turnCredential;
  static const Field<ChannelConfig, String> _f$turnCredential = Field(
    'turnCredential',
    _$turnCredential,
    opt: true,
    def: '',
  );
  static String? _$serverProfileId(ChannelConfig v) => v.serverProfileId;
  static const Field<ChannelConfig, String> _f$serverProfileId = Field(
    'serverProfileId',
    _$serverProfileId,
    opt: true,
  );
  static int _$revision(ChannelConfig v) => v.revision;
  static const Field<ChannelConfig, int> _f$revision = Field(
    'revision',
    _$revision,
    opt: true,
    def: 0,
  );
  static int _$keyVersion(ChannelConfig v) => v.keyVersion;
  static const Field<ChannelConfig, int> _f$keyVersion = Field(
    'keyVersion',
    _$keyVersion,
    opt: true,
    def: 0,
  );
  static bool _$serverManaged(ChannelConfig v) => v.serverManaged;
  static const Field<ChannelConfig, bool> _f$serverManaged = Field(
    'serverManaged',
    _$serverManaged,
    opt: true,
    def: false,
  );
  static String _$transport(ChannelConfig v) => v.transport;
  static const Field<ChannelConfig, String> _f$transport = Field(
    'transport',
    _$transport,
    opt: true,
    def: 'ws',
  );
  static int _$nameUpdatedAt(ChannelConfig v) => v.nameUpdatedAt;
  static const Field<ChannelConfig, int> _f$nameUpdatedAt = Field(
    'nameUpdatedAt',
    _$nameUpdatedAt,
    opt: true,
    def: 0,
  );

  @override
  final MappableFields<ChannelConfig> fields = const {
    #id: _f$id,
    #name: _f$name,
    #serverUrl: _f$serverUrl,
    #channelId: _f$channelId,
    #password: _f$password,
    #serverToken: _f$serverToken,
    #isPersonal: _f$isPersonal,
    #enabled: _f$enabled,
    #stunServers: _f$stunServers,
    #turnUrl: _f$turnUrl,
    #turnUsername: _f$turnUsername,
    #turnCredential: _f$turnCredential,
    #serverProfileId: _f$serverProfileId,
    #revision: _f$revision,
    #keyVersion: _f$keyVersion,
    #serverManaged: _f$serverManaged,
    #transport: _f$transport,
    #nameUpdatedAt: _f$nameUpdatedAt,
  };

  static ChannelConfig _instantiate(DecodingData data) {
    return ChannelConfig(
      id: data.dec(_f$id),
      name: data.dec(_f$name),
      serverUrl: data.dec(_f$serverUrl),
      channelId: data.dec(_f$channelId),
      password: data.dec(_f$password),
      serverToken: data.dec(_f$serverToken),
      isPersonal: data.dec(_f$isPersonal),
      enabled: data.dec(_f$enabled),
      stunServers: data.dec(_f$stunServers),
      turnUrl: data.dec(_f$turnUrl),
      turnUsername: data.dec(_f$turnUsername),
      turnCredential: data.dec(_f$turnCredential),
      serverProfileId: data.dec(_f$serverProfileId),
      revision: data.dec(_f$revision),
      keyVersion: data.dec(_f$keyVersion),
      serverManaged: data.dec(_f$serverManaged),
      transport: data.dec(_f$transport),
      nameUpdatedAt: data.dec(_f$nameUpdatedAt),
    );
  }

  @override
  final Function instantiate = _instantiate;

  static ChannelConfig fromJson(Map<String, dynamic> map) {
    return ensureInitialized().decodeMap<ChannelConfig>(map);
  }

  static ChannelConfig deserialize(String json) {
    return ensureInitialized().decodeJson<ChannelConfig>(json);
  }
}

mixin ChannelConfigMappable {
  String serialize() {
    return ChannelConfigMapper.ensureInitialized().encodeJson<ChannelConfig>(
      this as ChannelConfig,
    );
  }

  Map<String, dynamic> toJson() {
    return ChannelConfigMapper.ensureInitialized().encodeMap<ChannelConfig>(
      this as ChannelConfig,
    );
  }

  ChannelConfigCopyWith<ChannelConfig, ChannelConfig, ChannelConfig>
  get copyWith => _ChannelConfigCopyWithImpl<ChannelConfig, ChannelConfig>(
    this as ChannelConfig,
    $identity,
    $identity,
  );
  @override
  String toString() {
    return ChannelConfigMapper.ensureInitialized().stringifyValue(
      this as ChannelConfig,
    );
  }

  @override
  bool operator ==(Object other) {
    return ChannelConfigMapper.ensureInitialized().equalsValue(
      this as ChannelConfig,
      other,
    );
  }

  @override
  int get hashCode {
    return ChannelConfigMapper.ensureInitialized().hashValue(
      this as ChannelConfig,
    );
  }
}

extension ChannelConfigValueCopy<$R, $Out>
    on ObjectCopyWith<$R, ChannelConfig, $Out> {
  ChannelConfigCopyWith<$R, ChannelConfig, $Out> get $asChannelConfig =>
      $base.as((v, t, t2) => _ChannelConfigCopyWithImpl<$R, $Out>(v, t, t2));
}

abstract class ChannelConfigCopyWith<$R, $In extends ChannelConfig, $Out>
    implements ClassCopyWith<$R, $In, $Out> {
  ListCopyWith<$R, String, ObjectCopyWith<$R, String, String>> get stunServers;
  $R call({
    String? id,
    String? name,
    String? serverUrl,
    String? channelId,
    String? password,
    String? serverToken,
    bool? isPersonal,
    bool? enabled,
    List<String>? stunServers,
    String? turnUrl,
    String? turnUsername,
    String? turnCredential,
    String? serverProfileId,
    int? revision,
    int? keyVersion,
    bool? serverManaged,
    String? transport,
    int? nameUpdatedAt,
  });
  ChannelConfigCopyWith<$R2, $In, $Out2> $chain<$R2, $Out2>(Then<$Out2, $R2> t);
}

class _ChannelConfigCopyWithImpl<$R, $Out>
    extends ClassCopyWithBase<$R, ChannelConfig, $Out>
    implements ChannelConfigCopyWith<$R, ChannelConfig, $Out> {
  _ChannelConfigCopyWithImpl(super.value, super.then, super.then2);

  @override
  late final ClassMapperBase<ChannelConfig> $mapper =
      ChannelConfigMapper.ensureInitialized();
  @override
  ListCopyWith<$R, String, ObjectCopyWith<$R, String, String>>
  get stunServers => ListCopyWith(
    $value.stunServers,
    (v, t) => ObjectCopyWith(v, $identity, t),
    (v) => call(stunServers: v),
  );
  @override
  $R call({
    String? id,
    String? name,
    String? serverUrl,
    String? channelId,
    String? password,
    String? serverToken,
    bool? isPersonal,
    bool? enabled,
    List<String>? stunServers,
    String? turnUrl,
    String? turnUsername,
    String? turnCredential,
    Object? serverProfileId = $none,
    int? revision,
    int? keyVersion,
    bool? serverManaged,
    String? transport,
    int? nameUpdatedAt,
  }) => $apply(
    FieldCopyWithData({
      if (id != null) #id: id,
      if (name != null) #name: name,
      if (serverUrl != null) #serverUrl: serverUrl,
      if (channelId != null) #channelId: channelId,
      if (password != null) #password: password,
      if (serverToken != null) #serverToken: serverToken,
      if (isPersonal != null) #isPersonal: isPersonal,
      if (enabled != null) #enabled: enabled,
      if (stunServers != null) #stunServers: stunServers,
      if (turnUrl != null) #turnUrl: turnUrl,
      if (turnUsername != null) #turnUsername: turnUsername,
      if (turnCredential != null) #turnCredential: turnCredential,
      if (serverProfileId != $none) #serverProfileId: serverProfileId,
      if (revision != null) #revision: revision,
      if (keyVersion != null) #keyVersion: keyVersion,
      if (serverManaged != null) #serverManaged: serverManaged,
      if (transport != null) #transport: transport,
      if (nameUpdatedAt != null) #nameUpdatedAt: nameUpdatedAt,
    }),
  );
  @override
  ChannelConfig $make(CopyWithData data) => ChannelConfig(
    id: data.get(#id, or: $value.id),
    name: data.get(#name, or: $value.name),
    serverUrl: data.get(#serverUrl, or: $value.serverUrl),
    channelId: data.get(#channelId, or: $value.channelId),
    password: data.get(#password, or: $value.password),
    serverToken: data.get(#serverToken, or: $value.serverToken),
    isPersonal: data.get(#isPersonal, or: $value.isPersonal),
    enabled: data.get(#enabled, or: $value.enabled),
    stunServers: data.get(#stunServers, or: $value.stunServers),
    turnUrl: data.get(#turnUrl, or: $value.turnUrl),
    turnUsername: data.get(#turnUsername, or: $value.turnUsername),
    turnCredential: data.get(#turnCredential, or: $value.turnCredential),
    serverProfileId: data.get(#serverProfileId, or: $value.serverProfileId),
    revision: data.get(#revision, or: $value.revision),
    keyVersion: data.get(#keyVersion, or: $value.keyVersion),
    serverManaged: data.get(#serverManaged, or: $value.serverManaged),
    transport: data.get(#transport, or: $value.transport),
    nameUpdatedAt: data.get(#nameUpdatedAt, or: $value.nameUpdatedAt),
  );

  @override
  ChannelConfigCopyWith<$R2, ChannelConfig, $Out2> $chain<$R2, $Out2>(
    Then<$Out2, $R2> t,
  ) => _ChannelConfigCopyWithImpl<$R2, $Out2>($value, $cast, t);
}

