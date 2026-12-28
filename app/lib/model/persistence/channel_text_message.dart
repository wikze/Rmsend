import 'package:dart_mappable/dart_mappable.dart';

part 'channel_text_message.mapper.dart';

/// A relayed text message or personal-channel clipboard sync entry.
@MappableClass()
class ChannelTextMessage with ChannelTextMessageMappable {
  final String id;
  final String channelConfigId;
  final String channelName;
  final bool isPersonalChannel;
  final String senderAlias;
  final String senderFingerprint;
  final bool isClipboard;
  final String text;
  final DateTime createdAt;
  final bool outgoing;
  final bool offlineReplayed;
  final bool isRead;

  const ChannelTextMessage({
    required this.id,
    required this.channelConfigId,
    required this.channelName,
    required this.isPersonalChannel,
    required this.senderAlias,
    required this.senderFingerprint,
    required this.isClipboard,
    required this.text,
    required this.createdAt,
    required this.outgoing,
    required this.offlineReplayed,
    required this.isRead,
  });
}
