import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/persistence/server_address.dart';
import 'package:localsend_app/model/persistence/server_profile.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/control_plane/channel_sync_merge.dart';
import 'package:localsend_app/provider/control_plane/control_plane_client.dart';
import 'package:localsend_app/provider/control_plane/device_identity_service.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/server_profiles_provider.dart';
import 'package:localsend_isolates/rust/api/cancel.dart' as rust_cancel;
import 'package:localsend_isolates/rust/api/webrtc.dart' as rust_webrtc;
import 'package:logging/logging.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:uuid/uuid.dart';

final _logger = Logger('ControlPlane');

/// Observable state for a single server's control-plane connection.
class ServerControlState {
  final bool busy;
  final bool syncing;
  final bool revoked;
  final bool pushConnected;
  final String? message;
  final PendingApprovalInfo? pendingApproval;
  final List<Map<String, dynamic>> pendingRequests;
  final List<Map<String, dynamic>> devices;
  final DateTime? lastSyncedAt;

  const ServerControlState({
    this.busy = false,
    this.syncing = false,
    this.revoked = false,
    this.pushConnected = false,
    this.message,
    this.pendingApproval,
    this.pendingRequests = const [],
    this.devices = const [],
    this.lastSyncedAt,
  });

  ServerControlState copyWith({
    bool? busy,
    bool? syncing,
    bool? revoked,
    bool? pushConnected,
    String? message,
    bool clearMessage = false,
    PendingApprovalInfo? pendingApproval,
    bool clearPendingApproval = false,
    List<Map<String, dynamic>>? pendingRequests,
    List<Map<String, dynamic>>? devices,
    DateTime? lastSyncedAt,
  }) {
    return ServerControlState(
      busy: busy ?? this.busy,
      syncing: syncing ?? this.syncing,
      revoked: revoked ?? this.revoked,
      pushConnected: pushConnected ?? this.pushConnected,
      message: clearMessage ? null : (message ?? this.message),
      pendingApproval: clearPendingApproval ? null : (pendingApproval ?? this.pendingApproval),
      pendingRequests: pendingRequests ?? this.pendingRequests,
      devices: devices ?? this.devices,
      lastSyncedAt: lastSyncedAt ?? this.lastSyncedAt,
    );
  }
}

class PendingApprovalInfo {
  final String requestId;
  final String verificationCode;
  final int expiresAtEpochSec;
  final String publicKeyPem;
  final String serverId;
  final String entryUrl;
  final String wsUrl;

  const PendingApprovalInfo({
    required this.requestId,
    required this.verificationCode,
    required this.expiresAtEpochSec,
    required this.publicKeyPem,
    required this.serverId,
    required this.entryUrl,
    required this.wsUrl,
  });

  bool get isExpired => DateTime.now().millisecondsSinceEpoch ~/ 1000 >= expiresAtEpochSec;

  String get publicKeyFingerprint {
    final clean = publicKeyPem.replaceAll(RegExp(r'-----[^-]+-----|\s'), '');
    final bytes = base64.decode(clean);
    return crypto_pkg.sha256.convert(bytes).toString().substring(0, 16).toUpperCase();
  }
}

enum AddServerOutcomeKind {
  claimedOwner,
  addedActiveOwner,
  pendingApproval,
  encryptedLinkNeedsPassword,
  legacyServer,
  failed,
}

class AddServerOutcome {
  final AddServerOutcomeKind kind;
  final ServerProfile? profile;
  final String message;
  final PendingApprovalInfo? pendingApproval;
  final String? encryptedPayload;

  const AddServerOutcome({
    required this.kind,
    this.profile,
    required this.message,
    this.pendingApproval,
    this.encryptedPayload,
  });

  bool get isSuccess => kind == AddServerOutcomeKind.claimedOwner || kind == AddServerOutcomeKind.addedActiveOwner;
}

/// Result of CAS-sensitive channel mutations.
class ChannelOperationResult {
  final bool ok;
  final String? message;
  final RemoteChannel? channel;
  final bool conflict;

  const ChannelOperationResult({
    required this.ok,
    this.message,
    this.channel,
    this.conflict = false,
  });

  factory ChannelOperationResult.success(RemoteChannel ch, [String? msg]) => ChannelOperationResult(ok: true, channel: ch, message: msg);
  factory ChannelOperationResult.failure(String msg, {bool conflict = false}) => ChannelOperationResult(ok: false, message: msg, conflict: conflict);
}

typedef ProbeFunction = Future<DiscoveryResult> Function(String entryUrl);
typedef ControlPlaneClientFactory = ControlPlaneClient Function(String entryUrl, SignBytesFunction signer);

/// Coordinates server onboarding, device approval, CAS channel CRUD, sync and push.
class ControlPlaneService extends Notifier<Map<String, ServerControlState>> {
  final Ref _ref;
  final PersistenceService _persistence;
  final DeviceIdentityService _identity;
  final ProbeFunction _probeFn;
  final ControlPlaneClientFactory _clientFactory;
  final String deviceNameOverride;

  final Map<String, Timer> _pollTimers = {};

  final Map<String, int> _seenDeviceRequestKeys = {};
  void Function(Map<String, dynamic> request, String profileId)? onApprovalPromptRequested;
  final Map<String, StreamSubscription<rust_webrtc.WsServerMessage>> _pushSubs = {};
  final Map<String, dynamic> _pushTokens = {};
  final Map<String, String> _pushEntryUrls = {};
  final Set<String> _syncingProfiles = {};

  ControlPlaneService(
    this._ref,
    this._persistence,
    this._identity, {
    ProbeFunction? probeFn,
    ControlPlaneClientFactory? clientFactory,
    String? deviceNameOverride,
  }) : _probeFn =
           probeFn ??
           ((entry) => ControlPlaneClient.probe(
             entryUrl: entry,
             timeout: const Duration(seconds: 8),
           )),
       _clientFactory = clientFactory ?? ((entry, signer) => ControlPlaneClient(entryUrl: entry, signer: signer)),
       deviceNameOverride = deviceNameOverride ?? '';

  ControlPlaneClient _openClient(String entry) => _clientFactory(entry, _identity.signer);

  String _resolvedEntry(ServerProfile profile) => profile.entryUrl ?? ServerProfile.entryUrlFromWs(profile.serverUrl);

  @override
  Map<String, ServerControlState> init() {
    return const {};
  }

  ServerControlState stateFor(String profileId) =>
      state[profileId] ??
      ServerControlState(
        revoked: _persistence.isControlDeviceRevoked(profileId),
      );

  void _setState(String profileId, ServerControlState next) {
    state = {...state, profileId: next};
  }

  /// Starts push subscriptions for all known active owner profiles (call at app init / resume),
  /// resumes polling for any pending applications, and prompts globally for pending approvals.
  void startAllKnownPushes() {
    final profiles = _ref.read(serverProfilesProvider);
    for (final p in profiles) {
      if (p.isControlPlaneOwner) {
        _ensurePush(p);
        unawaited(syncFromServer(p.id));
      } else if (p.role == 'pending') {
        unawaited(_resumePendingProfile(p));
      }
    }
  }

