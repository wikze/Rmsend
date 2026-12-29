import 'dart:convert';

import 'package:dart_mappable/dart_mappable.dart';
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:uuid/uuid.dart';

part 'channel_config.mapper.dart';

const defaultStunServers = ['stun:stun.miwifi.com:3478', 'stun:stun.qq.com:3478', 'stun:stun.chat.bilibili.com:3478'];
final _channelIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

/// Persisted configuration for a single signaling / relay channel.
@MappableClass()
class ChannelConfig with ChannelConfigMappable {
  final String id;
  final String name;
  final String serverUrl;
  final String channelId;
  final String password;
  final String serverToken;
  final bool isPersonal;
  final bool enabled;
  final List<String> stunServers;
  final String turnUrl;
  final String turnUsername;
  final String turnCredential;
  final String? serverProfileId;

  /// Server-assigned channel revision (0 for legacy/unsynced channels).
  final int revision;

  /// Monotonic password/key version from the server registry.
  final int keyVersion;

  /// True when this channel is managed by the server-level configuration registry.
  final bool serverManaged;

  final String transport;
  final int nameUpdatedAt;

  const ChannelConfig({
    required this.id,
    required this.name,
    required this.serverUrl,
    required this.channelId,
    this.password = '',
    this.serverToken = '',
    this.isPersonal = false,
    this.enabled = true,
    this.stunServers = defaultStunServers,
    this.turnUrl = '',
    this.turnUsername = '',
    this.turnCredential = '',
    this.serverProfileId,
    this.revision = 0,
    this.keyVersion = 0,
    this.serverManaged = false,
    this.transport = 'ws',
    this.nameUpdatedAt = 0,
  });

