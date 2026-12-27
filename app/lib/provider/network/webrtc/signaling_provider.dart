import 'dart:async';

import 'package:dart_mappable/dart_mappable.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/device_info_provider.dart';
import 'package:localsend_app/provider/favorites_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/webrtc/webrtc_receiver.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/security_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_isolates/constants.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/rust/api/cancel.dart' as rust_cancel;
import 'package:localsend_isolates/rust/api/crypto.dart' as crypto;
import 'package:localsend_isolates/rust/api/model.dart' as rust;
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:logging/logging.dart';
import 'package:refena_flutter/refena_flutter.dart';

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

final signalingProvider = ReduxProvider<SignalingService, SignalingState>((ref) {
  return SignalingService(
    persistence: ref.read(persistenceProvider),
    ref: ref,
  );
});

class SignalingService extends ReduxNotifier<SignalingState> {
  final PersistenceService _persistence;
  final Ref _ref;
  final Map<String, _ActiveChannelLoop> _loops = {};

  SignalingService({
    required PersistenceService persistence,
    required Ref ref,
  }) : _persistence = persistence,
       _ref = ref;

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
    dispatch(SyncSignalingChannelsAction());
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

  static const _backoffSeconds = [2, 5, 10, 30];

  bool _isCurrentLoop(SignalingService service) {
    final active = service._loops[config.id];
    return active != null && identical(active.cancelToken, cancelToken);
  }

  @override
  Future<void> reduce() async {
    final signalingService = ref.notifier(signalingProvider);

    // Ensure a persistent Ed25519 key exists for WebRTC identity.
    var privateKey = ref.read(signalingProvider).webrtcPrivateKey ?? signalingService._persistence.getWebRtcPrivateKey();
    if (privateKey == null || privateKey.isEmpty) {
      final keyPair = await crypto.generateKeyPair();
      privateKey = keyPair.privateKey;
      await signalingService._persistence.setWebRtcPrivateKey(privateKey);
    }
    if (_isCurrentLoop(signalingService)) {
      ref.redux(signalingProvider).dispatch(_SetWebRtcKeyAction(privateKey));
    } else {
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

      final stream = connectWithChannel(
        uri: config.serverUrl.trim(),
        info: ProposingClientInfo(
          alias: settings.alias,
          version: protocolVersion,
          deviceModel: deviceInfo.deviceModel,
          deviceType: deviceInfo.deviceType.toRustDeviceType(),
          token: ownFingerprint,
        ),
        privateKey: privateKey,
        channel: channelAuth,
        cancelToken: cancelToken,
        onConnection: (c) {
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
        },
      );

      try {
        await for (final message in stream) {
          if (!_isCurrentLoop(signalingService)) {
            break;
          }
          attempt = 0;
          switch (message) {
            case WsServerMessage_Hello():
              peerIds.clear();
              for (final d in message.peers) {
                if (d.token == ownFingerprint) {
                  continue;
                }
                peerIds.add(d.id.uuid);
                ref
                    .redux(nearbyDevicesProvider)
                    .dispatch(
                      RegisterSignalingDeviceAction(d.toDevice(config)),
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
            case WsServerMessage_Join(peer: final peer):
            case WsServerMessage_Update(peer: final peer):
              if (peer.token == ownFingerprint) {
                break;
              }
              peerIds.add(peer.id.uuid);
              ref
                  .redux(nearbyDevicesProvider)
                  .dispatch(
                    RegisterSignalingDeviceAction(peer.toDevice(config)),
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
              final provider = ReduxProvider<WebRTCReceiveService, WebRTCReceiveState>((ref) {
                return WebRTCReceiveService(
                  channelConfig: config,
                  connection: activeConn,
                  offer: message.field0,
                  settings: ref.read(settingsProvider),
                  favorites: ref.read(favoritesProvider),
                  webrtcPrivateKey: privateKey!,
                  ref: ref,
                );
              });
              // ignore: unawaited_futures
              ref.redux(provider).dispatchAsync(AcceptOfferAction());
            case WsServerMessage_RelayText():
              // Handled in Stage 3 (instant copy message & personal clipboard sync).
              break;
            case WsServerMessage_Answer():
              break;
            case WsServerMessage_Error(code: final code):
              _logger.warning('Signaling server error on channel ${config.name}: code=$code');
              if (code == 401 || code == 403) {
                lastError = code == 401 ? '频道密码错误 (401)' : '服务器访问令牌错误 (403)';
              }
          }
        }
      } catch (e) {
        lastError = e.toString();
        _logger.warning('Signaling loop error on channel ${config.name}: $e');
      } finally {
        if (_isCurrentLoop(signalingService)) {
          ref.redux(signalingProvider).dispatch(_RemoveConnectionAction(channelConfigId: config.id));
        }
        ref.redux(nearbyDevicesProvider).dispatch(UnregisterChannelSignalingDevicesAction(config.id));
      }

      if (!_isCurrentLoop(signalingService)) {
        break;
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
      attempt++;
      ref
          .redux(signalingProvider)
          .dispatch(
            _SetChannelStatusAction(
              channelConfigId: config.id,
              status: ChannelConnectionStatus(
                phase: ChannelConnectionPhase.error,
                errorMessage: lastError ?? '连接已断开，${delaySeconds}s 后重连',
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

class _RemoveConnectionAction extends ReduxAction<SignalingService, SignalingState> {
  final String channelConfigId;

  _RemoveConnectionAction({required this.channelConfigId});

  @override
  SignalingState reduce() => state.copyWith(
    connections: {
      for (final entry in state.connections.entries)
        if (entry.key != channelConfigId) entry.key: entry.value,
    },
  );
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
