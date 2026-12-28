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

  const PlainServerUri(this.profile);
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
  };

  factory ServerProfile.fromJson(Map<String, dynamic> json) {
    final serverUrl = (json['serverUrl'] as String?)?.trim() ?? '';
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
      return PlainServerUri(profile);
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
