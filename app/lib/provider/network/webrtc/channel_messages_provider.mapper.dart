// coverage:ignore-file
// GENERATED CODE - DO NOT MODIFY BY HAND
// dart format off
// ignore_for_file: type=lint
// ignore_for_file: invalid_use_of_protected_member
// ignore_for_file: unused_element, unnecessary_cast, override_on_non_overriding_member
// ignore_for_file: strict_raw_type, inference_failure_on_untyped_parameter

part of 'channel_messages_provider.dart';

class ChannelMessagesStateMapper extends ClassMapperBase<ChannelMessagesState> {
  ChannelMessagesStateMapper._();

  static ChannelMessagesStateMapper? _instance;
  static ChannelMessagesStateMapper ensureInitialized() {
    if (_instance == null) {
      MapperContainer.globals.use(_instance = ChannelMessagesStateMapper._());
      ChannelTextMessageMapper.ensureInitialized();
    }
    return _instance!;
  }

  @override
  final String id = 'ChannelMessagesState';

  static List<ChannelTextMessage> _$messages(ChannelMessagesState v) =>
      v.messages;
  static const Field<ChannelMessagesState, List<ChannelTextMessage>>
  _f$messages = Field('messages', _$messages);
  static bool _$autoClipboardSyncEnabled(ChannelMessagesState v) =>
      v.autoClipboardSyncEnabled;
  static const Field<ChannelMessagesState, bool> _f$autoClipboardSyncEnabled =
      Field('autoClipboardSyncEnabled', _$autoClipboardSyncEnabled);
  static bool _$autoCopyIncomingClipboard(ChannelMessagesState v) =>
      v.autoCopyIncomingClipboard;
  static const Field<ChannelMessagesState, bool> _f$autoCopyIncomingClipboard =
      Field('autoCopyIncomingClipboard', _$autoCopyIncomingClipboard);

  @override
  final MappableFields<ChannelMessagesState> fields = const {
    #messages: _f$messages,
    #autoClipboardSyncEnabled: _f$autoClipboardSyncEnabled,
    #autoCopyIncomingClipboard: _f$autoCopyIncomingClipboard,
  };

  static ChannelMessagesState _instantiate(DecodingData data) {
    return ChannelMessagesState(
      messages: data.dec(_f$messages),
      autoClipboardSyncEnabled: data.dec(_f$autoClipboardSyncEnabled),
      autoCopyIncomingClipboard: data.dec(_f$autoCopyIncomingClipboard),
    );
  }

  @override
  final Function instantiate = _instantiate;

  static ChannelMessagesState fromJson(Map<String, dynamic> map) {
    return ensureInitialized().decodeMap<ChannelMessagesState>(map);
  }

  static ChannelMessagesState deserialize(String json) {
    return ensureInitialized().decodeJson<ChannelMessagesState>(json);
  }
}

mixin ChannelMessagesStateMappable {
  String serialize() {
    return ChannelMessagesStateMapper.ensureInitialized()
        .encodeJson<ChannelMessagesState>(this as ChannelMessagesState);
  }

  Map<String, dynamic> toJson() {
    return ChannelMessagesStateMapper.ensureInitialized()
        .encodeMap<ChannelMessagesState>(this as ChannelMessagesState);
  }

  ChannelMessagesStateCopyWith<
    ChannelMessagesState,
    ChannelMessagesState,
    ChannelMessagesState
  >
  get copyWith =>
      _ChannelMessagesStateCopyWithImpl<
        ChannelMessagesState,
        ChannelMessagesState
      >(this as ChannelMessagesState, $identity, $identity);
  @override
  String toString() {
    return ChannelMessagesStateMapper.ensureInitialized().stringifyValue(
      this as ChannelMessagesState,
    );
  }

  @override
  bool operator ==(Object other) {
    return ChannelMessagesStateMapper.ensureInitialized().equalsValue(
      this as ChannelMessagesState,
      other,
    );
  }

  @override
  int get hashCode {
    return ChannelMessagesStateMapper.ensureInitialized().hashValue(
      this as ChannelMessagesState,
    );
  }
}

extension ChannelMessagesStateValueCopy<$R, $Out>
    on ObjectCopyWith<$R, ChannelMessagesState, $Out> {
  ChannelMessagesStateCopyWith<$R, ChannelMessagesState, $Out>
  get $asChannelMessagesState => $base.as(
    (v, t, t2) => _ChannelMessagesStateCopyWithImpl<$R, $Out>(v, t, t2),
  );
}

abstract class ChannelMessagesStateCopyWith<
  $R,
  $In extends ChannelMessagesState,
  $Out
>
    implements ClassCopyWith<$R, $In, $Out> {
  ListCopyWith<
    $R,
    ChannelTextMessage,
    ChannelTextMessageCopyWith<$R, ChannelTextMessage, ChannelTextMessage>
  >
  get messages;
  $R call({
    List<ChannelTextMessage>? messages,
    bool? autoClipboardSyncEnabled,
    bool? autoCopyIncomingClipboard,
  });
  ChannelMessagesStateCopyWith<$R2, $In, $Out2> $chain<$R2, $Out2>(
    Then<$Out2, $R2> t,
  );
}

class _ChannelMessagesStateCopyWithImpl<$R, $Out>
    extends ClassCopyWithBase<$R, ChannelMessagesState, $Out>
    implements ChannelMessagesStateCopyWith<$R, ChannelMessagesState, $Out> {
  _ChannelMessagesStateCopyWithImpl(super.value, super.then, super.then2);

  @override
  late final ClassMapperBase<ChannelMessagesState> $mapper =
      ChannelMessagesStateMapper.ensureInitialized();
  @override
  ListCopyWith<
    $R,
    ChannelTextMessage,
    ChannelTextMessageCopyWith<$R, ChannelTextMessage, ChannelTextMessage>
  >
  get messages => ListCopyWith(
    $value.messages,
    (v, t) => v.copyWith.$chain(t),
    (v) => call(messages: v),
  );
  @override
  $R call({
    List<ChannelTextMessage>? messages,
    bool? autoClipboardSyncEnabled,
    bool? autoCopyIncomingClipboard,
  }) => $apply(
    FieldCopyWithData({
      if (messages != null) #messages: messages,
      if (autoClipboardSyncEnabled != null)
        #autoClipboardSyncEnabled: autoClipboardSyncEnabled,
      if (autoCopyIncomingClipboard != null)
        #autoCopyIncomingClipboard: autoCopyIncomingClipboard,
    }),
  );
  @override
  ChannelMessagesState $make(CopyWithData data) => ChannelMessagesState(
    messages: data.get(#messages, or: $value.messages),
    autoClipboardSyncEnabled: data.get(
      #autoClipboardSyncEnabled,
      or: $value.autoClipboardSyncEnabled,
    ),
    autoCopyIncomingClipboard: data.get(
      #autoCopyIncomingClipboard,
      or: $value.autoCopyIncomingClipboard,
    ),
  );

  @override
  ChannelMessagesStateCopyWith<$R2, ChannelMessagesState, $Out2>
  $chain<$R2, $Out2>(Then<$Out2, $R2> t) =>
      _ChannelMessagesStateCopyWithImpl<$R2, $Out2>($value, $cast, t);
}

