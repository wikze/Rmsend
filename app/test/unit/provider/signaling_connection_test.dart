import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeConnection extends Fake implements LsSignalingConnection {}

class _TestSignalingService extends SignalingService {
  _TestSignalingService({required super.persistence, required super.ref});

  @override
  SignalingState init() {
    return const SignalingState(statuses: {}, connections: {}, channelE2eKeys: {}, webrtcPrivateKey: null);
  }
}

class _SeedSignalingState extends ReduxAction<SignalingService, SignalingState> {
  final SignalingState next;

  _SeedSignalingState(this.next);

  @override
  SignalingState reduce() => next;
}

SignalingState _state({
  Map<String, LsSignalingConnection> connections = const {},
  ChannelConnectionPhase phase = ChannelConnectionPhase.connected,
}) {
  return SignalingState(
    statuses: {for (final id in connections.keys) id: ChannelConnectionStatus(phase: phase)},
    connections: connections,
    channelE2eKeys: const {},
    webrtcPrivateKey: null,
  );
}

void main() {
  late RefenaContainer container;

  Future<void> createContainer() async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final persistence = PersistenceService.forTesting(prefs);
    container = RefenaContainer(
      overrides: [
        persistenceProvider.overrideWithValue(persistence),
        signalingProvider.overrideWithNotifier((ref) => _TestSignalingService(persistence: persistence, ref: ref)),
      ],
    );
    addTearDown(container.disposeContainer);
  }

  void seed(SignalingState state) {
    container.redux(signalingProvider).dispatch(_SeedSignalingState(state));
  }

  group('sendViaCurrentSignalingConnection', () {
    setUp(createContainer);

    test('waits for a connected connection and uses it at send time', () async {
      const id = 'channel-a';
      final connection = _FakeConnection();
      seed(const SignalingState(statuses: {}, connections: {}, channelE2eKeys: {}, webrtcPrivateKey: null));

      final sent = <LsSignalingConnection>[];
      final pending = sendViaCurrentSignalingConnection<String>(
        container,
        id,
        (connection) async {
          sent.add(connection);
          return 'sent';
        },
        timeout: const Duration(seconds: 1),
        pollInterval: const Duration(milliseconds: 5),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(sent, isEmpty);

      seed(_state(connections: {id: connection}, phase: ChannelConnectionPhase.connecting));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(sent, isEmpty, reason: 'a connection object is only usable once its phase is connected');

      seed(_state(connections: {id: connection}));
      expect(await pending, 'sent');
      expect(sent, [same(connection)]);
    });

    test('does not retry the failed object and succeeds on a fresh connection', () async {
      const id = 'channel-a';
      final oldConnection = _FakeConnection();
      final newConnection = _FakeConnection();
      seed(_state(connections: {id: oldConnection}));

      final attempts = <LsSignalingConnection>[];
      final pending = sendViaCurrentSignalingConnection<LsSignalingConnection>(
        container,
        id,
        (connection) async {
          attempts.add(connection);
          if (identical(connection, oldConnection)) {
            throw StateError('channel closed');
          }
          return connection;
        },
        timeout: const Duration(seconds: 1),
        pollInterval: const Duration(milliseconds: 5),
      );

      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(attempts, [same(oldConnection)]);
      // The old connection is still in the state and still marked connected,
      // but it must never be retried: the helper waits for a new object.
      expect(identical(container.read(signalingProvider).connections[id], oldConnection), isTrue);

      seed(_state(connections: {id: newConnection}));
      expect(await pending, same(newConnection));
      expect(attempts, [same(oldConnection), same(newConnection)]);
    });

    test('timeout produces a readable retry message', () async {
      seed(const SignalingState(statuses: {}, connections: {}, channelE2eKeys: {}, webrtcPrivateKey: null));
      final pending = sendViaCurrentSignalingConnection<void>(
        container,
        'channel-a',
        (connection) async {},
        timeout: const Duration(milliseconds: 60),
        pollInterval: const Duration(milliseconds: 5),
      );
      await expectLater(
        pending,
        throwsA(isA<SignalingConnectionUnavailableException>().having((e) => e.message, 'message', '网络重连失败，请重试')),
      );
    });

    test('cancellation aborts the wait immediately', () async {
      seed(const SignalingState(statuses: {}, connections: {}, channelE2eKeys: {}, webrtcPrivateKey: null));
      await expectLater(
        sendViaCurrentSignalingConnection<void>(
          container,
          'channel-a',
          (connection) async {},
          isCancelled: () => true,
        ),
        throwsA(isA<SignalingConnectionWaitCancelled>()),
      );
    });
  });

  group('connection generation cleanup', () {
    setUp(createContainer);

    test('a stale removal cannot clear a newer connection', () async {
      const id = 'channel-a';
      final oldConnection = _FakeConnection();
      final newConnection = _FakeConnection();
      seed(_state(connections: {id: newConnection}));

      container
          .redux(signalingProvider)
          .dispatch(
            RemoveSignalingConnectionAction(channelConfigId: id, expectedConnection: oldConnection),
          );
      expect(container.read(signalingProvider).connections[id], same(newConnection));

      container
          .redux(signalingProvider)
          .dispatch(
            RemoveSignalingConnectionAction(channelConfigId: id, expectedConnection: newConnection),
          );
      expect(container.read(signalingProvider).connections[id], isNull);
    });
  });

  test('resume reconnect check only considers enabled channels that are not connected', () {
    final connection = _FakeConnection();
    const enabled = ChannelConfig(id: 'a', name: 'A', serverUrl: 'ws://example/a', channelId: 'a');
    const disabled = ChannelConfig(id: 'b', name: 'B', serverUrl: 'ws://example/b', channelId: 'b', enabled: false);

    expect(
      signalingNeedsReconnectAfterResume(const SignalingState(statuses: {}, connections: {}, channelE2eKeys: {}, webrtcPrivateKey: null), [disabled]),
      isFalse,
    );
    expect(signalingNeedsReconnectAfterResume(_state(connections: {'a': connection}), [enabled]), isFalse);
    expect(signalingNeedsReconnectAfterResume(_state(connections: {'a': connection}, phase: ChannelConnectionPhase.connecting), [enabled]), isTrue);
    expect(
      signalingNeedsReconnectAfterResume(
        const SignalingState(
          statuses: {'a': ChannelConnectionStatus(phase: ChannelConnectionPhase.connected)},
          connections: {},
          channelE2eKeys: {},
          webrtcPrivateKey: null,
        ),
        [enabled],
      ),
      isTrue,
    );
  });
}