  Future<void> _resumePendingProfile(ServerProfile profile) async {
    final pending = await _identity.loadPending(profile.id);
    if (pending == null) return;
    final reqId = pending['requestId'] as String?;
    final code = pending['verificationCode'] as String?;
    final exp = (pending['expiresAt'] as num?)?.toInt() ?? 0;
    final pk = (pending['publicKey'] as String?) ?? '';
    final deviceId = await _identity.readDeviceId(profile.id);
    if (reqId == null || code == null || deviceId == null) return;
    final info = PendingApprovalInfo(
      requestId: reqId,
      verificationCode: code,
      expiresAtEpochSec: exp,
      publicKeyPem: pk,
      serverId: profile.serverId ?? '',
      entryUrl: profile.entryUrl ?? '',
      wsUrl: profile.serverUrl,
    );
    _setState(profile.id, stateFor(profile.id).copyWith(pendingApproval: info));
    if (info.isExpired) {
      timerCleanupExpired(profile);
      return;
    }
    final pair = await _identity.loadKeyPair(profile.id);
    if (pair == null) return;
    _startPendingPolling(
      profile,
      creds: DeviceAuthCredentials(
        deviceId: deviceId,
        privateKeyPem: pair.privateKeyPem,
      ),
    );
  }

  void timerCleanupExpired(ServerProfile profile) {
    _setState(
      profile.id,
      stateFor(
        profile.id,
      ).copyWith(clearPendingApproval: true, message: '申请已过期，请重新添加服务器'),
    );
    unawaited(
      _ref.notifier(serverProfilesProvider).updateProfile(profile.copyWith(role: 'expired')),
    );
  }

