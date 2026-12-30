import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/provider/control_plane/channel_sync_merge.dart';
import 'package:localsend_app/provider/control_plane/control_plane_client.dart';
import 'package:test/test.dart';

void main() {
  const profileId = 'prof-1';
  const serverUrl = 'wss://sync.example.com/rmsend/v1/ws';
  const serverToken = 'srv-master-token';

  ChannelConfig legacyChannel({
    String id = 'local-uuid-1',
    String channelId = 'room-a',
    String name = 'Local Old Name',
    String password = 'old-pwd',
    bool enabled = false,
    bool isPersonal = true,
    String? serverProfileId = profileId,
    String chServerUrl = serverUrl,
    String chServerToken = 'legacy-tok',
    String transport = 'ws',
    bool serverManaged = false,
  }) {
    return ChannelConfig(
      id: id,
      name: name,
      serverUrl: chServerUrl,
      channelId: channelId,
      password: password,
      serverToken: chServerToken,
      enabled: enabled,
      isPersonal: isPersonal,
      stunServers: const ['stun:custom:3478'],
      turnUrl: 'turn:custom:3478',
      turnUsername: 'u',
      turnCredential: 't',
      serverProfileId: serverProfileId,
      revision: 1,
      keyVersion: 1,
      serverManaged: serverManaged,
      transport: transport,
    );
  }

  group('managedChannelLocalId', () {
    test('builds deterministic srv_<profile>_<channel> id', () {
      expect(managedChannelLocalId('p1', 'c9'), 'srv_p1_c9');
    });
  });

  group('mergeFullSnapshot', () {
    test('adopts legacy channel by serverProfileId, keeps local id/enabled/isPersonal and overwrites server fields', () {
      final local = legacyChannel(enabled: false, isPersonal: true);
      final remote = RemoteChannel(channelId: 'room-a', name: 'Remote Name', password: 'new-pwd', revision: 6, keyVersion: 2);

      final res = mergeFullSnapshot(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [local],
        remoteChannels: [remote],
        tombstoneChannelIds: const [],
      );

      expect(res.channels, hasLength(1));
      final merged = res.channels.single;
      expect(merged.id, 'local-uuid-1', reason: 'adopting legacy row must preserve local id so chat history is not lost');
      expect(merged.serverManaged, isTrue);
      expect(merged.serverProfileId, profileId);
      expect(merged.name, 'Remote Name');
      expect(merged.password, 'new-pwd');
      expect(merged.revision, 6);
      expect(merged.keyVersion, 2);
      expect(merged.enabled, isFalse, reason: 'local enabled preference is preserved');
      expect(merged.isPersonal, isTrue, reason: 'local isPersonal preference is preserved');
      expect(merged.stunServers, ['stun:custom:3478']);
      expect(merged.turnUrl, 'turn:custom:3478');
      expect(merged.serverToken, serverToken);
      expect(merged.serverUrl, serverUrl);
      expect(res.deletedChannelIds, isEmpty);
    });

    test('adopts legacy channel matched by normalized serverUrl even without serverProfileId', () {
      final explicitPort = legacyChannel(
        id: 'explicit-port-row',
        serverProfileId: null,
        chServerUrl: 'wss://SYNC.example.com:443/rmsend/v1/ws/',
      );
      // normalizeServerUrl keeps explicit port, so `:443` differs from default-port URL.
      final localNoPort = legacyChannel(
        id: 'legacy-url-match',
        serverProfileId: null,
        chServerUrl: 'wss://SYNC.example.com/rmsend/v1/ws/',
      );
      final remote = RemoteChannel(channelId: 'room-a', name: 'R', password: 'p');
      final res = mergeFullSnapshot(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [explicitPort, localNoPort],
        remoteChannels: [remote],
        tombstoneChannelIds: const [],
      );
      expect(res.channels, hasLength(2));
      final adopted = res.channels.where((c) => c.serverManaged).toList();
      expect(adopted, hasLength(1));
      expect(adopted.single.id, 'legacy-url-match');
      expect(res.channels.any((c) => c.id == 'explicit-port-row' && !c.serverManaged), isTrue);
    });

    test('does not adopt guest ticket token (tkt_) channels or other servers channels; leaves unmatched legacy intact', () {
      final ticketCh = legacyChannel(id: 'ticket', channelId: 'room-a', chServerToken: 'tkt_guest_ticket');
      final otherServer = legacyChannel(id: 'other-srv', channelId: 'room-x', chServerUrl: 'wss://other.example.com/ws', serverProfileId: null);
      final remote = RemoteChannel(channelId: 'room-a', name: 'Server A', password: 'pw');

      final res = mergeFullSnapshot(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [ticketCh, otherServer],
        remoteChannels: [remote],
        tombstoneChannelIds: const [],
      );

      expect(res.channels, hasLength(3));
      final ids = res.channels.map((c) => c.id).toSet();
      expect(ids, containsAll(['ticket', 'other-srv', 'srv_${profileId}_room-a']));
      final managed = res.channels.singleWhere((c) => c.serverManaged);
      expect(managed.id, 'srv_${profileId}_room-a');
      expect(ticketCh.serverManaged, isFalse);
    });

    test('unmatched legacy channel on the same server is preserved in others', () {
      final matched = legacyChannel(id: 'm-local', channelId: 'room-a');
      final unmatched = legacyChannel(id: 'local-only-room', channelId: 'local-only');
      final res = mergeFullSnapshot(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [matched, unmatched],
        remoteChannels: [const RemoteChannel(channelId: 'room-a', name: 'Server A', password: 'pw')],
        tombstoneChannelIds: const [],
      );
      expect(res.channels, hasLength(2));
      final kept = res.channels.singleWhere((c) => c.id == 'local-only-room');
      expect(kept.serverManaged, isFalse);
      expect(kept.channelId, 'local-only');
      expect(res.channels.any((c) => c.id == 'm-local' && c.serverManaged), isTrue);
    });

    test('password rotation overwrites password/keyVersion while preserving id', () {
      final managedLocal = legacyChannel(id: 'managed-existing', password: 'old-pwd', serverManaged: true);
      final remote = RemoteChannel(channelId: 'room-a', name: 'Local Old Name', password: 'rotated-pwd-2', keyVersion: 3, revision: 10);

      final res = mergeFullSnapshot(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [managedLocal],
        remoteChannels: [remote],
        tombstoneChannelIds: const [],
      );
      expect(res.channels.single.id, 'managed-existing');
      expect(res.channels.single.password, 'rotated-pwd-2');
      expect(res.channels.single.keyVersion, 3);
      expect(res.channels.single.revision, 10);
    });

    test('tombstones, deletedAt remote entries, and previouslyDeletedIds all prevent resurrection', () {
      final existingDeleted = legacyChannel(id: 'm1', channelId: 'ch-tomb', serverManaged: true);
      final prevDeletedLocal = legacyChannel(id: 'm2', channelId: 'ch-prev', serverManaged: true);
      final remoteChannels = [
        RemoteChannel(channelId: 'ch-tomb', name: 'Still Sent Active', password: 'x', revision: 4),
        RemoteChannel(channelId: 'ch-delattr', name: 'Has deletedAt', password: 'x', deletedAt: 12345, revision: 5),
        RemoteChannel(channelId: 'ch-prev', name: 'Prev Deleted', password: 'x', revision: 6),
        RemoteChannel(channelId: 'ch-alive', name: 'Alive', password: 'ok', revision: 7),
      ];

      final res = mergeFullSnapshot(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [existingDeleted, prevDeletedLocal],
        remoteChannels: remoteChannels,
        tombstoneChannelIds: const ['ch-tomb', 'ch-tomb-list-only'],
        previouslyDeletedIds: const {'ch-prev'},
      );

      expect(res.channels.map((c) => c.channelId).toList(), ['ch-alive']);
      expect(res.deletedChannelIds, {'ch-tomb', 'ch-tomb-list-only', 'ch-delattr', 'ch-prev'});

      // Subsequent full snapshot with previouslyDeletedIds from prior result still does not pull them back
      // even when server sends them as active remoteChannels.
      final second = mergeFullSnapshot(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: res.channels,
        remoteChannels: remoteChannels,
        tombstoneChannelIds: const [],
        previouslyDeletedIds: res.deletedChannelIds,
      );
      expect(second.channels.map((c) => c.channelId).toList(), ['ch-alive']);
    });

    test('duplicate managed local rows for same channelId collapse to one', () {
      final a = legacyChannel(id: 'dup1', channelId: 'dup', serverManaged: true);
      final b = legacyChannel(id: 'dup2', channelId: 'dup', serverManaged: true);
      final res = mergeFullSnapshot(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [a, b],
        remoteChannels: [const RemoteChannel(channelId: 'dup', name: 'Dup', password: 'p')],
        tombstoneChannelIds: const [],
      );
      expect(res.channels.where((c) => c.channelId == 'dup'), hasLength(1));
    });
  });

  group('mergeIncrementalEvents', () {
    test('applies created / updated (preserving password when omitted) / deleted in order', () {
      final legacy = legacyChannel(password: 'keep-me-pwd');
      final events = [
        const SyncEvent(
          seq: 1,
          revision: 2,
          op: 'channel.created',
          channelId: 'room-b',
          payload: {'name': 'Created B', 'password': 'b-pwd', 'keyVersion': 1},
        ),
        const SyncEvent(
          seq: 2,
          revision: 3,
          op: 'channel.updated',
          channelId: 'room-a',
          payload: {'name': 'Updated A'},
        ),
        const SyncEvent(
          seq: 3,
          revision: 4,
          op: 'channel.updated',
          channelId: 'room-b',
          payload: {'name': 'Created B Renamed', 'password': ''},
        ),
        const SyncEvent(seq: 4, revision: 5, op: 'channel.deleted', channelId: 'room-b', payload: {}),
        const SyncEvent(seq: 5, revision: 6, op: 'server.entry', channelId: null, payload: {'entryUrl': 'https://other.example.com'}),
      ];

      final res = mergeIncrementalEvents(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [legacy],
        events: events,
      );

      // room-b created at seq 1, renamed keeping b-pwd at seq 3, then deleted at seq 4.
      expect(res.channels, hasLength(1));
      final a = res.channels.single;
      expect(a.channelId, 'room-a');
      expect(a.id, 'local-uuid-1');
      expect(a.name, 'Updated A');
      expect(a.password, 'keep-me-pwd', reason: 'payload without password keeps local password');
      expect(a.revision, 3);
      expect(a.serverManaged, isTrue);
      expect(res.deletedChannelIds, {'room-b'});

      // server.entry only event leaves channel list unchanged in values
      final serverEntryOnly = mergeIncrementalEvents(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [legacy],
        events: const [
          SyncEvent(seq: 6, revision: 7, op: 'server.entry', payload: {'entryUrl': 'https://new'}),
        ],
      );
      expect(serverEntryOnly.channels, hasLength(1));
      expect(serverEntryOnly.channels.single.id, legacy.id);
      expect(serverEntryOnly.channels.single.serverManaged, isFalse);
      expect(serverEntryOnly.deletedChannelIds, isEmpty);
    });

    test('incremental delete then full merge with previouslyDeletedIds prevents resurrection; later channel.created explicitly un-deletes', () {
      final managed = legacyChannel(id: 'm-del', channelId: 'room-z', serverManaged: true);
      final delRes = mergeIncrementalEvents(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [managed],
        events: const [SyncEvent(seq: 10, revision: 10, op: 'channel.deleted', channelId: 'room-z', payload: {})],
      );
      expect(delRes.channels, isEmpty);
      expect(delRes.deletedChannelIds, {'room-z'});

      final fullAfterDelete = mergeFullSnapshot(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: delRes.channels,
        remoteChannels: [const RemoteChannel(channelId: 'room-z', name: 'Zombie', password: 'p', revision: 10)],
        tombstoneChannelIds: const [],
        previouslyDeletedIds: delRes.deletedChannelIds,
      );
      expect(fullAfterDelete.channels, isEmpty, reason: 'previouslyDeletedIds blocks re-pulling deleted channel');

      // Replay of delete -> create in one incremental batch: current code processes events in order,
      // and channel.created removes cid from `deleted` (explicit recreate/un-delete semantics).
      final replay = mergeIncrementalEvents(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [managed],
        events: const [
          SyncEvent(seq: 11, revision: 11, op: 'channel.deleted', channelId: 'room-z', payload: {}),
          SyncEvent(seq: 12, revision: 12, op: 'channel.created', channelId: 'room-z', payload: {'name': 'Recreated Z', 'password': 'new-z'}),
        ],
        previouslyDeletedIds: delRes.deletedChannelIds,
      );
      expect(replay.deletedChannelIds, isNot(contains('room-z')));
      expect(replay.channels, hasLength(1));
      expect(replay.channels.single.name, 'Recreated Z');
      expect(replay.channels.single.password, 'new-z');
      expect(replay.channels.single.revision, 12);

      // Reverse order: create then delete in same batch leaves it deleted.
      final createThenDelete = mergeIncrementalEvents(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: const [],
        events: const [
          SyncEvent(seq: 13, revision: 13, op: 'channel.created', channelId: 'room-z', payload: {'name': 'Z', 'password': 'x'}),
          SyncEvent(seq: 14, revision: 14, op: 'channel.deleted', channelId: 'room-z', payload: {}),
        ],
      );
      expect(createThenDelete.channels, isEmpty);
      expect(createThenDelete.deletedChannelIds, contains('room-z'));
    });

    test('event with payload deletedAt treats channel as deleted and removes managed row', () {
      final managed = legacyChannel(id: 'm-soft', channelId: 'room-s', serverManaged: true);
      final res = mergeIncrementalEvents(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [managed],
        events: const [
          SyncEvent(seq: 20, revision: 20, op: 'channel.updated', channelId: 'room-s', payload: {'name': 'Soft deleted', 'deletedAt': 1700000000}),
        ],
      );
      expect(res.channels, isEmpty);
      expect(res.deletedChannelIds, {'room-s'});
    });

    test('incremental update adopts matching legacy channel preserving its local id', () {
      final legacy = legacyChannel(id: 'legacy-inc-id', password: 'legacy-pw');
      final res = mergeIncrementalEvents(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [legacy],
        events: const [
          SyncEvent(seq: 30, revision: 30, op: 'channel.updated', channelId: 'room-a', payload: {'name': 'Inc Name'}),
        ],
      );
      expect(res.channels, hasLength(1));
      expect(res.channels.single.id, 'legacy-inc-id');
      expect(res.channels.single.password, 'legacy-pw');
      expect(res.channels.single.serverManaged, isTrue);
    });
  });

  group('imported serverManaged channel takeover', () {
    test('full snapshot adopts an imported serverManaged channel by channelId and keeps its local id', () {
      final imported = legacyChannel(
        id: 'imported-1',
        channelId: 'room-imp',
        serverProfileId: null,
        serverManaged: true,
        chServerToken: 'link-token',
        name: 'Imported old name',
        password: 'import-pw',
      );
      const remote = RemoteChannel(
        channelId: 'room-imp',
        name: 'Server Name',
        password: 'server-pw',
        revision: 9,
        keyVersion: 2,
      );
      final res = mergeFullSnapshot(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [imported],
        remoteChannels: const [remote],
        tombstoneChannelIds: const [],
      );
      expect(res.channels, hasLength(1));
      final merged = res.channels.single;
      expect(merged.id, 'imported-1');
      expect(merged.serverManaged, isTrue);
      expect(merged.serverProfileId, profileId);
      expect(merged.name, 'Server Name');
      expect(merged.password, 'server-pw');
      expect(merged.serverToken, serverToken);
      expect(merged.revision, 9);
      expect(merged.keyVersion, 2);
    });

    test('unmatched imported serverManaged channels are preserved (not dropped and not duplicated)', () {
      final imported = legacyChannel(
        id: 'imported-1',
        channelId: 'room-imp',
        serverProfileId: null,
        serverManaged: true,
      );
      final unmatched = legacyChannel(
        id: 'imported-other',
        channelId: 'room-other',
        serverProfileId: null,
        serverManaged: true,
      );
      const remote = RemoteChannel(channelId: 'room-imp', name: 'Server Name', password: 'p');
      final res = mergeFullSnapshot(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [imported, unmatched],
        remoteChannels: const [remote],
        tombstoneChannelIds: const [],
      );
      expect(res.channels, hasLength(2));
      expect(res.channels.map((c) => c.id).toSet(), {'imported-1', 'imported-other'});
      final keptOther = res.channels.singleWhere((c) => c.id == 'imported-other');
      expect(keptOther.serverManaged, isTrue);
      expect(keptOther.serverProfileId, isNull);
    });

    test('does not adopt an imported serverManaged channel from another server', () {
      final otherServer = legacyChannel(
        id: 'other-server-import',
        channelId: 'room-imp',
        serverProfileId: null,
        serverManaged: true,
        chServerUrl: 'wss://other.example.com/rmsend/v1/ws',
      );
      const remote = RemoteChannel(channelId: 'room-imp', name: 'Server Name', password: 'p');
      final res = mergeFullSnapshot(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [otherServer],
        remoteChannels: const [remote],
        tombstoneChannelIds: const [],
      );
      expect(res.channels, hasLength(2));
      final untouched = res.channels.singleWhere((c) => c.id == 'other-server-import');
      expect(untouched.serverProfileId, isNull);
      expect(untouched.channelId, 'room-imp');
      final created = res.channels.singleWhere((c) => c.id == 'srv_${profileId}_room-imp');
      expect(created.serverManaged, isTrue);
    });

    test('does not adopt an imported serverManaged channel with a different channelId', () {
      final otherChannel = legacyChannel(
        id: 'other-channel-import',
        channelId: 'room-other',
        serverProfileId: null,
        serverManaged: true,
      );
      const remote = RemoteChannel(channelId: 'room-imp', name: 'Server Name', password: 'p');
      final res = mergeFullSnapshot(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [otherChannel],
        remoteChannels: const [remote],
        tombstoneChannelIds: const [],
      );
      expect(res.channels, hasLength(2));
      final untouched = res.channels.singleWhere((c) => c.id == 'other-channel-import');
      expect(untouched.serverProfileId, isNull);
      expect(res.channels.any((c) => c.id == 'srv_${profileId}_room-imp'), isTrue);
    });

    test('an already-attached imported channel (serverProfileId written by attach) is not duplicated', () {
      final attached = legacyChannel(
        id: 'imported-1',
        channelId: 'room-imp',
        serverProfileId: profileId,
        serverManaged: true,
      );
      const remote = RemoteChannel(channelId: 'room-imp', name: 'Server Name', password: 'p');
      final res = mergeFullSnapshot(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [attached],
        remoteChannels: const [remote],
        tombstoneChannelIds: const [],
      );
      expect(res.channels, hasLength(1));
      expect(res.channels.single.id, 'imported-1');
    });

    test('incremental channel.updated adopts an imported serverManaged channel in place', () {
      final imported = legacyChannel(
        id: 'imported-inc',
        channelId: 'room-imp',
        serverProfileId: null,
        serverManaged: true,
        password: 'import-pw',
      );
      final res = mergeIncrementalEvents(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [imported],
        events: const [
          SyncEvent(
            seq: 40,
            revision: 40,
            op: 'channel.updated',
            channelId: 'room-imp',
            payload: {'name': 'Renamed', 'password': 'new-pw'},
          ),
        ],
      );
      expect(res.channels, hasLength(1));
      expect(res.channels.single.id, 'imported-inc');
      expect(res.channels.single.serverProfileId, profileId);
      expect(res.channels.single.name, 'Renamed');
      expect(res.channels.single.password, 'new-pw');
    });

    test('incremental channel.updated does not adopt an imported managed channel from another server', () {
      final otherServer = legacyChannel(
        id: 'other-server-import',
        channelId: 'room-imp',
        serverProfileId: null,
        serverManaged: true,
        chServerUrl: 'wss://other.example.com/rmsend/v1/ws',
      );
      final res = mergeIncrementalEvents(
        profileId: profileId,
        serverUrl: serverUrl,
        serverToken: serverToken,
        localChannels: [otherServer],
        events: const [
          SyncEvent(
            seq: 41,
            revision: 41,
            op: 'channel.updated',
            channelId: 'room-imp',
            payload: {'name': 'Remote Name', 'password': 'p'},
          ),
        ],
      );
      expect(res.channels, hasLength(2));
      expect(res.channels.where((c) => c.id == 'other-server-import').single.serverProfileId, isNull);
      expect(res.channels.any((c) => c.id == 'srv_${profileId}_room-imp'), isTrue);
    });
  });
}