  static String normalizeStunUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    final lower = trimmed.toLowerCase();
    if (lower.startsWith('stun:') || lower.startsWith('stuns:')) {
      return trimmed;
    }
    return 'stun:$trimmed';
  }

  static List<String> normalizeTurnUrls(String raw) {
    return raw.split(RegExp(r'[,;\n]+')).map((e) => e.trim()).where((e) => e.isNotEmpty).map((item) {
      final lower = item.toLowerCase();
      if (lower.startsWith('turn:') || lower.startsWith('turns:')) {
        return item;
      }
      return 'turn:$item';
    }).toList();
  }

  static bool isValidChannelId(String id) => _channelIdPattern.hasMatch(id.trim());

  static bool isValidServerUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null) return false;
    return (uri.scheme == 'ws' || uri.scheme == 'wss') && uri.host.isNotEmpty;
  }

  static String normalizeServerUrl(String url) {
    final trimmed = url.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.scheme.isNotEmpty && uri.host.isNotEmpty) {
      final path = uri.path.replaceAll(RegExp(r'/+$'), '');
      final normalized = uri.replace(
        scheme: uri.scheme.toLowerCase(),
        host: uri.host.toLowerCase(),
        path: path,
      );
      return normalized.toString();
    }
    return trimmed.toLowerCase().replaceAll(RegExp(r'/+$'), '');
  }

  /// Whether this channel points at the same signaling server and channel ID as [other].
  bool matchesEndpoint(ChannelConfig other) {
    return normalizeServerUrl(serverUrl) == normalizeServerUrl(other.serverUrl) && channelId.trim() == other.channelId.trim();
  }

  /// Generates a shareable `rmsend://channel?d=...` URI.
  ///
  /// [includePersonalFlag] defaults to false in the share UI so exporting a
  /// channel for friends never grants automatic clipboard sync permissions.
  /// When [includeTurn] is false, TURN relay credentials are omitted so shared
  /// links prefer direct P2P without exposing relay quotas.
  /// When [overrideServerToken] is supplied, it replaces [serverToken] (used to
  /// emit scoped single-channel guest tickets instead of the master token).
  String toShareUri({
    required bool includePersonalFlag,
    bool includeTurn = true,
    String? overrideServerToken,
  }) {
    final payload = <String, dynamic>{
      'name': name,
      'serverUrl': serverUrl.trim(),
      'channelId': channelId.trim(),
      'password': password,
      'serverToken': overrideServerToken ?? serverToken,
      'isPersonal': includePersonalFlag ? isPersonal : false,
      'stunServers': stunServers.map((e) => e.trim()).where((e) => e.isNotEmpty).toList(),
      'turnUrl': includeTurn ? turnUrl.trim() : '',
      'turnUsername': includeTurn ? turnUsername : '',
      'turnCredential': includeTurn ? turnCredential : '',
      if (transport != 'ws') 'transport': transport,
      if (nameUpdatedAt > 0) 'nameUpdatedAt': nameUpdatedAt,
      if (revision > 0) 'revision': revision,
      if (keyVersion > 0) 'keyVersion': keyVersion,
      if (serverManaged) 'serverManaged': true,
    };
    final encoded = base64Url.encode(utf8.encode(jsonEncode(payload))).replaceAll('=', '');
    return 'rmsend://channel?d=$encoded';
  }

  static ChannelConfig? tryParseShareUri(String raw) {
    final trimmed = raw.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.scheme != 'rmsend' || uri.host != 'channel') {
      return null;
    }
    final encoded = uri.queryParameters['d'];
    if (encoded == null || encoded.isEmpty) {
      return null;
    }

    try {
      final padded = base64Url.normalize(encoded);
      final decoded = utf8.decode(base64Url.decode(padded));
      final map = jsonDecode(decoded);
      if (map is! Map<String, dynamic>) {
        return null;
      }

      final serverUrl = (map['serverUrl'] as String?)?.trim() ?? '';
      final channelId = (map['channelId'] as String?)?.trim() ?? '';
      if (!isValidServerUrl(serverUrl) || !isValidChannelId(channelId)) {
        return null;
      }

      final rawStun = map['stunServers'];
      final stunList = rawStun is List
          ? rawStun.whereType<String>().map((e) => e.trim()).where((e) => e.isNotEmpty).toList()
          : List<String>.from(defaultStunServers);

      final name = (map['name'] as String?)?.trim();
      final rawTransport = (map['transport'] as String?)?.trim();
      final transport = (rawTransport == 'mqtt') ? 'mqtt' : 'ws';
      return ChannelConfig(
        id: const Uuid().v4(),
        name: (name != null && name.isNotEmpty) ? name : channelId,
        serverUrl: serverUrl,
        channelId: channelId,
        password: (map['password'] as String?) ?? '',
        serverToken: (map['serverToken'] as String?) ?? '',
        isPersonal: map['isPersonal'] == true,
        enabled: true,
        stunServers: stunList.isNotEmpty ? stunList : List<String>.from(defaultStunServers),
        turnUrl: (map['turnUrl'] as String?)?.trim() ?? '',
        turnUsername: (map['turnUsername'] as String?) ?? '',
        turnCredential: (map['turnCredential'] as String?) ?? '',
        serverProfileId: null,
        revision: (map['revision'] as num?)?.toInt() ?? 0,
        keyVersion: (map['keyVersion'] as num?)?.toInt() ?? 0,
        serverManaged: map['serverManaged'] == true,
        transport: transport,
        nameUpdatedAt: (map['nameUpdatedAt'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return null;
    }
  }

  /// Builds ICE server configs for WebRTC (STUN first, optional TURN relay fallback).
  List<IceServerConfig> toIceServers() {
    final result = <IceServerConfig>[];
    final normalizedStuns = stunServers.map(normalizeStunUrl).where((e) => e.isNotEmpty).toList();
    // Move Google STUN last so mainland China networks don't stall on blocked endpoints first.
    final stuns = [
      ...normalizedStuns.where((e) => !e.toLowerCase().contains('stun.l.google.com')),
      ...normalizedStuns.where((e) => e.toLowerCase().contains('stun.l.google.com')),
    ];
    if (stuns.isNotEmpty) {
      result.add(IceServerConfig(urls: stuns));
    }
    final turns = normalizeTurnUrls(turnUrl);
    if (turns.isNotEmpty) {
      result.add(
        IceServerConfig(
          urls: turns,
          username: turnUsername.isNotEmpty ? turnUsername : null,
          credential: turnCredential.isNotEmpty ? turnCredential : null,
        ),
      );
    }
    return result;
  }

  /// A signature covering connection-relevant fields; when this changes,
  /// the signaling manager restarts the channel connection.
  /// Channel display `name` is intentionally excluded so renames apply live.
  String get connectionSignature => jsonEncode([
    serverUrl.trim(),
    channelId.trim(),
    password,
    serverToken,
    enabled,
    isPersonal,
    stunServers,
    turnUrl.trim(),
    turnUsername,
    turnCredential,
    transport,
    keyVersion,
    serverManaged,
  ]);
}
