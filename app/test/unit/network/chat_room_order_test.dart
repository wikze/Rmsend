import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:test/test.dart';

class _TestRoom {
  final String id;
  final bool isLan;
  final bool isPersonal;

  const _TestRoom(this.id, {this.isLan = false, this.isPersonal = false});
}

void main() {
  List<String> sortIds(List<_TestRoom> rooms, List<String> savedOrder) {
    return sortChatRooms<_TestRoom>(
      rooms: rooms,
      idOf: (r) => r.id,
      isLanOf: (r) => r.isLan,
      isPersonalOf: (r) => r.isPersonal,
      savedOrder: savedOrder,
    ).map((r) => r.id).toList();
  }

  group('sortChatRooms', () {
    const sampleRooms = [
      _TestRoom('shared-1'),
      _TestRoom('personal-1', isPersonal: true),
      _TestRoom('shared-2'),
      _TestRoom('lan', isLan: true),
      _TestRoom('personal-2', isPersonal: true),
    ];

    test('places LAN first, then personal channels, then shared channels by default', () {
      expect(sortIds(sampleRooms, const []), ['lan', 'personal-1', 'personal-2', 'shared-1', 'shared-2']);
    });

    test('applies custom saved order', () {
      expect(
        sortIds(sampleRooms, ['personal-2', 'shared-2', 'lan', 'personal-1', 'shared-1']),
        ['personal-2', 'shared-2', 'lan', 'personal-1', 'shared-1'],
      );
    });

    test('ignores stale IDs and appends new rooms in default tier order', () {
      expect(
        sortIds(sampleRooms, ['deleted-room', 'personal-1', 'shared-1']),
        ['personal-1', 'shared-1', 'lan', 'personal-2', 'shared-2'],
      );
    });
  });
}
