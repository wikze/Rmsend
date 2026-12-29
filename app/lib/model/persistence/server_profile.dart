import 'dart:convert';

import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_isolates/rust/api/crypto.dart' as crypto;
import 'package:uuid/uuid.dart';

const _uuid = Uuid();

sealed class ServerUriParseResult {
  const ServerUriParseResult();
}

class PlainServerUri extends ServerUriParseResult {
  final ServerProfile profile;

  /// Optional one-time deployment claim code (present in `install.sh` import links).
  final String? claimCode;

  const PlainServerUri(this.profile, {this.claimCode});
}

class EncryptedServerUri extends ServerUriParseResult {
  final String encodedPayload;

  const EncryptedServerUri(this.encodedPayload);
}

/// Persisted self-hosted signaling server profile reusable across multiple channels.
///
/// External friend-shared channels (`serverProfileId == null`) are deliberately
/// excluded from this list so users never accidentally reuse a stranger's server
/// or leak its token.
class ServerProfile {
  final String id;
  final String name;
  final String serverUrl;
  final String serverToken;
  final List<String> stunServers;
  final String turnUrl;
  final String turnUsername;
  final String turnCredential;
  final int createdAtMs;

  /// Remote instance `serverId` from `/.well-known/rmsend` (null for legacy profiles).
  final String? serverId;

  /// Registered control-plane device ID on this instance (this device's ID).
  final String? deviceId;

  /// Role on the remote instance: `owner`, `guest`, `pending`, or `null`/`legacy` for legacy profiles.
  final String? role;

  /// Last applied server configuration revision.
  final int configRevision;

  /// HTTP(S) entry URL (e.g. `https://1.2.3.4:3443`), used for control-plane calls.
  final String? entryUrl;

  /// Cached summary of remote channel IDs known to this profile.
  final List<String> remoteChannelSummaries;

  const ServerProfile({
    required this.id,
    required this.name,
    required this.serverUrl,
    this.serverToken = '',
    this.stunServers = defaultStunServers,
    this.turnUrl = '',
    this.turnUsername = '',
    this.turnCredential = '',
    this.createdAtMs = 0,
    this.serverId,
    this.deviceId,
    this.role,
    this.configRevision = 0,
    this.entryUrl,
    this.remoteChannelSummaries = const [],
  });

  String get displayHost {
    final uri = Uri.tryParse(serverUrl.trim());
    if (uri != null && uri.host.isNotEmpty) {
      return uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
    }
    return serverUrl.trim();
  }

  bool get hasAccessToken => serverToken.trim().isNotEmpty;

  bool get hasTurn => turnUrl.trim().isNotEmpty;

  bool get isControlPlaneOwner => serverId != null && role == 'owner' && deviceId != null;

  bool get isControlPlaneManaged => serverId != null;

  ServerProfile copyWith({
    String? id,
    String? name,
    String? serverUrl,
    String? serverToken,
    List<String>? stunServers,
    String? turnUrl,
    String? turnUsername,
    String? turnCredential,
    int? createdAtMs,
    String? serverId,
    String? deviceId,
    String? role,
    int? configRevision,
    String? entryUrl,
    List<String>? remoteChannelSummaries,
  }) {
    return ServerProfile(
      id: id ?? this.id,
      name: name ?? this.name,
      serverUrl: serverUrl ?? this.serverUrl,
      serverToken: serverToken ?? this.serverToken,
      stunServers: stunServers ?? this.stunServers,
      turnUrl: turnUrl ?? this.turnUrl,
      turnUsername: turnUsername ?? this.turnUsername,
      turnCredential: turnCredential ?? this.turnCredential,
      createdAtMs: createdAtMs ?? this.createdAtMs,
      serverId: serverId ?? this.serverId,
      deviceId: deviceId ?? this.deviceId,
      role: role ?? this.role,
      configRevision: configRevision ?? this.configRevision,
      entryUrl: entryUrl ?? this.entryUrl,
      remoteChannelSummaries: remoteChannelSummaries ?? this.remoteChannelSummaries,
    );
  }

