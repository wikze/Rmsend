import 'package:localsend_app/model/persistence/channel_text_message.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:mockito/mockito.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:test/test.dart';

class _FakePersistenceService extends Fake implements PersistenceService {
  @override
  bool isAutoClipboardSyncEnabled() => true;

  @override
  bool isAutoCopyIncomingClipboard() => true;
}

ChannelTextMessage _msg({
  required String id,
  required bool isClipboard,
  required bool isPersonalChannel,
  bool outgoing = false,
  bool isRead = false,
}) {
  return ChannelTextMessage(
    id: id,
    channelConfigId: 'ch-1',
    channelName: isPersonalChannel ? 'Home' : 'Friend',
    isPersonalChannel: isPersonalChannel,
    senderAlias: 'PC',
    senderFingerprint: 'FP-PC',
    isClipboard: isClipboard,
    text: 'sample-$id',
    createdAt: DateTime.utc(2026, 12, 27, 12, 0),
    outgoing: outgoing,
    offlineReplayed: false,
    isRead: isRead,
  );
}

void main() {
  RefenaContainer createContainer() {
    return RefenaContainer(
      overrides: [
        persistenceProvider.overrideWithValue(_FakePersistenceService()),
      ],
    );
  }

  test('deduplicates messages and tracks unread count', () {
    final container = createContainer();
    container.redux(channelMessagesProvider).dispatch(AddChannelTextMessageAction(_msg(id: 'm1', isClipboard: false, isPersonalChannel: false)));
    container.redux(channelMessagesProvider).dispatch(AddChannelTextMessageAction(_msg(id: 'm1', isClipboard: false, isPersonalChannel: false)));
    container
        .redux(channelMessagesProvider)
        .dispatch(AddChannelTextMessageAction(_msg(id: 'm2', isClipboard: false, isPersonalChannel: true, outgoing: true, isRead: true)));

    final s1 = container.read(channelMessagesProvider);
    expect(s1.messages.length, 2);
    expect(s1.unreadCount, 1);

    container.redux(channelMessagesProvider).dispatch(MarkAllChannelMessagesReadAction());
    expect(container.read(channelMessagesProvider).unreadCount, 0);

    container.redux(channelMessagesProvider).dispatch(ClearChannelMessagesAction());
    expect(container.read(channelMessagesProvider).messages, isEmpty);
  });

  test('strictly rejects clipboard sync messages on shared channels', () {
    final container = createContainer();

    // Shared channel clipboard MUST be dropped.
    container
        .redux(channelMessagesProvider)
        .dispatch(AddChannelTextMessageAction(_msg(id: 'clip-shared', isClipboard: true, isPersonalChannel: false)));
    expect(container.read(channelMessagesProvider).messages, isEmpty);

    // Personal channel clipboard IS accepted.
    container
        .redux(channelMessagesProvider)
        .dispatch(AddChannelTextMessageAction(_msg(id: 'clip-personal', isClipboard: true, isPersonalChannel: true)));
    expect(container.read(channelMessagesProvider).messages.length, 1);
    expect(container.read(channelMessagesProvider).messages.first.id, 'clip-personal');
  });
}
