// coverage:ignore-file
// GENERATED CODE - DO NOT MODIFY BY HAND
// dart format off
// ignore_for_file: type=lint
// ignore_for_file: invalid_use_of_protected_member
// ignore_for_file: unused_element, unnecessary_cast, override_on_non_overriding_member
// ignore_for_file: strict_raw_type, inference_failure_on_untyped_parameter

part of 'channel_text_message.dart';

class ChannelTextMessageMapper extends ClassMapperBase<ChannelTextMessage> {
  ChannelTextMessageMapper._();

  static ChannelTextMessageMapper? _instance;
  static ChannelTextMessageMapper ensureInitialized() {
    if (_instance == null) {
      MapperContainer.globals.use(_instance = ChannelTextMessageMapper._());
    }
    return _instance!;
  }

  @override
  final String id = 'ChannelTextMessage';

  static String _$id(ChannelTextMessage v) => v.id;
  static const Field<ChannelTextMessage, String> _f$id = Field('id', _$id);
  static String _$channelConfigId(ChannelTextMessage v) => v.channelConfigId;
  static const Field<ChannelTextMessage, String> _f$channelConfigId = Field(
    'channelConfigId',
    _$channelConfigId,
  );
  static String _$channelName(ChannelTextMessage v) => v.channelName;
  static const Field<ChannelTextMessage, String> _f$channelName = Field(
    'channelName',
    _$channelName,
  );
  static bool _$isPersonalChannel(ChannelTextMessage v) => v.isPersonalChannel;
  static const Field<ChannelTextMessage, bool> _f$isPersonalChannel = Field(
    'isPersonalChannel',
    _$isPersonalChannel,
  );
  static String _$senderAlias(ChannelTextMessage v) => v.senderAlias;
  static const Field<ChannelTextMessage, String> _f$senderAlias = Field(
    'senderAlias',
    _$senderAlias,
  );
  static String _$senderFingerprint(ChannelTextMessage v) =>
      v.senderFingerprint;
  static const Field<ChannelTextMessage, String> _f$senderFingerprint = Field(
    'senderFingerprint',
    _$senderFingerprint,
  );
  static bool _$isClipboard(ChannelTextMessage v) => v.isClipboard;
  static const Field<ChannelTextMessage, bool> _f$isClipboard = Field(
    'isClipboard',
    _$isClipboard,
  );
  static String _$text(ChannelTextMessage v) => v.text;
  static const Field<ChannelTextMessage, String> _f$text = Field(
    'text',
    _$text,
  );
  static DateTime _$createdAt(ChannelTextMessage v) => v.createdAt;
  static const Field<ChannelTextMessage, DateTime> _f$createdAt = Field(
    'createdAt',
    _$createdAt,
  );
  static bool _$outgoing(ChannelTextMessage v) => v.outgoing;
  static const Field<ChannelTextMessage, bool> _f$outgoing = Field(
    'outgoing',
    _$outgoing,
  );
  static bool _$offlineReplayed(ChannelTextMessage v) => v.offlineReplayed;
  static const Field<ChannelTextMessage, bool> _f$offlineReplayed = Field(
    'offlineReplayed',
    _$offlineReplayed,
  );
  static bool _$isRead(ChannelTextMessage v) => v.isRead;
  static const Field<ChannelTextMessage, bool> _f$isRead = Field(
    'isRead',
    _$isRead,
  );

  @override
  final MappableFields<ChannelTextMessage> fields = const {
    #id: _f$id,
    #channelConfigId: _f$channelConfigId,
    #channelName: _f$channelName,
    #isPersonalChannel: _f$isPersonalChannel,
    #senderAlias: _f$senderAlias,
    #senderFingerprint: _f$senderFingerprint,
    #isClipboard: _f$isClipboard,
    #text: _f$text,
    #createdAt: _f$createdAt,
    #outgoing: _f$outgoing,
    #offlineReplayed: _f$offlineReplayed,
    #isRead: _f$isRead,
  };

  static ChannelTextMessage _instantiate(DecodingData data) {
    return ChannelTextMessage(
      id: data.dec(_f$id),
      channelConfigId: data.dec(_f$channelConfigId),
      channelName: data.dec(_f$channelName),
      isPersonalChannel: data.dec(_f$isPersonalChannel),
      senderAlias: data.dec(_f$senderAlias),
      senderFingerprint: data.dec(_f$senderFingerprint),
      isClipboard: data.dec(_f$isClipboard),
      text: data.dec(_f$text),
      createdAt: data.dec(_f$createdAt),
      outgoing: data.dec(_f$outgoing),
      offlineReplayed: data.dec(_f$offlineReplayed),
      isRead: data.dec(_f$isRead),
    );
  }

  @override
  final Function instantiate = _instantiate;

  static ChannelTextMessage fromJson(Map<String, dynamic> map) {
    return ensureInitialized().decodeMap<ChannelTextMessage>(map);
  }

  static ChannelTextMessage deserialize(String json) {
    return ensureInitialized().decodeJson<ChannelTextMessage>(json);
  }
}