  /// Explicit copy helper for nullable fields where passing `null` must clear them.
  ServerProfile copyWithNullable({
    String? serverId,
    bool clearServerId = false,
    String? deviceId,
    bool clearDeviceId = false,
    String? role,
    bool clearRole = false,
    String? entryUrl,
    bool clearEntryUrl = false,
  }) {
    return ServerProfile(
      id: id,
      name: name,
      serverUrl: serverUrl,
      serverToken: serverToken,
      stunServers: stunServers,
      turnUrl: turnUrl,
      turnUsername: turnUsername,
      turnCredential: turnCredential,
      createdAtMs: createdAtMs,
      serverId: clearServerId ? null : (serverId ?? this.serverId),
      deviceId: clearDeviceId ? null : (deviceId ?? this.deviceId),
      role: clearRole ? null : (role ?? this.role),
      configRevision: configRevision,
      entryUrl: clearEntryUrl ? null : (entryUrl ?? this.entryUrl),
      remoteChannelSummaries: remoteChannelSummaries,
    );
  }

  Map<String, dynamic> toPayloadMap() => {
    'name': name.trim(),
    'serverUrl': serverUrl.trim(),
    'serverToken': serverToken.trim(),
    'stunServers': stunServers.map((e) => e.trim()).where((e) => e.isNotEmpty).toList(),
    'turnUrl': turnUrl.trim(),
    'turnUsername': turnUsername.trim(),
    'turnCredential': turnCredential,
  };

  Map<String, dynamic> toJson() => {
    'id': id,
    ...toPayloadMap(),
    'createdAtMs': createdAtMs,
    if (serverId != null) 'serverId': serverId,
    if (deviceId != null) 'deviceId': deviceId,
    if (role != null) 'role': role,
    'configRevision': configRevision,
    if (entryUrl != null) 'entryUrl': entryUrl,
    if (remoteChannelSummaries.isNotEmpty) 'remoteChannelSummaries': remoteChannelSummaries,
  };

  /// `serverUrl` is normalized to a `wss://...` WebSocket signaling URL.
  /// Import links produced by `install.sh` use `https://...` entry URLs in `serverUrl`;
  /// convert them to WebSocket and preserve the HTTPS origin in `entryUrl`.
  /// Converts an HTTP(S) entry URL into its WebSocket signaling URL (`wss://host/rmsend/v1/ws`).
  static String wsUrlFromEntry(String entryUrl) {
    final uri = Uri.parse(entryUrl.trim());
    final scheme = uri.scheme == 'https' ? 'wss' : 'ws';
    final cleanPath = uri.path.replaceAll(RegExp(r'/+$'), '');
    final wsPath = cleanPath.endsWith('/ws') ? cleanPath : (cleanPath.isEmpty ? '/rmsend/v1/ws' : '$cleanPath/rmsend/v1/ws');
    return Uri(scheme: scheme, host: uri.host, port: uri.hasPort ? uri.port : null, path: wsPath).toString();
  }

  static String entryUrlFromWs(String wsUrl) {
    final uri = Uri.parse(wsUrl.trim());
    final scheme = uri.scheme == 'wss' ? 'https' : 'http';
    final cleanPath = uri.path.replaceAll(RegExp(r'/+$'), '');
    final basePath = cleanPath == '/rmsend/v1/ws' || cleanPath == '/v1/ws' ? '' : cleanPath;
    return Uri(
      scheme: scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: basePath.isEmpty ? null : basePath,
    ).toString().replaceAll(RegExp(r'/+$'), '');
  }

  static String _normalizeWsUrl(String raw) {
    final trimmed = raw.trim().replaceAll(RegExp(r'/+$'), '');
    if (trimmed.startsWith('https://')) {
      final uri = Uri.parse(trimmed);
      final p = uri.path;
      final path = (p.isEmpty || p == '/') ? '/rmsend/v1/ws' : p;
      return Uri(scheme: 'wss', host: uri.host, port: uri.hasPort ? uri.port : null, path: path).toString();
    }
    return trimmed;
  }

