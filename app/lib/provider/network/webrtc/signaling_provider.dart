import 'dart:async';

import 'package:collection/collection.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dart_mappable/dart_mappable.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/persistence/channel_text_message.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/control_plane/device_identity_service.dart';
import 'package:localsend_app/provider/device_info_provider.dart';
import 'package:localsend_app/provider/favorites_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/provider/network/webrtc/clipboard_sync_service.dart';
import 'package:localsend_app/provider/network/webrtc/file_fallback_service.dart';
import 'package:localsend_app/provider/network/webrtc/webrtc_receiver.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/security_provider.dart';
import 'package:localsend_app/provider/server_profiles_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart';
import 'package:localsend_app/util/native/platform_check.dart';
import 'package:localsend_isolates/constants.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/rust/api/cancel.dart' as rust_cancel;
import 'package:localsend_isolates/rust/api/crypto.dart' as crypto;
import 'package:localsend_isolates/rust/api/model.dart' as rust;
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:logging/logging.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';

part 'signaling_provider.mapper.dart';

final _logger = Logger('Signaling');

/// WebRTC multi-channel signaling is enabled.
/// Connections are only opened when the user configures and enables a channel.
const webRTCEnabled = true;

@MappableEnum()
enum ChannelConnectionPhase {
  disconnected,
  connecting,
  connected,
  authFailed,
  error,
}

/// Raised when a control frame could not be delivered because no fresh
/// signaling connection became available in time. Its text is safe to show
/// directly in the receiver UI.
class SignalingConnectionUnavailableException implements Exception {
  final String message;

  const SignalingConnectionUnavailableException([this.message = '网络重连失败，请重试']);

  @override
  String toString() => message;
}

/// Thrown when waiting for a connection was deliberately interrupted because
/// the caller cancelled (for example the user closed the receive prompt).
class SignalingConnectionWaitCancelled implements Exception {
  const SignalingConnectionWaitCancelled();

  @override
  String toString() => '已取消';
}

/// Sends one control-frame operation over the *current* signaling connection.
///
/// A connection object captured when an offer arrived becomes unusable after
/// the channel loop reconnects. Instead of reusing it forever, this helper:
///
/// 1. waits until the channel is connected and has a connection object;
/// 2. invokes [send] with that object;
/// 3. if the send fails (for example because the socket was frozen and its
///    Rust channel is already closed), ignores that connection and waits for
///    a *new* connection before retrying.
///
/// It never retries the same failed connection object. A timeout surfaces as
/// [SignalingConnectionUnavailableException] with a readable UI message.
Future<T> sendViaCurrentSignalingConnection<T>(
  Ref ref,
  String channelConfigId,
  Future<T> Function(LsSignalingConnection connection) send, {
  String operation = 'control frame',
  Duration timeout = const Duration(seconds: 10),
  Duration pollInterval = const Duration(milliseconds: 100),
  bool Function()? isCancelled,
}) async {
  final deadline = DateTime.now().add(timeout);
  LsSignalingConnection? failedConnection;
  var failedAttempts = 0;

  while (true) {
    if (isCancelled?.call() ?? false) {
      throw const SignalingConnectionWaitCancelled();
    }

    final signaling = ref.read(signalingProvider);
    final connection = signaling.connections[channelConfigId];
    final isConnected = signaling.statuses[channelConfigId]?.phase == ChannelConnectionPhase.connected;

    if (connection != null && isConnected && !identical(connection, failedConnection)) {
      try {
        final result = await send(connection);
        if (failedAttempts > 0) {
          _logger.info(
            'Signaling $operation succeeded after reconnect on channel=$channelConfigId '
            'connection=#${identityHashCode(connection)} attempts=${failedAttempts + 1}',
          );
        }
        return result;
      } catch (e, st) {
        failedConnection = connection;
        failedAttempts++;
        _logger.warning(
          'Signaling $operation failed on channel=$channelConfigId '
          'connection=#${identityHashCode(connection)} attempt=$failedAttempts; '
          'waiting for a fresh connection',
          e,
          st,
        );
        // If the timeout already elapsed, fall through to the readable error
        // below instead of spinning another loop iteration.
      }
    }

    if (!DateTime.now().isBefore(deadline)) {
      _logger.warning(
        'Signaling $operation timed out on channel=$channelConfigId '
        'failedAttempts=$failedAttempts reconnected=${failedConnection != null}',
      );
      throw const SignalingConnectionUnavailableException();
    }
    await Future<void>.delayed(pollInterval);
  }
}