mixin ChannelTextMessageMappable {
  String serialize() {
    return ChannelTextMessageMapper.ensureInitialized()
        .encodeJson<ChannelTextMessage>(this as ChannelTextMessage);
  }

  Map<String, dynamic> toJson() {
    return ChannelTextMessageMapper.ensureInitialized()
        .encodeMap<ChannelTextMessage>(this as ChannelTextMessage);
  }

  ChannelTextMessageCopyWith<
    ChannelTextMessage,
    ChannelTextMessage,
    ChannelTextMessage
  >
  get copyWith =>
      _ChannelTextMessageCopyWithImpl<ChannelTextMessage, ChannelTextMessage>(
        this as ChannelTextMessage,
        $identity,
        $identity,
      );
  @override
  String toString() {
    return ChannelTextMessageMapper.ensureInitialized().stringifyValue(
      this as ChannelTextMessage,
    );
  }

  @override
  bool operator ==(Object other) {
    return ChannelTextMessageMapper.ensureInitialized().equalsValue(
      this as ChannelTextMessage,
      other,
    );
  }

  @override
  int get hashCode {
    return ChannelTextMessageMapper.ensureInitialized().hashValue(
      this as ChannelTextMessage,
    );
  }
}

extension ChannelTextMessageValueCopy<$R, $Out>
    on ObjectCopyWith<$R, ChannelTextMessage, $Out> {
  ChannelTextMessageCopyWith<$R, ChannelTextMessage, $Out>
  get $asChannelTextMessage => $base.as(
    (v, t, t2) => _ChannelTextMessageCopyWithImpl<$R, $Out>(v, t, t2),
  );
}

abstract class ChannelTextMessageCopyWith<
  $R,
  $In extends ChannelTextMessage,
  $Out
>
    implements ClassCopyWith<$R, $In, $Out> {
  $R call({
    String? id,
    String? channelConfigId,
    String? channelName,
    bool? isPersonalChannel,
    String? senderAlias,
    String? senderFingerprint,
    bool? isClipboard,
    String? text,
    DateTime? createdAt,
    bool? outgoing,
    bool? offlineReplayed,
    bool? isRead,
  });
  ChannelTextMessageCopyWith<$R2, $In, $Out2> $chain<$R2, $Out2>(
    Then<$Out2, $R2> t,
  );
}

class _ChannelTextMessageCopyWithImpl<$R, $Out>
    extends ClassCopyWithBase<$R, ChannelTextMessage, $Out>
    implements ChannelTextMessageCopyWith<$R, ChannelTextMessage, $Out> {
  _ChannelTextMessageCopyWithImpl(super.value, super.then, super.then2);

  @override
  late final ClassMapperBase<ChannelTextMessage> $mapper =
      ChannelTextMessageMapper.ensureInitialized();
  @override
  $R call({
    String? id,
    String? channelConfigId,
    String? channelName,
    bool? isPersonalChannel,
    String? senderAlias,
    String? senderFingerprint,
    bool? isClipboard,
    String? text,
    DateTime? createdAt,
    bool? outgoing,
    bool? offlineReplayed,
    bool? isRead,
  }) => $apply(
    FieldCopyWithData({
      if (id != null) #id: id,
      if (channelConfigId != null) #channelConfigId: channelConfigId,
      if (channelName != null) #channelName: channelName,
      if (isPersonalChannel != null) #isPersonalChannel: isPersonalChannel,
      if (senderAlias != null) #senderAlias: senderAlias,
      if (senderFingerprint != null) #senderFingerprint: senderFingerprint,
      if (isClipboard != null) #isClipboard: isClipboard,
      if (text != null) #text: text,
      if (createdAt != null) #createdAt: createdAt,
      if (outgoing != null) #outgoing: outgoing,
      if (offlineReplayed != null) #offlineReplayed: offlineReplayed,
      if (isRead != null) #isRead: isRead,
    }),
  );
  @override
  ChannelTextMessage $make(CopyWithData data) => ChannelTextMessage(
    id: data.get(#id, or: $value.id),
    channelConfigId: data.get(#channelConfigId, or: $value.channelConfigId),
    channelName: data.get(#channelName, or: $value.channelName),
    isPersonalChannel: data.get(
      #isPersonalChannel,
      or: $value.isPersonalChannel,
    ),
    senderAlias: data.get(#senderAlias, or: $value.senderAlias),
    senderFingerprint: data.get(
      #senderFingerprint,
      or: $value.senderFingerprint,
    ),
    isClipboard: data.get(#isClipboard, or: $value.isClipboard),
    text: data.get(#text, or: $value.text),
    createdAt: data.get(#createdAt, or: $value.createdAt),
    outgoing: data.get(#outgoing, or: $value.outgoing),
    offlineReplayed: data.get(#offlineReplayed, or: $value.offlineReplayed),
    isRead: data.get(#isRead, or: $value.isRead),
  );

  @override
  ChannelTextMessageCopyWith<$R2, ChannelTextMessage, $Out2> $chain<$R2, $Out2>(
    Then<$Out2, $R2> t,
  ) => _ChannelTextMessageCopyWithImpl<$R2, $Out2>($value, $cast, t);
}