  factory ServerProfile.fromJson(Map<String, dynamic> json) {
    final rawServerUrl = (json['serverUrl'] as String?)?.trim() ?? '';
    final rawEntryUrl = (json['entryUrl'] as String?)?.trim();
    final inferredEntry = (rawEntryUrl != null && rawEntryUrl.isNotEmpty)
        ? rawEntryUrl
        : (rawServerUrl.startsWith('https://') ? rawServerUrl.replaceAll(RegExp(r'/+$'), '') : null);
    final serverUrl = _normalizeWsUrl(rawServerUrl);
    if (!ChannelConfig.isValidServerUrl(serverUrl)) {
      throw const FormatException('Invalid serverUrl');
    }
    final rawId = (json['id'] as String?)?.trim();
    final rawName = (json['name'] as String?)?.trim();
    final rawStun = json['stunServers'];
    final stunList = rawStun is List
        ? rawStun.whereType<String>().map((e) => e.trim()).where((e) => e.isNotEmpty).toList()
        : List<String>.from(defaultStunServers);
    final createdRaw = json['createdAtMs'];
    final uri = Uri.tryParse(serverUrl);
    final fallbackName = (uri != null && uri.host.isNotEmpty) ? uri.host : serverUrl;

    return ServerProfile(
      id: (rawId != null && rawId.isNotEmpty) ? rawId : _uuid.v4(),
      name: (rawName != null && rawName.isNotEmpty) ? rawName : fallbackName,
      serverUrl: serverUrl,
      serverToken: ((json['serverToken'] as String?) ?? '').trim(),
      stunServers: stunList.isNotEmpty ? stunList : List<String>.from(defaultStunServers),
      turnUrl: ((json['turnUrl'] as String?) ?? '').trim(),
      turnUsername: ((json['turnUsername'] as String?) ?? '').trim(),
      turnCredential: (json['turnCredential'] as String?) ?? '',
      createdAtMs: createdRaw is num ? createdRaw.toInt() : 0,
      serverId: (json['serverId'] as String?)?.trim().isNotEmpty == true ? (json['serverId'] as String).trim() : null,
      deviceId: (json['deviceId'] as String?)?.trim().isNotEmpty == true ? (json['deviceId'] as String).trim() : null,
      role: (json['role'] as String?)?.trim().isNotEmpty == true ? (json['role'] as String).trim() : null,
      configRevision: json['configRevision'] is num ? (json['configRevision'] as num).toInt() : 0,
      entryUrl: inferredEntry,
      remoteChannelSummaries: json['remoteChannelSummaries'] is List
          ? (json['remoteChannelSummaries'] as List).whereType<String>().toList()
          : const [],
    );
  }

  /// Plaintext config string for direct terminal-to-app import (`rmsend://server?d=...`).
  String toPlainShareUri() {
    final encoded = base64Url.encode(utf8.encode(jsonEncode(toPayloadMap()))).replaceAll('=', '');
    return 'rmsend://server?d=$encoded';
  }

  /// Password-encrypted config string safe for backups/notes (`rmsend://server?e=...`).
  Future<String> toEncryptedShareUri(String securityPassword) async {
    final encoded = await crypto.encryptServerConfig(
      password: securityPassword,
      plaintext: jsonEncode(toPayloadMap()),
    );
    return 'rmsend://server?e=$encoded';
  }

  static ServerUriParseResult? tryParseUri(String raw) {
    final trimmed = raw.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.scheme != 'rmsend' || uri.host != 'server') {
      return null;
    }

    final encrypted = uri.queryParameters['e'];
    if (encrypted != null && encrypted.trim().isNotEmpty) {
      return EncryptedServerUri(encrypted.trim());
    }

    final plain = uri.queryParameters['d'];
    if (plain == null || plain.trim().isEmpty) {
      return null;
    }

    try {
      final padded = base64Url.normalize(plain.trim());
      final decoded = utf8.decode(base64Url.decode(padded));
      final map = jsonDecode(decoded);
      if (map is! Map<String, dynamic>) {
        return null;
      }
      final profile = ServerProfile.fromJson({
        ...map,
        'id': _uuid.v4(),
        'createdAtMs': DateTime.now().millisecondsSinceEpoch,
      });
      final claimCode = (map['claimCode'] as String?)?.trim();
      return PlainServerUri(profile, claimCode: (claimCode != null && claimCode.isNotEmpty) ? claimCode : null);
    } catch (_) {
      return null;
    }
  }

  static Future<ServerProfile> decryptEncryptedUri(String encodedPayload, String securityPassword) async {
    final jsonText = await crypto.decryptServerConfig(
      password: securityPassword,
      encoded: encodedPayload,
    );
    final map = jsonDecode(jsonText);
    if (map is! Map<String, dynamic>) {
      throw const FormatException('解密后的服务器配置格式无效');
    }
    return ServerProfile.fromJson({
      ...map,
      'id': _uuid.v4(),
      'createdAtMs': DateTime.now().millisecondsSinceEpoch,
    });
  }
}