@MappableClass()
class ChannelConnectionStatus with ChannelConnectionStatusMappable {
  final ChannelConnectionPhase phase;
  final String? errorMessage;
  final int peerCount;

  const ChannelConnectionStatus({
    required this.phase,
    this.errorMessage,
    this.peerCount = 0,
  });
}

@MappableClass()
class SignalingState with SignalingStateMappable {
  /// Connection status keyed by `ChannelConfig.id`.
  final Map<String, ChannelConnectionStatus> statuses;

  /// Active signaling connections keyed by `ChannelConfig.id`.
  final Map<String, LsSignalingConnection> connections;

  /// Derived 32-byte E2E encryption keys keyed by `ChannelConfig.id`.
  final Map<String, List<int>> channelE2eKeys;

  /// Persistent Ed25519 private key (PKCS#8 PEM) used for WebRTC sessions.
  final String? webrtcPrivateKey;

  const SignalingState({
    required this.statuses,
    required this.connections,
    required this.channelE2eKeys,
    required this.webrtcPrivateKey,
  });
}

class _ActiveChannelLoop {
  final String signature;
  final rust_cancel.RsCancellationToken cancelToken;

  _ActiveChannelLoop({
    required this.signature,
    required this.cancelToken,
  });
}

/// A resumed app may still have a non-null connection object whose socket was
/// frozen. Treat a missing connection OR a non-connected phase as needing the
/// debounced reconnect, and only look at enabled channels.
bool signalingNeedsReconnectAfterResume(SignalingState current, Iterable<ChannelConfig> channels) {
  for (final ch in channels) {
    if (!ch.enabled) continue;
    final status = current.statuses[ch.id]?.phase;
    if (current.connections[ch.id] == null || status != ChannelConnectionPhase.connected) {
      return true;
    }
  }
  return false;
}

final signalingProvider = ReduxProvider<SignalingService, SignalingState>(
  (ref) {
    return SignalingService(
      persistence: ref.read(persistenceProvider),
      ref: ref,
    );
  },
);

class SignalingService extends ReduxNotifier<SignalingState> {
  final PersistenceService _persistence;
  final Ref _ref;
  final Map<String, _ActiveChannelLoop> _loops = {};
  DateTime? _lastOfflineToastAt;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  Timer? _reconnectDebounce;
  Set<ConnectivityResult>? _lastConnectivity;

  SignalingService({
    required PersistenceService persistence,
    required Ref ref,
  }) : _persistence = persistence,
       _ref = ref;

  void _ensureConnectivityListener() {
    if (_connectivitySub != null || kIsWeb || checkPlatform([TargetPlatform.windows])) {
      return;
    }
    try {
      _connectivitySub = Connectivity().onConnectivityChanged.listen((results) {
        final current = results.toSet();
        if (_lastConnectivity == null) {
          _lastConnectivity = current;
          return;
        }
        if (setEquals(_lastConnectivity, current)) {
          return;
        }
        _lastConnectivity = current;
        _ref.redux(nearbyDevicesProvider).dispatch(ClearFoundDevicesAction());
        if (current.any((r) => r != ConnectivityResult.none)) {
          _reconnectDebounce?.cancel();
          _reconnectDebounce = Timer(const Duration(milliseconds: 600), () {
            _ref.redux(signalingProvider).dispatch(ReconnectOnNetworkChangeAction());
          });
        }
      });
    } catch (e) {
      _logger.warning('Failed to register connectivity listener for signaling', e);
    }
  }

  /// Called when the app returns to the foreground and after the background
  /// receive service is (re)started. A frozen socket or a missed connectivity
  /// callback can leave a channel disconnected without a new network event;
  /// this gives the existing reconnect loop a nudge after a short debounce.
  void scheduleResumeConnectionCheck() {
    if (!webRTCEnabled) return;
    _reconnectDebounce?.cancel();
    _reconnectDebounce = Timer(const Duration(milliseconds: 600), () {
      final channels = _ref.read(channelsProvider);
      final current = _ref.read(signalingProvider);
      if (!signalingNeedsReconnectAfterResume(current, channels)) return;
      _logger.info('Signaling is not connected after resume; reconnecting enabled channels');
      _ref.redux(signalingProvider).dispatch(ReconnectOnNetworkChangeAction());
    });
  }

  @override
  void dispose() {
    _reconnectDebounce?.cancel();
    _reconnectDebounce = null;
    unawaited(_connectivitySub?.cancel());
    _connectivitySub = null;
    for (final loop in _loops.values) {
      loop.cancelToken.cancel();
    }
    _loops.clear();
    super.dispose();
  }