  Future<void> onAppResumed() async {
    for (final p in _ref.read(serverProfilesProvider)) {
      if (p.isControlPlaneOwner && !stateFor(p.id).revoked) {
        unawaited(syncFromServer(p.id));
        _ensurePush(p);
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Onboarding (M1 + M2)
  // ---------------------------------------------------------------------------

  /// Single-box server onboarding. Handles bare IP, https/wss URL, and `rmsend://` share links.
  Future<AddServerOutcome> addOrConnectServer(
    String rawInput, {
    String? claimCode,
    String? deviceName,
    bool allowPlaintextForLoopback = false,
  }) async {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) {
      return const AddServerOutcome(
        kind: AddServerOutcomeKind.failed,
        message: '请输入服务器地址或分享链接',
      );
    }

    final parsed = parseServerAddress(
      trimmed,
      allowPlaintextForLoopback: allowPlaintextForLoopback,
    );
    if (parsed.isPlaintextRejected) {
      return AddServerOutcome(
        kind: AddServerOutcomeKind.failed,
        message: parsed.errorMessage ?? '地址格式无效',
      );
    }
    if (!parsed.isValid) {
      return AddServerOutcome(
        kind: AddServerOutcomeKind.failed,
        message: parsed.errorMessage ?? '无法识别该服务器地址',
      );
    }

    // Channel share links (`rmsend://channel?d=...`) bypass server-level onboarding and import a single channel directly.
    if (parsed.channelShare != null) {
      return AddServerOutcome(
        kind: AddServerOutcomeKind.legacyServer,
        message: '这是单个频道分享链接，已切换到频道导入流程',
      );
    }

    // Encrypted `?e=` links: caller handles password decryption and re-invokes with plain entry.
    if (parsed.encryptedServerPayload != null) {
      return AddServerOutcome(
        kind: AddServerOutcomeKind.encryptedLinkNeedsPassword,
        message: '该服务器配置已加密，请输入安全密码解密',
        encryptedPayload: parsed.encryptedServerPayload,
      );
    }

    final candidates = <String>[];
    var resolvedClaimCode = claimCode?.trim();
    String? suggestedName;

    if (parsed.plainServer != null) {
      final plain = parsed.plainServer!;
      suggestedName = plain.profile.name;
      resolvedClaimCode = resolvedClaimCode ?? plain.claimCode;
      final entry = plain.profile.entryUrl ?? ServerProfile.entryUrlFromWs(plain.profile.serverUrl);
      candidates.add(entry);
    } else {
      candidates.addAll(parsed.probeUrls);
    }

    DiscoveryResult? lastFailure;
    DiscoveryResult? legacy;
    for (final entry in candidates) {
      final res = await _probeFn(entry);
      if (res.ok && !res.isLegacyServer) {
        return _registerAgainstCapability(
          entryUrl: res.probedEntryUrl,
          doc: res.document!,
          claimCode: resolvedClaimCode,
          deviceName: deviceName,
          suggestedName: suggestedName,
        );
      }
      if (res.isLegacyServer) legacy = res;
      lastFailure = res;
    }

    if (legacy != null) {
      final plain = parsed.plainServer?.profile;
      if (plain != null) {
        final legacyProfile = await _saveLegacyProfile(plain);
        return AddServerOutcome(
          kind: AddServerOutcomeKind.legacyServer,
          profile: legacyProfile,
          message: legacy.message,
        );
      }
      return AddServerOutcome(
        kind: AddServerOutcomeKind.legacyServer,
        message: legacy.message,
      );
    }

    return AddServerOutcome(
      kind: AddServerOutcomeKind.failed,
      message: lastFailure?.message ?? '未能连接到该服务器，请检查地址与端口',
    );
  }

  Future<ServerProfile> _saveLegacyProfile(ServerProfile profile) async {
    final existing = _ref.read(serverProfilesProvider).where((p) => p.serverUrl == profile.serverUrl).firstOrNull;
    if (existing != null) return existing;
    return _ref.notifier(serverProfilesProvider).addProfile(profile);
  }

  Future<AddServerOutcome> completeDecryptedServerProfile(
    ServerProfile decrypted, {
    String? claimCode,
    String? deviceName,
  }) async {
    final entry = decrypted.entryUrl ?? ServerProfile.entryUrlFromWs(decrypted.serverUrl);
    final res = await _probeFn(entry);
    if (res.ok && !res.isLegacyServer) {
      return _registerAgainstCapability(
        entryUrl: res.probedEntryUrl,
        doc: res.document!,
        claimCode: claimCode,
        deviceName: deviceName,
        suggestedName: decrypted.name,
        extraProfileFields: decrypted,
      );
    }
    if (res.isLegacyServer) {
      final saved = await _saveLegacyProfile(decrypted);
      return AddServerOutcome(
        kind: AddServerOutcomeKind.legacyServer,
        profile: saved,
        message: res.message,
      );
    }
    return AddServerOutcome(
      kind: AddServerOutcomeKind.failed,
      message: res.message,
    );
  }

  Future<AddServerOutcome> _registerAgainstCapability({
    required String entryUrl,
    required CapabilityDocument doc,
    String? claimCode,
    String? deviceName,
    String? suggestedName,
    ServerProfile? extraProfileFields,
  }) async {
    // Dedupe by serverId if already registered active owner.
    final existingList = _ref.read(serverProfilesProvider);
    ServerProfile? existingForServer = existingList.where((p) => p.serverId == doc.serverId && p.role == 'owner').firstOrNull;
    if (existingForServer != null && !stateFor(existingForServer.id).revoked) {
      final existingDevice = existingForServer.deviceId;
      if (existingDevice != null) {
        // Already an active owner in profile; verify and sync.
        await syncFromServer(existingForServer.id, forceFull: true);
        return AddServerOutcome(
          kind: AddServerOutcomeKind.addedActiveOwner,
          profile: existingForServer,
          message: '该服务器已在服务器列表中（${doc.serverId.substring(0, doc.serverId.length.clamp(0, 8))}…），已同步配置',
        );
      }
    }

    // Create a fresh profile entry id if not resuming a pending one.
    final pendingResume = existingList.where((p) => p.entryUrl == entryUrl && p.role == 'pending').firstOrNull;
    final profileId = pendingResume?.id ?? _uuid();
    final pair = await _identity.ensureKeyPair(profileId);
    final client = _clientFactory(entryUrl, _identity.signer);
    final localName = (deviceName != null && deviceName.trim().isNotEmpty)
        ? deviceName.trim()
        : (deviceNameOverride.isNotEmpty ? deviceNameOverride : _defaultDeviceLabel());

    try {
      final reg = await client.registerDevice(
        name: localName,
        platform: Platform.operatingSystem,
        publicKeyPem: pair.publicKeyPem,
        claimCode: claimCode,
      );
      final wsUrl = (doc.wsUrl != null && doc.wsUrl!.startsWith('wss://')) ? doc.wsUrl! : ServerProfile.wsUrlFromEntry(entryUrl);
      final displayName = (suggestedName != null && suggestedName.trim().isNotEmpty && suggestedName != 'Rmsend')
          ? suggestedName
          : _hostLabel(entryUrl);

      final profile = (extraProfileFields ?? const ServerProfile(id: '', name: '', serverUrl: ''))
          .copyWithNullable(
            serverId: doc.serverId,
            deviceId: reg.deviceId,
            role: reg.isActive ? 'owner' : 'pending',
            entryUrl: entryUrl,
          )
          .copyWith(
            id: profileId,
            name: displayName.isEmpty ? (extraProfileFields?.name ?? '服务器') : displayName,
            serverUrl: wsUrl,
            stunServers: extraProfileFields?.stunServers ?? defaultStunServers,
            turnUrl: extraProfileFields?.turnUrl ?? '',
            turnUsername: extraProfileFields?.turnUsername ?? '',
            turnCredential: extraProfileFields?.turnCredential ?? '',
          );

      // Persist profile (replace if pendingResume existed).
      if (pendingResume != null) {
        await _ref.notifier(serverProfilesProvider).updateProfile(profile);
      } else {
        await _ref.notifier(serverProfilesProvider).addProfile(profile);
      }
      await _persistence.setControlDeviceRevoked(profileId, false);
      await _identity.saveDeviceId(profileId, reg.deviceId);

      if (reg.isActive) {
        await _identity.clearPending(profileId);
        final synced = await _applyFullSync(
          profile,
          client,
          creds: DeviceAuthCredentials(
            deviceId: reg.deviceId,
            privateKeyPem: pair.privateKeyPem,
          ),
        );
        final effectiveProfile = synced.profile;
        _setState(
          profileId,
          stateFor(profileId).copyWith(
            busy: false,
            revoked: false,
            clearPendingApproval: true,
            clearMessage: true,
          ),
        );
        _ensurePush(effectiveProfile!);
        return AddServerOutcome(
          kind: existingForServer != null ? AddServerOutcomeKind.addedActiveOwner : AddServerOutcomeKind.claimedOwner,
          profile: effectiveProfile,
          message: doc.claimOpen ? '已认领为服务器所有者，配置已同步' : '已成为该服务器的所有者设备，配置已同步',
        );
      }

      // Pending approval (方式一)
      final code = reg.verificationCode ?? '';
      final info = PendingApprovalInfo(
        requestId: reg.requestId ?? '',
        verificationCode: code,
        expiresAtEpochSec: reg.expiresAt ?? (DateTime.now().millisecondsSinceEpoch ~/ 1000 + 600),
        publicKeyPem: pair.publicKeyPem,
        serverId: doc.serverId,
        entryUrl: entryUrl,
        wsUrl: wsUrl,
      );
      await _identity.savePending(
        profileId,
        requestId: info.requestId,
        verificationCode: info.verificationCode,
        expiresAt: info.expiresAtEpochSec,
        publicKeyPem: pair.publicKeyPem,
      );
      _setState(
        profileId,
        stateFor(
          profileId,
        ).copyWith(pendingApproval: info, message: '等待已在线的所有者设备批准'),
      );
      _startPendingPolling(
        profile,
        creds: DeviceAuthCredentials(
          deviceId: reg.deviceId,
          privateKeyPem: pair.privateKeyPem,
        ),
      );
      return AddServerOutcome(
        kind: AddServerOutcomeKind.pendingApproval,
        profile: profile,
        pendingApproval: info,
        message: '已将申请发送到服务器，请在任一已连接的所有者设备上确认 6 位验证码',
      );
    } on ControlApiException catch (e) {
      // Clean up freshly created non-working profile on failed onboarding (not legacy).
      if (!regExistsLocally(profileId)) {
        await _safeRemoveProfile(profileId);
      }
      _logger.warning(
        'registerDevice failed on $entryUrl: code=${e.code} status=${e.statusCode}',
      );
      return AddServerOutcome(
        kind: AddServerOutcomeKind.failed,
        message: _humanizeControlError(e),
      );
    } catch (e) {
      _logger.warning('addOrConnectServer exception: $e');
      return AddServerOutcome(
        kind: AddServerOutcomeKind.failed,
        message: '连接或注册设备时发生错误：$e',
      );
    } finally {
      client.close();
    }
  }

  bool regExistsLocally(String profileId) => _ref.read(serverProfilesProvider).any((p) => p.id == profileId && p.role == 'owner');

  Future<void> _safeRemoveProfile(String profileId) async {
    _stopPush(profileId);
    final timer = _pollTimers.remove(profileId);
    timer?.cancel();
    final next = _ref.read(serverProfilesProvider).where((p) => p.id != profileId).toList();
    await _persistence.setServerProfiles(next);
  }

  void _startPendingPolling(
    ServerProfile profile, {
    required DeviceAuthCredentials creds,
  }) {
    _pollTimers[profile.id]?.cancel();
    // Dedicated client: the registration client is closed by the caller's finally block.
    final client = _clientFactory(
      profile.entryUrl ?? ServerProfile.entryUrlFromWs(profile.serverUrl),
      _identity.signer,
    );
    var attempts = 0;
    var inFlight = false;

    Future<void> tick(Timer timer) async {
      attempts++;
      final info = stateFor(profile.id).pendingApproval;
      if (info == null || info.isExpired || attempts > 180) {
        timer.cancel();
        _pollTimers.remove(profile.id);
        if (info?.isExpired == true) {
          _setState(
            profile.id,
            stateFor(profile.id).copyWith(
              clearPendingApproval: true,
              message: '申请已过期（有效期 10 分钟），请重新添加该服务器',
            ),
          );
          final updated = profile.copyWith(role: 'expired');
          await _ref.notifier(serverProfilesProvider).updateProfile(updated);
        }
        client.close();
        return;
      }
      try {
        final res = await client.getRequestStatus(
          creds: creds,
          requestId: info.requestId,
        );
        final status = (res['status'] as String?) ?? '';
        if (status == 'approved') {
          timer.cancel();
          _pollTimers.remove(profile.id);
          await _identity.clearPending(profile.id);
          await _identity.saveDeviceId(profile.id, creds.deviceId);
          final activeProfile = profile.copyWith(role: 'owner');
          await _ref.notifier(serverProfilesProvider).updateProfile(activeProfile);
          _setState(
            profile.id,
            stateFor(
              profile.id,
            ).copyWith(clearPendingApproval: true, message: '所有者已批准！正在同步频道配置…'),
          );
          final freshPair = await _identity.ensureKeyPair(profile.id);
          final c = _clientFactory(
            stateForEntry(profile, res),
            _identity.signer,
          );
          final syncRes = await _applyFullSync(
            activeProfile,
            c,
            creds: DeviceAuthCredentials(
              deviceId: creds.deviceId,
              privateKeyPem: freshPair.privateKeyPem,
            ),
          );
          _setState(
            profile.id,
            stateFor(profile.id).copyWith(clearMessage: true),
          );
          if (syncRes.profile != null) _ensurePush(syncRes.profile!);
          c.close();
          client.close();
        } else if (status == 'rejected' || status == 'expired') {
          timer.cancel();
          _pollTimers.remove(profile.id);
          _setState(
            profile.id,
            stateFor(profile.id).copyWith(
              clearPendingApproval: true,
              message: status == 'rejected' ? '所有者拒绝了本设备的连接申请' : '申请已过期，请重新添加服务器',
            ),
          );
          final updated = profile.copyWith(
            role: status == 'rejected' ? 'rejected' : 'expired',
          );
          await _ref.notifier(serverProfilesProvider).updateProfile(updated);
          client.close();
        }
      } catch (e) {
        _logger.fine('pending poll transient error: $e');
      }
    }

    _pollTimers[profile.id] = Timer.periodic(const Duration(seconds: 4), (
      timer,
    ) async {
      if (inFlight) return;
      inFlight = true;
      try {
        await tick(timer);
      } finally {
        inFlight = false;
      }
    });
  }

  String stateForEntry(ServerProfile profile, Map<String, dynamic> res) {
    final newEntry = res['entryUrl'] as String?;
    return (newEntry != null && newEntry.isNotEmpty) ? newEntry : (profile.entryUrl ?? profile.serverUrl);
  }

  // ---------------------------------------------------------------------------
  // Sync
  // ---------------------------------------------------------------------------

  Future<SyncResultSummary> syncFromServer(
    String profileId, {
    bool forceFull = false,
  }) async {
    final profile = _ref.read(serverProfilesProvider).where((p) => p.id == profileId).firstOrNull;
    if (profile == null || !profile.isControlPlaneOwner || stateFor(profileId).revoked) {
      return const SyncResultSummary(ok: false, message: '当前不是已激活的所有者连接');
    }
    if (_syncingProfiles.contains(profileId)) {
      return const SyncResultSummary(ok: true, message: '正在同步中');
    }
    _syncingProfiles.add(profileId);
    _setState(profileId, stateFor(profileId).copyWith(syncing: true));
    final client = _clientFactory(
      profile.entryUrl ?? ServerProfile.entryUrlFromWs(profile.serverUrl),
      _identity.signer,
    );
    try {
      final creds = await _identity.credentialsFor(
        profileId,
        profile.deviceId!,
      );
      if (!forceFull && profile.configRevision > 0) {
        try {
          final inc = await client.getSync(
            creds: creds,
            since: profile.configRevision,
          );
          return await _applyIncrementalSync(profile, inc);
        } on ControlApiException catch (e) {
          if (e.isDeviceRevoked) {
            await handleLocalDeviceRevoked(profileId);
            return SyncResultSummary(
              ok: false,
              message: '本设备已被服务器所有者撤销访问权限',
              revoked: true,
            );
          }
          if (!e.resetRequired) {
            _logger.warning(
              'incremental sync failed, falling back to full: ${e.code}',
            );
          }
        }
      }
      final full = await client.getSync(creds: creds, since: 0);
      return await _applyFullSync(
        profile,
        client,
        creds: creds,
        prefetched: full,
      );
    } on ControlApiException catch (e) {
      if (e.isDeviceRevoked || (e.statusCode == 401 && profile.configRevision >= 0)) {
        // 401 may also mean clock skew; only mark revoked if code says so or verified via devices list failing with device_revoked.
        if (e.isDeviceRevoked) {
          await handleLocalDeviceRevoked(profileId);
          return SyncResultSummary(
            ok: false,
            message: '本设备已被撤销，无法再同步服务器配置',
            revoked: true,
          );
        }
      }
      return SyncResultSummary(ok: false, message: _humanizeControlError(e));
    } catch (e) {
      return SyncResultSummary(ok: false, message: '同步失败：$e');
    } finally {
      _syncingProfiles.remove(profileId);
      _setState(profileId, stateFor(profileId).copyWith(syncing: false));
      client.close();
    }
  }

  Future<SyncResultSummary> _applyFullSync(
    ServerProfile profile,
    ControlPlaneClient client, {
    required DeviceAuthCredentials creds,
    SyncResponse? prefetched,
  }) async {
    final snap = prefetched ?? await client.getSync(creds: creds, since: 0);
    if (profile.serverId != null && snap.serverId.isNotEmpty && snap.serverId != profile.serverId) {
      return const SyncResultSummary(
        ok: false,
        message: '目标地址背后的 serverId 发生变化，为保护安全已停止覆盖本机配置',
      );
    }

    // Entry URL update from server registry (`server.entry` / authoritative snapshot).
    final newEntry = (snap.entryUrl != null && snap.entryUrl!.startsWith('https://')) ? snap.entryUrl! : profile.entryUrl;
    final newWs = (newEntry != null)
        ? ServerProfile.wsUrlFromEntry(newEntry)
        : ((snap.wsUrl != null && snap.wsUrl!.startsWith('wss://')) ? snap.wsUrl! : profile.serverUrl);

    final deletedIds = _persistence.getControlDeletedChannelIds(profile.id);
    final merge = mergeFullSnapshot(
      profileId: profile.id,
      serverUrl: newWs,
      serverToken: profile.serverToken,
      localChannels: _ref.read(channelsProvider),
      remoteChannels: snap.channels,
      tombstoneChannelIds: snap.tombstoneChannelIds,
      previouslyDeletedIds: deletedIds,
    );
    await _persistence.setControlDeletedChannelIds(
      profile.id,
      merge.deletedChannelIds,
    );

    final updatedProfile = profile.copyWith(
      serverUrl: newWs,
      entryUrl: newEntry,
      configRevision: snap.revision,
      remoteChannelSummaries: merge.channels.where((c) => c.serverManaged && c.serverProfileId == profile.id).map((c) => c.channelId).toList(),
    );
    // Persist profile + channels directly (no per-channel rename broadcast storm).
    await _persistence.setChannels(merge.channels);
    await _ref.notifier(serverProfilesProvider).updateProfile(updatedProfile);
    await _ref.notifier(channelsProvider).applyExternalList(merge.channels);
    _setState(
      profile.id,
      stateFor(
        profile.id,
      ).copyWith(lastSyncedAt: DateTime.now(), clearMessage: true),
    );
    return SyncResultSummary(
      ok: true,
      revision: snap.revision,
      channelCount: snap.channels.length,
      profile: updatedProfile,
    );
  }

  Future<SyncResultSummary> _applyIncrementalSync(
    ServerProfile profile,
    SyncResponse inc,
  ) async {
    var currentEntry = profile.entryUrl;
    var currentWs = profile.serverUrl;
    for (final ev in inc.events) {
      if (ev.op == 'server.entry') {
        final e = ev.payload['entryUrl'] as String?;
        if (e != null && e.startsWith('https://')) {
          currentEntry = e;
          currentWs = ServerProfile.wsUrlFromEntry(e);
        }
      }
    }
    final deletedIds = _persistence.getControlDeletedChannelIds(profile.id);
    final merge = mergeIncrementalEvents(
      profileId: profile.id,
      serverUrl: currentWs,
      serverToken: profile.serverToken,
      localChannels: _ref.read(channelsProvider),
      events: inc.events,
      previouslyDeletedIds: deletedIds,
    );
    await _persistence.setControlDeletedChannelIds(
      profile.id,
      merge.deletedChannelIds,
    );
    final updatedProfile = profile.copyWith(
      entryUrl: currentEntry,
      serverUrl: currentWs,
      configRevision: inc.revision,
      remoteChannelSummaries: merge.channels.where((c) => c.serverManaged && c.serverProfileId == profile.id).map((c) => c.channelId).toList(),
    );
    await _persistence.setChannels(merge.channels);
    await _ref.notifier(serverProfilesProvider).updateProfile(updatedProfile);
    await _ref.notifier(channelsProvider).applyExternalList(merge.channels);
    _setState(
      profile.id,
      stateFor(
        profile.id,
      ).copyWith(lastSyncedAt: DateTime.now(), clearMessage: true),
    );
    return SyncResultSummary(
      ok: true,
      revision: inc.revision,
      channelCount: updatedProfile.remoteChannelSummaries.length,
      profile: updatedProfile,
    );
  }

  // ---------------------------------------------------------------------------
  // External channel link -> server profile attachment
  // ---------------------------------------------------------------------------

  /// Single entry point that links an external (`serverProfileId == null`) channel
  /// to a local [profile].
  ///
  /// It writes `serverProfileId` on the latest channel state and, for an active
  /// owner profile, forces a full sync so the server snapshot adopts the channel
  /// (keeping its local id / chat history). Pending applications are attached
  /// without syncing: the existing approval poller performs the full sync once
  /// an owner approves the request.
  Future<SyncResultSummary> attachExternalChannel(String channelConfigId, ServerProfile profile) async {
    final current = _ref.read(channelsProvider).where((c) => c.id == channelConfigId).firstOrNull;
    if (current == null) {
      return const SyncResultSummary(ok: false, message: '频道已不存在，无法关联服务器');
    }
    if (current.serverProfileId != profile.id) {
      await _ref.redux(channelsProvider).dispatchAsync(UpdateChannelAction(current.copyWith(serverProfileId: profile.id)));
    }
    if (profile.isControlPlaneOwner) {
      return syncFromServer(profile.id, forceFull: true);
    }
    return SyncResultSummary(ok: true, message: '已关联服务器，等待所有者批准', profile: profile);
  }

  // ---------------------------------------------------------------------------
  // Push subscription (`/rmsend/v1/owner-sub/ws`)
  // ---------------------------------------------------------------------------

  void _ensurePush(ServerProfile profile) {
    if (!profile.isControlPlaneOwner || stateFor(profile.id).revoked) return;
    final entry = profile.entryUrl ?? ServerProfile.entryUrlFromWs(profile.serverUrl);
    if (_pushSubs.containsKey(profile.id) && _pushEntryUrls[profile.id] == entry) return;
    _stopPush(profile.id);

    final token = rust_cancel.createCancellationToken();
    _pushTokens[profile.id] = token;
    final entryUri = Uri.parse(entry);
    final wsScheme = entryUri.scheme == 'https' ? 'wss' : 'ws';
    final wsUri = Uri(
      scheme: wsScheme,
      host: entryUri.host,
      port: entryUri.hasPort ? entryUri.port : null,
      path: '/rmsend/v1/owner-sub/ws',
    ).toString();
    _pushEntryUrls[profile.id] = entry;

    unawaited(() async {
      final pair = await _identity.loadKeyPair(profile.id);
      if (pair == null || !_pushEntryUrls.containsKey(profile.id) || _pushEntryUrls[profile.id] != entry) return;
      final sub = rust_webrtc
          .connectControlPush(
            uri: wsUri,
            deviceId: profile.deviceId!,
            privateKeyPem: pair.privateKeyPem,
            cancelToken: token,
          )
          .listen(
            (msg) => _onPushMessage(profile.id, msg),
            onError: (Object e) {
              _logger.fine('control push error on ${profile.id}: $e');
              _setState(
                profile.id,
                stateFor(profile.id).copyWith(pushConnected: false),
              );
            },
            onDone: () {
              _setState(
                profile.id,
                stateFor(profile.id).copyWith(pushConnected: false),
              );
              _pushSubs.remove(profile.id);
              // Reconnect with delay if still active owner and not revoked.
              if (!stateFor(profile.id).revoked && _pushTokens.containsKey(profile.id)) {
                Future<void>.delayed(const Duration(seconds: 10), () {
                  final fresh = _ref.read(serverProfilesProvider).where((p) => p.id == profile.id).firstOrNull;
                  if (fresh != null && fresh.isControlPlaneOwner) {
                    // ignore: unawaited_futures
                    _ensurePush(fresh);
                  }
                });
              }
            },
          );
      _pushSubs[profile.id] = sub;
    }());
  }

  void _onPushMessage(String profileId, rust_webrtc.WsServerMessage msg) {
    _handlePushMessage(profileId, msg);
  }

  void _handlePushMessage(String profileId, rust_webrtc.WsServerMessage msg) {
    switch (msg) {
      case rust_webrtc.WsServerMessage_ControlHello(:final revision):
        _setState(profileId, stateFor(profileId).copyWith(pushConnected: true));
        unawaited(checkPendingApprovalsForOwner(profileId));
        final profile = _ref.read(serverProfilesProvider).where((p) => p.id == profileId).firstOrNull;
        if (profile != null && revision > profile.configRevision) {
          unawaited(syncFromServer(profileId));
        } else if (profile != null) {
          // Even if revision matches, sync devices list for approval popups.
          unawaited(refreshDevicesAndPending(profileId));
        }
      case rust_webrtc.WsServerMessage_ConfigChanged(:final revision):
        final profile = _ref.read(serverProfilesProvider).where((p) => p.id == profileId).firstOrNull;
        if (profile != null && revision > profile.configRevision) {
          unawaited(syncFromServer(profileId));
        }
      case rust_webrtc.WsServerMessage_DeviceRequest(
        :final requestId,
        :final code,
        :final expiresAt,
      ):
        unawaited(refreshDevicesAndPending(profileId));
        final key = '$profileId:$requestId:$code';
        if (!_seenDeviceRequestKeys.containsKey(key)) {
          _seenDeviceRequestKeys[key] = expiresAt;
          unawaited(_maybeTriggerGlobalPrompt(profileId, requestId));
        }
      case rust_webrtc.WsServerMessage_DeviceChanged():
        unawaited(refreshDevicesAndPending(profileId));
      case rust_webrtc.WsServerMessage_DeviceRevoked(:final deviceId):
        final profile = _ref.read(serverProfilesProvider).where((p) => p.id == profileId).firstOrNull;
        if (profile?.deviceId == deviceId) {
          unawaited(handleLocalDeviceRevoked(profileId));
        } else {
          unawaited(refreshDevicesAndPending(profileId));
        }
      default:
        break;
    }
  }

  Future<void> _maybeTriggerGlobalPrompt(
    String profileId,
    String requestId,
  ) async {
    await refreshDevicesAndPending(profileId);
    final list = stateFor(profileId).pendingRequests;
    final match = list.where((r) => r['requestId'] == requestId).firstOrNull;
    if (match != null) {
      onApprovalPromptRequested?.call(match, profileId);
    }
  }

  /// Checks pending requests after connecting push or resuming app (covers offline requests).
  Future<void> checkPendingApprovalsForOwner(String profileId) async {
    await refreshDevicesAndPending(profileId);
    for (final req in stateFor(profileId).pendingRequests) {
      final rid = (req['requestId'] as String?) ?? '';
      final key = '$profileId:$rid';
      if (rid.isEmpty || _seenDeviceRequestKeys.containsKey(key)) continue;
      _seenDeviceRequestKeys[key] = (req['expiresAt'] as num?)?.toInt() ?? 0;
      onApprovalPromptRequested?.call(req, profileId);
      break; // show one dialog at a time; user approves/rejects then next arrives
    }
  }

  void _stopPush(String profileId) {
    _pushEntryUrls.remove(profileId);
    unawaited(_pushSubs.remove(profileId)?.cancel());
    final t = _pushTokens.remove(profileId);
    if (t != null) {
      try {
        t.cancel();
      } catch (_) {}
    }
  }

  Future<void> handleLocalDeviceRevoked(String profileId) async {
    final profile = _ref.read(serverProfilesProvider).where((p) => p.id == profileId).firstOrNull;
    _stopPush(profileId);
    _pollTimers.remove(profileId)?.cancel();
    await _persistence.setControlDeviceRevoked(profileId, true);
    if (profile != null) {
      await _ref.notifier(serverProfilesProvider).updateProfile(profile.copyWith(role: 'revoked'));
    }
    // Remove owner-pushed channels of this server from active use since credentials are revoked.
    final channels = _ref.read(channelsProvider).where((c) => !(c.serverManaged && c.serverProfileId == profileId)).toList();
    await _persistence.setChannels(channels);
    await _ref.notifier(channelsProvider).applyExternalList(channels);
    _setState(
      profileId,
      stateFor(profileId).copyWith(
        revoked: true,
        pushConnected: false,
        clearPendingApproval: true,
        message: '本设备已被服务器所有者撤销：已停止连接并移除同步频道。可重新添加服务器发起申请。',
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Device management (owner)
  // ---------------------------------------------------------------------------

  Future<void> refreshDevicesAndPending(String profileId) async {
    final profile = _ref.read(serverProfilesProvider).where((p) => p.id == profileId).firstOrNull;
    if (profile == null || !profile.isControlPlaneOwner) return;
    final client = _clientFactory(
      profile.entryUrl ?? ServerProfile.entryUrlFromWs(profile.serverUrl),
      _identity.signer,
    );
    try {
      final creds = await _identity.credentialsFor(
        profileId,
        profile.deviceId!,
      );
      final devices = await client.listDevices(creds);
      final pending = await client.listPending(creds);
      _setState(
        profileId,
        stateFor(
          profileId,
        ).copyWith(devices: devices, pendingRequests: pending),
      );
    } on ControlApiException catch (e) {
      if (e.isDeviceRevoked) {
        await handleLocalDeviceRevoked(profileId);
      }
    } catch (e) {
      _logger.fine('refreshDevices failed: $e');
    } finally {
      client.close();
    }
  }

  Future<String?> approvePendingRequest(
    String profileId, {
    required Map<String, dynamic> request,
    required String code,
  }) async {
    final profile = _ref.read(serverProfilesProvider).where((p) => p.id == profileId).firstOrNull;
    if (profile == null || !profile.isControlPlaneOwner || profile.serverId == null) return '当前不是所有者设备';
    final client = _clientFactory(
      profile.entryUrl ?? ServerProfile.entryUrlFromWs(profile.serverUrl),
      _identity.signer,
    );
    try {
      final creds = await _identity.credentialsFor(
        profileId,
        profile.deviceId!,
      );
      await client.approveDevice(
        approver: creds,
        serverId: profile.serverId!,
        requestId: request['requestId'] as String,
        code: code.trim(),
        targetPublicKeyPem: request['publicKey'] as String,
      );
      await refreshDevicesAndPending(profileId);
      _setState(profileId, stateFor(profileId).copyWith(clearMessage: true));
      return null;
    } on ControlApiException catch (e) {
      return _humanizeControlError(e);
    } catch (e) {
      return '批准失败：$e';
    } finally {
      client.close();
    }
  }

  Future<String?> rejectPendingRequest(
    String profileId,
    String requestId,
  ) async {
    final profile = _ref.read(serverProfilesProvider).where((p) => p.id == profileId).firstOrNull;
    if (profile == null || !profile.isControlPlaneOwner) return '当前不是所有者设备';
    final client = _clientFactory(
      profile.entryUrl ?? ServerProfile.entryUrlFromWs(profile.serverUrl),
      _identity.signer,
    );
    try {
      final creds = await _identity.credentialsFor(
        profileId,
        profile.deviceId!,
      );
      await client.rejectDevice(approver: creds, requestId: requestId);
      await refreshDevicesAndPending(profileId);
      return null;
    } on ControlApiException catch (e) {
      return _humanizeControlError(e);
    } finally {
      client.close();
    }
  }

  Future<String?> revokeDevice(String profileId, String deviceId) async {
    final profile = _ref.read(serverProfilesProvider).where((p) => p.id == profileId).firstOrNull;
    if (profile == null || !profile.isControlPlaneOwner) return '当前不是所有者设备';
    final client = _clientFactory(
      profile.entryUrl ?? ServerProfile.entryUrlFromWs(profile.serverUrl),
      _identity.signer,
    );
    try {
      final creds = await _identity.credentialsFor(
        profileId,
        profile.deviceId!,
      );
      await client.revokeDevice(creds: creds, deviceId: deviceId);
      await refreshDevicesAndPending(profileId);
      return null;
    } on ControlApiException catch (e) {
      return e.code == 'last_owner' ? '不能撤销最后一台所有者设备（请先批准另一台设备成为所有者）' : _humanizeControlError(e);
    } finally {
      client.close();
    }
  }

  // ---------------------------------------------------------------------------
  // Channel CRUD & CAS & migration (owner)
  // ---------------------------------------------------------------------------

  Future<ChannelOperationResult> createServerChannel(
    String profileId, {
    String? name,
    String? channelId,
    String? password,
  }) async {
    final profile = _requireOwnerProfile(profileId);
    final client = _clientFactory(
      profile.entryUrl ?? ServerProfile.entryUrlFromWs(profile.serverUrl),
      _identity.signer,
    );
    try {
      final creds = await _identity.credentialsFor(
        profileId,
        profile.deviceId!,
      );
      final res = await client.createChannel(
        creds: creds,
        name: name,
        channelId: channelId,
        password: password,
      );
      await syncFromServer(profileId, forceFull: true);
      return ChannelOperationResult.success(res.channel, '已在服务器上创建频道');
    } on ControlApiException catch (e) {
      return ChannelOperationResult.failure(
        _humanizeControlError(e),
        conflict: e.statusCode == 409,
      );
    } catch (e) {
      return ChannelOperationResult.failure('创建频道失败：$e');
    } finally {
      client.close();
    }
  }

  Future<ChannelOperationResult> renameServerChannel(
    String profileId,
    ChannelConfig local,
    String newName,
  ) async {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) return ChannelOperationResult.failure('频道名称不能为空');
    return _updateChannelCas(profileId, local, name: trimmed);
  }

  Future<ChannelOperationResult> rotateOrSetServerChannelPassword(
    String profileId,
    ChannelConfig local, {
    String? newPassword,
  }) async {
    return _updateChannelCas(
      profileId,
      local,
      password: newPassword,
      rotate: newPassword == null,
    );
  }

  Future<ChannelOperationResult> _updateChannelCas(
    String profileId,
    ChannelConfig local, {
    String? name,
    String? password,
    bool rotate = false,
  }) async {
    final profile = _requireOwnerProfile(profileId);
    final client = _openClient(_resolvedEntry(profile));
    try {
      final creds = await _identity.credentialsFor(
        profileId,
        profile.deviceId!,
      );
      final res = await client.updateChannel(
        creds: creds,
        channelId: local.channelId,
        ifMatch: local.revision,
        name: name,
        password: password,
        rotate: rotate,
      );
      await syncFromServer(profileId, forceFull: true);
      return ChannelOperationResult.success(
        res.channel,
        rotate || password != null ? '频道密码已轮换，其他在线所有者设备会自动收到新密码' : '频道已更新',
      );
    } on ControlApiException catch (e) {
      if (e.statusCode == 409) {
        // Pull latest so UI can show the newest name/password instead of blindly overwriting.
        try {
          final creds2 = await _identity.credentialsFor(
            profileId,
            profile.deviceId!,
          );
          final freshSync = await client.getSync(creds: creds2, since: 0);
          final remote = freshSync.channels.where((c) => c.channelId == local.channelId).firstOrNull;
          await syncFromServer(profileId, forceFull: true);
          if (remote != null) {
            return ChannelOperationResult.failure(
              '频道已被其他设备修改（最新名称：${remote.name}）。已同步最新配置，请确认后重试',
              conflict: true,
            );
          }
        } catch (_) {
          // Fall through to generic error below.
        }
      }
      return ChannelOperationResult.failure(
        _humanizeControlError(e),
        conflict: e.statusCode == 409,
      );
    } catch (e) {
      return ChannelOperationResult.failure('修改频道失败：$e');
    } finally {
      client.close();
    }
  }

  /// Two distinct semantics required by M3:
  /// - [removeLocalOnly] = 本机移除: removes from this device only; other devices and server keep the channel.
  /// - global delete (`globalDeleteServerChannel`): deletes on server, creates tombstone and revokes tickets.
  Future<void> removeChannelLocalOnly(
    String profileId,
    ChannelConfig local,
  ) async {
    await _ref.redux(channelsProvider).dispatchAsync(RemoveChannelAction(local.id));
    final deleted = _persistence.getControlDeletedChannelIds(profileId)..add(local.channelId);
    await _persistence.setControlDeletedChannelIds(profileId, deleted);
  }

  Future<ChannelOperationResult> globalDeleteServerChannel(
    String profileId,
    ChannelConfig local, {
    required String confirmName,
  }) async {
    final profile = _requireOwnerProfile(profileId);
    final client = _clientFactory(
      profile.entryUrl ?? ServerProfile.entryUrlFromWs(profile.serverUrl),
      _identity.signer,
    );
    try {
      final creds = await _identity.credentialsFor(
        profileId,
        profile.deviceId!,
      );
      await client.deleteChannel(
        creds: creds,
        channelId: local.channelId,
        ifMatch: local.revision,
        confirmName: confirmName,
      );
      await _persistence.setControlDeletedChannelIds(profileId, {
        ..._persistence.getControlDeletedChannelIds(profileId),
        local.channelId,
      });
      await syncFromServer(profileId, forceFull: true);
      return ChannelOperationResult(ok: true, message: '已从服务器全局删除该频道并吊销邀请票据');
    } on ControlApiException catch (e) {
      if (e.statusCode == 409) {
        await syncFromServer(profileId, forceFull: true);
        return ChannelOperationResult.failure(
          '频道已被他人更新或删除，已同步最新列表，请重试',
          conflict: true,
        );
      }
      return ChannelOperationResult.failure(_humanizeControlError(e));
    } finally {
      client.close();
    }
  }

  Future<({bool ok, String? message})> revokeChannelInvite(
    String profileId,
    String channelId,
    int inviteId,
  ) async {
    final profile = _requireOwnerProfile(profileId);
    final client = _openClient(_resolvedEntry(profile));
    try {
      final creds = await _identity.credentialsFor(
        profileId,
        profile.deviceId!,
      );
      await client.revokeInvite(
        creds: creds,
        channelId: channelId,
        inviteId: inviteId,
      );
      await syncFromServer(profileId, forceFull: true);
      return (ok: true, message: null);
    } on ControlApiException catch (e) {
      return (ok: false, message: _humanizeControlError(e));
    } catch (e) {
      return (ok: false, message: '撤销邀请失败：$e');
    } finally {
      client.close();
    }
  }

  Future<({String? ticket, String? message})> createChannelInvite(
    String profileId,
    String channelId, {
    int? expiresInSecs,
  }) async {
    final profile = _requireOwnerProfile(profileId);
    final client = _clientFactory(
      profile.entryUrl ?? ServerProfile.entryUrlFromWs(profile.serverUrl),
      _identity.signer,
    );
    try {
      final creds = await _identity.credentialsFor(
        profileId,
        profile.deviceId!,
      );
      final res = await client.createInvite(
        creds: creds,
        channelId: channelId,
        expiresInSecs: expiresInSecs,
      );
      return (ticket: res.ticket, message: null);
    } on ControlApiException catch (e) {
      return (ticket: null, message: _humanizeControlError(e));
    } catch (e) {
      return (ticket: null, message: '创建邀请失败：$e');
    } finally {
      client.close();
    }
  }

  /// M3 migration: uploads legacy local channels for this server into the server registry.
  /// Never silently overwrites differing passwords on same channelId — skips and reports conflict.
  Future<MigrationResult> migrateLocalChannelsToServer(
    String profileId,
    List<ChannelConfig> selected,
  ) async {
    final profile = _requireOwnerProfile(profileId);
    final client = _clientFactory(
      profile.entryUrl ?? ServerProfile.entryUrlFromWs(profile.serverUrl),
      _identity.signer,
    );
    var migrated = 0;
    final conflicts = <String>[];
    final errors = <String>[];
    try {
      final creds = await _identity.credentialsFor(
        profileId,
        profile.deviceId!,
      );
      for (final ch in selected) {
        if (ch.transport == 'mqtt' || ch.serverToken.startsWith('tkt_')) continue;
        try {
          await client.createChannel(
            creds: creds,
            name: ch.name,
            channelId: ch.channelId,
            password: ch.password,
          );
          // Mark migrated local channel as serverManaged; full sync reconciles ids.
          migrated++;
        } on ControlApiException catch (e) {
          if (e.code == 'channel_exists' || e.statusCode == 409) {
            conflicts.add(ch.name);
          } else {
            errors.add('${ch.name}: ${_humanizeControlError(e)}');
          }
        } catch (e) {
          errors.add('${ch.name}: $e');
        }
      }
      await syncFromServer(profileId, forceFull: true);
      return MigrationResult(
        migratedCount: migrated,
        conflictNames: conflicts,
        errorMessages: errors,
      );
    } finally {
      client.close();
    }
  }

  /// Finds unmigrated legacy local channels belonging to this profile/server URL.
  List<ChannelConfig> findUnmigratedLegacyChannels(String profileId) {
    final profile = _ref.read(serverProfilesProvider).where((p) => p.id == profileId).firstOrNull;
    if (profile == null) return const [];
    final normProfileWs = ChannelConfig.normalizeServerUrl(profile.serverUrl);
    return _ref
        .read(channelsProvider)
        .where(
          (c) =>
              !c.serverManaged &&
              c.transport == 'ws' &&
              !c.serverToken.startsWith('tkt_') &&
              (c.serverProfileId == profile.id || ChannelConfig.normalizeServerUrl(c.serverUrl) == normProfileWs),
        )
        .toList();
  }

  ServerProfile _requireOwnerProfile(String profileId) {
    final profile = _ref.read(serverProfilesProvider).where((p) => p.id == profileId).firstOrNull;
    if (profile == null || !profile.isControlPlaneOwner || stateFor(profileId).revoked) {
      throw StateError('该服务器当前不是已激活的所有者状态');
    }
    return profile;
  }

  void disposeAll() {
    for (final id in _pushTokens.keys.toList()) {
      _stopPush(id);
    }
    for (final t in _pollTimers.values) {
      t.cancel();
    }
    _pollTimers.clear();
  }

  Future<void> disconnectProfile(String profileId) async {
    _stopPush(profileId);
    _pollTimers.remove(profileId)?.cancel();
  }

  Future<void> clearDeviceIdentityOnRemove(String profileId) async {
    await disconnectProfile(profileId);
    await _identity.clearIdentity(profileId);
  }

  String _humanizeControlError(ControlApiException e) {
    switch (e.code) {
      case 'claim_closed':
      case 'claim_code_invalid':
        return '服务器已被认领：请让已连接的所有者在你的设备申请后点批准（无需认领码）。';
      case 'claim_code_required':
        return '服务器处于待认领状态，需要部署时输出的 6 位认领码（可在服务器上执行 reclaim 获取）。';
      case 'channel_exists':
        return '频道 ID 已存在，请换一个频道 ID 或先同步服务器频道。';
      case 'channel_tombstoned':
        return '该频道 ID 曾被全局删除，为避免误复活不能复用，请使用新频道 ID。';
      case 'last_owner':
        return '不能撤销最后一台所有者设备。';
      case 'device_revoked':
        return '本设备已被撤销访问权限。';
      case 'code_mismatch':
        return '验证码不正确，请核对后重新输入。';
      case 'invalid_approval_signature':
        return '批准签名验证失败（请确认验证码与目标设备公钥未变化）。';
      case 'request_not_pending':
        return '该申请已被处理或已过期。';
      case 'confirm_name_mismatch':
        return '输入的确认名称与频道名不一致。';
      default:
        return e.message;
    }
  }

  static String _uuid() => const Uuid().v4();

  static String _defaultDeviceLabel() {
    if (Platform.isAndroid) return 'Android 手机';
    if (Platform.isWindows) return 'Windows 电脑';
    if (Platform.isMacOS) return 'Mac';
    if (Platform.isLinux) return 'Linux 设备';
    if (Platform.isIOS) return 'iPhone/iPad';
    return 'Rmsend 设备';
  }

  static String _hostLabel(String entryUrl) {
    final uri = Uri.tryParse(entryUrl);
    if (uri == null) return entryUrl;
    return uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
  }
}

class SyncResultSummary {
  final bool ok;
  final String? message;
  final int revision;
  final int channelCount;
  final bool revoked;
  final ServerProfile? profile;

  const SyncResultSummary({
    required this.ok,
    this.message,
    this.revision = 0,
    this.channelCount = 0,
    this.revoked = false,
    this.profile,
  });
}

class MigrationResult {
  final int migratedCount;
  final List<String> conflictNames;
  final List<String> errorMessages;

  const MigrationResult({
    required this.migratedCount,
    required this.conflictNames,
    required this.errorMessages,
  });

  bool get hasIssues => conflictNames.isNotEmpty || errorMessages.isNotEmpty;
}

final controlPlaneProvider = NotifierProvider<ControlPlaneService, Map<String, ServerControlState>>((
  ref,
) {
  return ControlPlaneService(
    ref,
    ref.read(persistenceProvider),
    DeviceIdentityService.standard(),
  );
});