  @override
  SignalingState init() {
    return SignalingState(
      statuses: const {},
      connections: const {},
      channelE2eKeys: const {},
      webrtcPrivateKey: _persistence.getWebRtcPrivateKey(),
    );
  }
}

/// Initializes and synchronizes signaling connections with persisted channels.
class SetupSignalingConnection extends ReduxAction<SignalingService, SignalingState> with GlobalActions {
  @override
  SignalingState reduce() {
    notifier._ensureConnectivityListener();
    dispatch(SyncSignalingChannelsAction());
    return state;
  }
}

/// Immediately resets active channel loops (except auth failures) when the network interface changes.
class ReconnectOnNetworkChangeAction extends ReduxAction<SignalingService, SignalingState> with GlobalActions {
  @override
  SignalingState reduce() {
    final channels = notifier._ref.read(channelsProvider);
    for (final ch in channels) {
      if (!ch.enabled) {
        continue;
      }
      if (state.statuses[ch.id]?.phase == ChannelConnectionPhase.authFailed) {
        continue;
      }
      final removed = notifier._loops.remove(ch.id);
      removed?.cancelToken.cancel();
    }
    dispatch(SyncSignalingChannelsAction());
    return state;
  }
}

/// Immediately cancels and restarts a single channel loop (e.g. after a transient error or password fix).
class ReconnectChannelAction extends ReduxAction<SignalingService, SignalingState> with GlobalActions {
  final String channelConfigId;

  ReconnectChannelAction(this.channelConfigId);

  @override
  SignalingState reduce() {
    final removed = notifier._loops.remove(channelConfigId);
    removed?.cancelToken.cancel();
    dispatch(SyncSignalingChannelsAction());
    return state;
  }
}

/// Broadcasts the current local device info (alias, model, type) to all connected signaling channels.
class UpdateSignalingInfoAction extends AsyncReduxAction<SignalingService, SignalingState> {
  @override
  Future<SignalingState> reduce() async {
    final connections = state.connections.values.toList();
    if (connections.isEmpty) {
      return state;
    }
    final ref = notifier._ref;
    final settings = ref.read(settingsProvider);
    final deviceInfo = ref.read(deviceInfoProvider);
    final ownFingerprint = ref.read(securityProvider).certificateHash;
    final info = ClientInfoWithoutId(
      alias: settings.alias,
      version: protocolVersion,
      deviceModel: deviceInfo.deviceModel,
      deviceType: deviceInfo.deviceType.toRustDeviceType(),
      token: ownFingerprint,
    );
    for (final conn in connections) {
      try {
        await conn.updateInfo(info: info);
      } catch (e) {
        _logger.warning('Failed to update signaling peer info', e);
      }
    }
    return state;
  }
}

/// Reconciles running channel loops with the current [channelsProvider] list.
class SyncSignalingChannelsAction extends ReduxAction<SignalingService, SignalingState> with GlobalActions {
  @override
  SignalingState reduce() {
    final channels = notifier._ref.read(channelsProvider);
    final loops = notifier._loops;
    final desired = <String, ChannelConfig>{
      for (final ch in channels)
        if (ch.enabled) ch.id: ch,
    };

    final nextStatuses = Map<String, ChannelConnectionStatus>.from(state.statuses);
    final nextConnections = Map<String, LsSignalingConnection>.from(state.connections);
    final nextE2eKeys = Map<String, List<int>>.from(state.channelE2eKeys);

    // Cancel removed, disabled, or changed channels.
    for (final existingId in loops.keys.toList()) {
      final config = desired[existingId];
      if (config == null || loops[existingId]!.signature != config.connectionSignature) {
        final removed = loops.remove(existingId)!;
        removed.cancelToken.cancel();
        nextConnections.remove(existingId);
        nextE2eKeys.remove(existingId);
        if (config == null) {
          nextStatuses[existingId] = const ChannelConnectionStatus(phase: ChannelConnectionPhase.disconnected);
        }
        notifier._ref.redux(nearbyDevicesProvider).dispatch(UnregisterChannelSignalingDevicesAction(existingId));
      }
    }

    // Remove status entries for deleted channels.
    final allIds = channels.map((e) => e.id).toSet();
    nextStatuses.removeWhere((id, _) => !allIds.contains(id));

    // Mark disabled channels disconnected.
    for (final ch in channels) {
      if (!ch.enabled) {
        nextStatuses[ch.id] = const ChannelConnectionStatus(phase: ChannelConnectionPhase.disconnected);
      }
    }

    // Start loops for newly enabled or changed channels.
    for (final config in desired.values) {
      if (loops.containsKey(config.id)) {
        continue;
      }
      final cancelToken = rust_cancel.createCancellationToken();
      loops[config.id] = _ActiveChannelLoop(
        signature: config.connectionSignature,
        cancelToken: cancelToken,
      );
      // A new loop invalidates the connection snapshot of the previous one.
      // Removing it here also closes the tiny window where a reconnected loop
      // coexists with a stale connection still held in the state map.
      nextConnections.remove(config.id);
      nextStatuses[config.id] = const ChannelConnectionStatus(phase: ChannelConnectionPhase.connecting);
      // ignore: discarded_futures
      global.dispatchAsync(_RunChannelLoopAction(config: config, cancelToken: cancelToken));
    }

    return state.copyWith(
      statuses: nextStatuses,
      connections: nextConnections,
      channelE2eKeys: nextE2eKeys,
    );
  }
}

class _RunChannelLoopAction extends AsyncGlobalAction {
  final ChannelConfig config;
  final rust_cancel.RsCancellationToken cancelToken;

  _RunChannelLoopAction({
    required this.config,
    required this.cancelToken,
  });

  static const _backoffSeconds = [1, 3, 6, 15, 30];

  bool _isCurrentLoop(SignalingService service) {
    final active = service._loops[config.id];
    return active != null && identical(active.cancelToken, cancelToken);
  }

  @override
  Future<void> reduce() async {
    final signalingService = ref.notifier(signalingProvider);

    // Ensure a persistent Ed25519 key exists for WebRTC identity.
    bool looksLikePem(String? k) => k != null && k.contains('BEGIN PRIVATE KEY') && k.contains('END PRIVATE KEY');

    var privateKey = ref.read(signalingProvider).webrtcPrivateKey ?? signalingService._persistence.getWebRtcPrivateKey();
    if (!looksLikePem(privateKey)) {
      final keyPair = await crypto.generateKeyPair();
      privateKey = keyPair.privateKey;
      await signalingService._persistence.setWebRtcPrivateKey(privateKey);
    }
    var activePrivateKey = privateKey!;
    if (_isCurrentLoop(signalingService)) {
      ref.redux(signalingProvider).dispatch(_SetWebRtcKeyAction(activePrivateKey));
    } else {
      return;
    }

    if (config.transport == 'mqtt' && config.password.isEmpty) {
      ref
          .redux(signalingProvider)
          .dispatch(
            _SetChannelStatusAction(
              channelConfigId: config.id,
              status: const ChannelConnectionStatus(
                phase: ChannelConnectionPhase.authFailed,
                errorMessage: '免服务器模式必须设置频道密码以保障端到端加密',
              ),
            ),
          );
      return;
    }

    // Derive channel auth token & E2E encryption key off the main thread if password is set.
    ChannelAuth? channelAuth;
    if (config.password.isNotEmpty) {
      final derived = await crypto.deriveChannelKeys(
        channelId: config.channelId.trim(),
        password: config.password,
      );
      channelAuth = ChannelAuth(
        channelId: config.channelId.trim(),
        authToken: derived.authToken,
        serverToken: config.serverToken.trim().isNotEmpty ? config.serverToken.trim() : null,
      );
      if (_isCurrentLoop(signalingService)) {
        ref.redux(signalingProvider).dispatch(_SetChannelE2eKeyAction(channelConfigId: config.id, e2eKey: derived.e2EKey));
      }
    } else {
      channelAuth = ChannelAuth(
        channelId: config.channelId.trim(),
        authToken: null,
        serverToken: config.serverToken.trim().isNotEmpty ? config.serverToken.trim() : null,
      );
    }

    var attempt = 0;
    var regeneratedKey = false;
    while (_isCurrentLoop(signalingService)) {
      final settings = ref.read(settingsProvider);
      final deviceInfo = ref.read(deviceInfoProvider);
      final ownFingerprint = ref.read(securityProvider).certificateHash;
      final peerIds = <String>{};

      ref
          .redux(signalingProvider)
          .dispatch(
            _SetChannelStatusAction(
              channelConfigId: config.id,
              status: const ChannelConnectionStatus(phase: ChannelConnectionPhase.connecting),
            ),
          );

      LsSignalingConnection? connection;
      String? lastError;

      final info = ProposingClientInfo(
        alias: settings.alias,
        version: protocolVersion,
        deviceModel: deviceInfo.deviceModel,
        deviceType: deviceInfo.deviceType.toRustDeviceType(),
        token: ownFingerprint,
      );

      void onConn(LsSignalingConnection c) {
        connection = c;
        if (_isCurrentLoop(signalingService)) {
          ref
              .redux(signalingProvider)
              .dispatch(
                _SetConnectionAction(
                  channelConfigId: config.id,
                  connection: c,
                ),
              );
        }
      }

      Stream<WsServerMessage> buildStream({String? ownerDeviceId, String? ownerPrivateKeyPem}) {
        if (config.transport == 'mqtt') {
          return connectMqttChannel(
            brokerUrls: config.serverUrl.trim().isNotEmpty ? [config.serverUrl.trim()] : const [],
            info: info,
            privateKey: activePrivateKey,
            channelId: config.channelId.trim(),
            password: config.password,
            cancelToken: cancelToken,
            onConnection: onConn,
          );
        }
        if (ownerDeviceId != null && ownerPrivateKeyPem != null) {
          return connectWithChannelOwner(
            uri: config.serverUrl.trim(),
            info: info,
            privateKey: activePrivateKey,
            channel: channelAuth,
            ownerDeviceId: ownerDeviceId,
            ownerDevicePrivateKeyPem: ownerPrivateKeyPem,
            cancelToken: cancelToken,
            onConnection: onConn,
          );
        }
        return connectWithChannel(
          uri: config.serverUrl.trim(),
          info: info,
          privateKey: activePrivateKey,
          channel: channelAuth,
          cancelToken: cancelToken,
          onConnection: onConn,
        );
      }

      String? ownerDeviceId;
      String? ownerPrivateKeyPem;
      if (config.serverManaged && config.serverProfileId != null) {
        final profile = ref.read(serverProfilesProvider).where((p) => p.id == config.serverProfileId).firstOrNull;
        if (profile != null && profile.isControlPlaneOwner && profile.deviceId != null) {
          final pair = await DeviceIdentityService.standard().loadKeyPair(profile.id);
          if (pair != null) {
            ownerDeviceId = profile.deviceId;
            ownerPrivateKeyPem = pair.privateKeyPem;
          }
        }
      }

      final stream = buildStream(ownerDeviceId: ownerDeviceId, ownerPrivateKeyPem: ownerPrivateKeyPem);

      try {
        ChannelConfig latestConfig() => ref.read(channelsProvider).firstWhereOrNull((c) => c.id == config.id) ?? config;

        await for (final message in stream) {
          if (!_isCurrentLoop(signalingService)) {
            break;
          }
          attempt = 0;
          switch (message) {
            case WsServerMessage_Hello():
              peerIds.clear();
              final currentConfig = latestConfig();
              for (final d in message.peers) {
                if (d.token == ownFingerprint) {
                  continue;
                }
                peerIds.add(d.id.uuid);
                ref
                    .redux(nearbyDevicesProvider)
                    .dispatch(
                      RegisterSignalingDeviceAction(d.toDevice(currentConfig)),
                    );
              }
              ref
                  .redux(signalingProvider)
                  .dispatch(
                    _SetChannelStatusAction(
                      channelConfigId: config.id,
                      status: ChannelConnectionStatus(
                        phase: ChannelConnectionPhase.connected,
                        peerCount: peerIds.length,
                      ),
                    ),
                  );
              if (peerIds.isNotEmpty && currentConfig.nameUpdatedAt > 0) {
                unawaited(broadcastChannelRename(ref, currentConfig));
              }
              if (currentConfig.isPersonal) {
                ref.read(clipboardSyncProvider).onPersonalChannelConnected();
              }
            case WsServerMessage_Join(peer: final peer):
            case WsServerMessage_Update(peer: final peer):
              if (peer.token == ownFingerprint) {
                break;
              }
              final currentConfig = latestConfig();
              peerIds.add(peer.id.uuid);
              ref
                  .redux(nearbyDevicesProvider)
                  .dispatch(
                    RegisterSignalingDeviceAction(peer.toDevice(currentConfig)),
                  );
              ref
                  .redux(signalingProvider)
                  .dispatch(
                    _SetChannelStatusAction(
                      channelConfigId: config.id,
                      status: ChannelConnectionStatus(
                        phase: ChannelConnectionPhase.connected,
                        peerCount: peerIds.length,
                      ),
                    ),
                  );
              if (message is WsServerMessage_Join && currentConfig.nameUpdatedAt > 0) {
                unawaited(broadcastChannelRename(ref, currentConfig, targetSignalingId: peer.id.uuid));
              }
              if (currentConfig.isPersonal) {
                ref.read(clipboardSyncProvider).onPersonalChannelConnected();
              }
            case WsServerMessage_Left():
              peerIds.remove(message.peerId.uuid);
              ref
                  .redux(nearbyDevicesProvider)
                  .dispatch(
                    UnregisterSignalingDeviceAction(message.peerId.uuid),
                  );
              ref
                  .redux(signalingProvider)
                  .dispatch(
                    _SetChannelStatusAction(
                      channelConfigId: config.id,
                      status: ChannelConnectionStatus(
                        phase: ChannelConnectionPhase.connected,
                        peerCount: peerIds.length,
                      ),
                    ),
                  );
            case WsServerMessage_Offer():
              final activeConn = connection;
              if (activeConn == null) {
                break;
              }
              final currentConfig = latestConfig();
              final provider = ReduxProvider<WebRTCReceiveService, WebRTCReceiveState>((ref) {
                return WebRTCReceiveService(
                  channelConfig: currentConfig,
                  connection: activeConn,
                  offer: message.field0,
                  settings: ref.read(settingsProvider),
                  favorites: ref.read(favoritesProvider),
                  webrtcPrivateKey: activePrivateKey,
                  ref: ref,
                );
              });
              // ignore: unawaited_futures
              ref.redux(provider).dispatchAsync(AcceptOfferAction()).catchError((Object e, StackTrace st) {
                _logger.warning('WebRTC offer handling failed on channel ${currentConfig.name}', e, st);
                try {
                  ref.dispose(provider);
                } catch (_) {}
                return WebRTCReceiveState(
                  connection: activeConn,
                  offer: message.field0,
                  status: null,
                  controller: null,
                  sessionState: null,
                );
              });
            case WsServerMessage_RelayText(field0: final relayed):
              await _handleIncomingRelayText(ref, latestConfig(), relayed, ownFingerprint);
            case WsServerMessage_Answer():
              break;
            case WsServerMessage_Candidate():
              break;
            case WsServerMessage_Error(code: final code):
              _logger.warning('Signaling server error on channel ${config.name}: code=$code');
              if (code == 401 || code == 403) {
                lastError = code == 401 ? '频道密码错误 (401)' : '服务器访问令牌错误 (403)';
              }
            case WsServerMessage_ConfigChanged():
            case WsServerMessage_DeviceRequest():
            case WsServerMessage_DeviceChanged():
            case WsServerMessage_DeviceRevoked():
            case WsServerMessage_ControlHello():
              // Control-plane notifications arrive via dedicated push WS; ignore on channel stream.
              break;
          }
        }
      } catch (e) {
        lastError = e.toString();
        _logger.warning('Signaling loop error on channel ${config.name}: $e');
      } finally {
        if (_isCurrentLoop(signalingService)) {
          ref
              .redux(signalingProvider)
              .dispatch(
                RemoveSignalingConnectionAction(
                  channelConfigId: config.id,
                  // Identity guard: a late failure of an old loop must never
                  // remove a connection installed by a newer generation.
                  expectedConnection: connection,
                ),
              );
        }
        ref.redux(nearbyDevicesProvider).dispatch(UnregisterChannelSignalingDevicesAction(config.id));
      }

      if (!_isCurrentLoop(signalingService)) {
        break;
      }

      if (lastError != null && lastError.contains('Invalid private key') && !regeneratedKey) {
        _logger.warning('Regenerating invalid WebRTC private key on channel ${config.name}: $lastError');
        final keyPair = await crypto.generateKeyPair();
        activePrivateKey = keyPair.privateKey;
        await signalingService._persistence.setWebRtcPrivateKey(activePrivateKey);
        if (_isCurrentLoop(signalingService)) {
          ref.redux(signalingProvider).dispatch(_SetWebRtcKeyAction(activePrivateKey));
        }
        regeneratedKey = true;
        continue;
      }

      if (lastError != null && (lastError.contains('401') || lastError.contains('403'))) {
        final friendlyMessage = lastError.contains('401') ? '频道密码错误 (401)' : '服务器访问令牌错误 (403)';
        ref
            .redux(signalingProvider)
            .dispatch(
              _SetChannelStatusAction(
                channelConfigId: config.id,
                status: ChannelConnectionStatus(
                  phase: ChannelConnectionPhase.authFailed,
                  errorMessage: friendlyMessage,
                ),
              ),
            );
        break;
      }

      final delaySeconds = _backoffSeconds[attempt.clamp(0, _backoffSeconds.length - 1)];
      final silentRetry = attempt == 0;
      attempt++;
      ref
          .redux(signalingProvider)
          .dispatch(
            _SetChannelStatusAction(
              channelConfigId: config.id,
              status: ChannelConnectionStatus(
                phase: silentRetry ? ChannelConnectionPhase.connecting : ChannelConnectionPhase.error,
                errorMessage: silentRetry ? null : (lastError ?? '连接已断开，${delaySeconds}s 后重连'),
              ),
            ),
          );

      final deadline = DateTime.now().add(Duration(seconds: delaySeconds));
      while (_isCurrentLoop(signalingService) && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
  }
}

class _SetWebRtcKeyAction extends ReduxAction<SignalingService, SignalingState> {
  final String privateKey;

  _SetWebRtcKeyAction(this.privateKey);

  @override
  SignalingState reduce() => state.copyWith(webrtcPrivateKey: privateKey);
}

class _SetChannelE2eKeyAction extends ReduxAction<SignalingService, SignalingState> {
  final String channelConfigId;
  final List<int> e2eKey;

  _SetChannelE2eKeyAction({
    required this.channelConfigId,
    required this.e2eKey,
  });

  @override
  SignalingState reduce() => state.copyWith(
    channelE2eKeys: {
      ...state.channelE2eKeys,
      channelConfigId: e2eKey,
    },
  );
}

class _SetChannelStatusAction extends ReduxAction<SignalingService, SignalingState> {
  final String channelConfigId;
  final ChannelConnectionStatus status;

  _SetChannelStatusAction({
    required this.channelConfigId,
    required this.status,
  });

  @override
  SignalingState reduce() => state.copyWith(
    statuses: {
      ...state.statuses,
      channelConfigId: status,
    },
  );
}

class _SetConnectionAction extends ReduxAction<SignalingService, SignalingState> {
  final String channelConfigId;
  final LsSignalingConnection connection;

  _SetConnectionAction({
    required this.channelConfigId,
    required this.connection,
  });

  @override
  SignalingState reduce() => state.copyWith(
    connections: {
      ...state.connections,
      channelConfigId: connection,
    },
  );
}

/// Removes a channel's signaling connection only if it is the expected object.
/// A late failure of an older connection generation must not clear the fresh
/// connection installed by the current loop.
class RemoveSignalingConnectionAction extends ReduxAction<SignalingService, SignalingState> {
  final String channelConfigId;
  final LsSignalingConnection? expectedConnection;

  RemoveSignalingConnectionAction({required this.channelConfigId, this.expectedConnection});

  @override
  SignalingState reduce() {
    final current = state.connections[channelConfigId];
    if (expectedConnection != null && !identical(current, expectedConnection)) {
      return state;
    }
    return state.copyWith(
      connections: {
        for (final entry in state.connections.entries)
          if (entry.key != channelConfigId) entry.key: entry.value,
      },
    );
  }
}

/// Broadcasts (or unicasts when [targetSignalingId] is set) the latest display name
/// of [config] to connected peers on the signaling channel.
Future<void> broadcastChannelRename(
  Ref ref,
  ChannelConfig config, {
  String? targetSignalingId,
}) async {
  if (config.serverManaged || config.nameUpdatedAt <= 0 || config.name.trim().isEmpty) {
    return;
  }
  final signalingState = ref.read(signalingProvider);
  final connection = signalingState.connections[config.id];
  if (connection == null) {
    return;
  }
  final e2eKey = signalingState.channelE2eKeys[config.id];
  try {
    await ref
        .read(fileFallbackProvider)
        .sendChannelRename(
          connection: connection,
          config: config,
          e2eKey: e2eKey,
          newName: config.name,
          updatedAtMs: config.nameUpdatedAt,
          targetSignalingId: targetSignalingId,
        );
  } catch (e) {
    _logger.warning('Failed to sync channel rename for ${config.name}', e);
  }
}

Future<void> _handleIncomingRelayText(
  Ref ref,
  ChannelConfig config,
  WsServerRelayTextMessage relayed,
  String ownFingerprint,
) async {
  if (relayed.sender.token == ownFingerprint) {
    return;
  }

  if (relayed.kind == ChannelMessageKind.fileFallback) {
    final state = ref.read(signalingProvider);
    await ref
        .read(fileFallbackProvider)
        .handleIncomingFrame(
          config: config,
          connection: state.connections[config.id],
          e2eKey: state.channelE2eKeys[config.id],
          relayed: relayed,
        );
    return;
  }

  final isClipboard = relayed.kind == ChannelMessageKind.clipboard;
  // Hard privacy boundary: reject clipboard sync messages on shared channels.
  if (isClipboard && !config.isPersonal) {
    _logger.warning('Ignored clipboard message on shared channel ${config.name}');
    return;
  }

  // Enforce E2E encryption on password-protected channels to prevent plaintext downgrade/injection.
  if (config.password.isNotEmpty && !relayed.encrypted) {
    _logger.warning('Rejected unencrypted message on password-protected channel ${config.name}');
    return;
  }

  final signalingService = ref.notifier(signalingProvider);

  String plaintext;
  if (relayed.encrypted) {
    final e2eKey = ref.read(signalingProvider).channelE2eKeys[config.id];
    if (e2eKey == null || e2eKey.length != 32) {
      _logger.warning('Missing E2E key for encrypted message on channel ${config.name}');
      return;
    }
    try {
      plaintext = await crypto.decryptChannelText(
        e2EKey: e2eKey,
        channelId: config.channelId.trim(),
        nonce: relayed.nonce,
        payload: relayed.payload,
      );
    } catch (e) {
      _logger.warning('Failed to decrypt relayed message on channel ${config.name}', e);
      return;
    }
  } else {
    plaintext = relayed.payload;
  }

  final messageId = relayed.messageId.uuid;
  final msgState = ref.read(channelMessagesProvider);
  final notificationId = messageId.hashCode & 0x7fffffff;

  if (isClipboard) {
    await ref
        .read(clipboardSyncProvider)
        .handleIncomingClipboard(
          messageId: messageId,
          senderAlias: relayed.sender.alias,
          text: plaintext,
          isOffline: relayed.offline,
        );
    return;
  }

  if (msgState.messages.any((m) => m.id == messageId)) {
    return;
  }

  final entry = ChannelTextMessage(
    id: messageId,
    channelConfigId: config.id,
    channelName: config.name,
    isPersonalChannel: config.isPersonal,
    senderAlias: relayed.sender.alias,
    senderFingerprint: relayed.sender.token,
    isClipboard: false,
    text: plaintext,
    createdAt: DateTime.fromMillisecondsSinceEpoch(relayed.createdAt.toInt()),
    outgoing: false,
    offlineReplayed: relayed.offline,
    isRead: false,
  );
  ref.redux(channelMessagesProvider).dispatch(AddChannelTextMessageAction(entry));

  await showMessageNotificationAndroid(
    title: '${relayed.sender.alias} (${config.name})',
    body: plaintext,
    copyText: plaintext,
    notificationId: notificationId,
  );

  final ctx = Routerino.context;
  if (ctx.mounted && relayed.offline) {
    final messenger = ScaffoldMessenger.maybeOf(ctx);
    if (messenger != null) {
      final now = DateTime.now();
      final lastToast = signalingService._lastOfflineToastAt;
      if (lastToast == null || now.difference(lastToast) > const Duration(seconds: 3)) {
        signalingService._lastOfflineToastAt = now;
        messenger.showSnackBar(
          SnackBar(content: Text('收到来自「${config.name}」的离线消息，请点消息图标查看')),
        );
      }
    }
  }
}

extension ClientInfoExt on ClientInfo {
  Device toDevice(ChannelConfig config) {
    return Device(
      signalingId: id.uuid,
      ip: null,
      version: version,
      port: -1,
      https: false,
      fingerprint: token,
      alias: alias,
      deviceModel: deviceModel,
      deviceType: deviceType?.toDeviceType() ?? DeviceType.desktop,
      download: false,
      channels: [
        SignalingChannel(
          signalingServer: config.serverUrl,
          channelConfigId: config.id,
          channelName: config.name,
          isPersonal: config.isPersonal,
        ),
      ],
    );
  }
}

extension on rust.DeviceType {
  DeviceType toDeviceType() {
    return switch (this) {
      rust.DeviceType.mobile => DeviceType.mobile,
      rust.DeviceType.desktop => DeviceType.desktop,
      rust.DeviceType.web => DeviceType.web,
      rust.DeviceType.headless => DeviceType.headless,
      rust.DeviceType.server => DeviceType.server,
    };
  }
}

extension on DeviceType {
  rust.DeviceType toRustDeviceType() {
    return switch (this) {
      DeviceType.mobile => rust.DeviceType.mobile,
      DeviceType.desktop => rust.DeviceType.desktop,
      DeviceType.web => rust.DeviceType.web,
      DeviceType.headless => rust.DeviceType.headless,
      DeviceType.server => rust.DeviceType.server,
    };
  }
}
