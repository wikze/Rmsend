import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto_pkg;

const String kControlAuthPrefix = 'rmsend-auth-v1';
const String kApprovePrefix = 'rmsend-approve-v1';

typedef Sha256HexFunction = String Function(List<int> bytes);

String defaultSha256Hex(List<int> bytes) => crypto_pkg.sha256.convert(bytes).toString();

/// Builds the canonical request message signed by the Ed25519 device key.
String buildControlAuthMessage({
  required String method,
  required String path,
  required List<int> bodyBytes,
  required int timestampSecs,
  Sha256HexFunction sha256Hex = defaultSha256Hex,
}) {
  final bodyHash = sha256Hex(bodyBytes);
  return '$kControlAuthPrefix\n$method\n$path\n$bodyHash\n$timestampSecs';
}

/// Synchronous canonical builder when body hash is already computed.
String buildControlAuthMessageFromHash({
  required String method,
  required String path,
  required String bodySha256Hex,
  required int timestampSecs,
}) {
  return '$kControlAuthPrefix\n$method\n$path\n$bodySha256Hex\n$timestampSecs';
}

/// Builds the canonical approval string signed by the approving owner key.
String buildApprovalMessage({
  required String serverId,
  required String requestId,
  required String code,
  required String targetPublicKeyPem,
}) {
  return '$kApprovePrefix\n$serverId\n$requestId\n${code.trim()}\n${targetPublicKeyPem.trim()}';
}

String base64UrlNoPad(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

/// Thrown by [ControlPlaneClient] on non-2xx responses or network/TLS failures.
class ControlApiException implements Exception {
  final int? statusCode;
  final String code;
  final String message;
  final Map<String, dynamic> extra;
  final Object? cause;

  const ControlApiException({
    required this.statusCode,
    required this.code,
    required this.message,
    this.extra = const {},
    this.cause,
  });

  int? get currentRevision => (extra['currentRevision'] as num?)?.toInt();
  bool get resetRequired => extra['resetRequired'] == true || code == 'revision_ahead';
  bool get isDeviceRevoked => code == 'device_revoked' || (statusCode == 403 && code != 'last_owner');

  Map<String, dynamic>? get conflictChannel {
    final ch = extra['channel'];
    return ch is Map<String, dynamic> ? ch : null;
  }

  @override
  String toString() => message.isNotEmpty ? message : '服务器请求失败 (${statusCode ?? "网络错误"}: $code)';
}

class CapabilityDocument {
  final String serverId;
  final int apiVersion;
  final String? wsUrl;
  final String? entryUrl;
  final int relayMaxBytes;
  final String claim; // "open" | "closed"
  final Map<String, dynamic> capabilities;

  const CapabilityDocument({
    required this.serverId,
    required this.apiVersion,
    this.wsUrl,
    this.entryUrl,
    this.relayMaxBytes = 0,
    required this.claim,
    this.capabilities = const {},
  });

  bool get claimOpen => claim == 'open';

  factory CapabilityDocument.fromJson(Map<String, dynamic> json) {
    return CapabilityDocument(
      serverId: (json['serverId'] as String?) ?? '',
      apiVersion: (json['apiVersion'] as num?)?.toInt() ?? 0,
      wsUrl: json['wsUrl'] as String?,
      entryUrl: json['entryUrl'] as String?,
      relayMaxBytes: (json['relayMaxBytes'] as num?)?.toInt() ?? 0,
      claim: (json['claim'] as String?) ?? 'closed',
      capabilities: json['capabilities'] is Map<String, dynamic> ? json['capabilities'] as Map<String, dynamic> : const {},
    );
  }
}

class RemoteChannel {
  final String channelId;
  final String name;
  final String password;
  final int keyVersion;
  final int revision;
  final int? deletedAt;
  final int createdAt;
  final int updatedAt;

  const RemoteChannel({
    required this.channelId,
    required this.name,
    required this.password,
    this.keyVersion = 1,
    this.revision = 0,
    this.deletedAt,
    this.createdAt = 0,
    this.updatedAt = 0,
  });

  bool get isDeleted => deletedAt != null;

  factory RemoteChannel.fromJson(Map<String, dynamic> json) {
    return RemoteChannel(
      channelId: (json['channelId'] as String?) ?? '',
      name: (json['name'] as String?) ?? '',
      password: (json['password'] as String?) ?? '',
      keyVersion: (json['keyVersion'] as num?)?.toInt() ?? 1,
      revision: (json['revision'] as num?)?.toInt() ?? 0,
      deletedAt: (json['deletedAt'] as num?)?.toInt(),
      createdAt: (json['createdAt'] as num?)?.toInt() ?? 0,
      updatedAt: (json['updatedAt'] as num?)?.toInt() ?? 0,
    );
  }
}

class SyncEvent {
  final int seq;
  final int revision;
  final String op;
  final String? channelId;
  final Map<String, dynamic> payload;

  const SyncEvent({
    required this.seq,
    required this.revision,
    required this.op,
    this.channelId,
    required this.payload,
  });

  factory SyncEvent.fromJson(Map<String, dynamic> json) {
    return SyncEvent(
      seq: (json['seq'] as num?)?.toInt() ?? 0,
      revision: (json['revision'] as num?)?.toInt() ?? 0,
      op: (json['op'] as String?) ?? '',
      channelId: json['channelId'] as String?,
      payload: json['payload'] is Map<String, dynamic> ? json['payload'] as Map<String, dynamic> : const {},
    );
  }
}

class SyncResponse {
  final String serverId;
  final int revision;
  final bool reset;
  final String? entryUrl;
  final String? wsUrl;
  final List<RemoteChannel> channels;
  final List<String> tombstoneChannelIds;
  final List<SyncEvent> events;

  const SyncResponse({
    required this.serverId,
    required this.revision,
    required this.reset,
    this.entryUrl,
    this.wsUrl,
    this.channels = const [],
    this.tombstoneChannelIds = const [],
    this.events = const [],
  });

  factory SyncResponse.fromJson(Map<String, dynamic> json) {
    final tombstones = <String>[];
    if (json['tombstones'] is List) {
      for (final t in json['tombstones'] as List) {
        if (t is Map && t['channelId'] is String) tombstones.add(t['channelId'] as String);
      }
    }
    final events = <SyncEvent>[];
    if (json['events'] is List) {
      for (final e in json['events'] as List) {
        if (e is Map<String, dynamic>) events.add(SyncEvent.fromJson(e));
      }
    }
    final channels = <RemoteChannel>[];
    if (json['channels'] is List) {
      for (final c in json['channels'] as List) {
        if (c is Map<String, dynamic>) channels.add(RemoteChannel.fromJson(c));
      }
    }
    return SyncResponse(
      serverId: (json['serverId'] as String?) ?? '',
      revision: (json['revision'] as num?)?.toInt() ?? 0,
      reset: json['reset'] == true,
      entryUrl: json['entryUrl'] as String?,
      wsUrl: json['wsUrl'] as String?,
      channels: channels,
      tombstoneChannelIds: tombstones,
      events: events,
    );
  }
}

class DeviceRegistrationResult {
  final String status; // active | pending
  final String role; // owner
  final String deviceId;
  final String serverId;
  final String? requestId;
  final String? verificationCode;
  final int? expiresAt;

  const DeviceRegistrationResult({
    required this.status,
    required this.role,
    required this.deviceId,
    required this.serverId,
    this.requestId,
    this.verificationCode,
    this.expiresAt,
  });

  bool get isActive => status == 'active';
  bool get isPending => status == 'pending';

  factory DeviceRegistrationResult.fromJson(Map<String, dynamic> json) {
    return DeviceRegistrationResult(
      status: (json['status'] as String?) ?? '',
      role: (json['role'] as String?) ?? 'owner',
      deviceId: (json['deviceId'] as String?) ?? '',
      serverId: (json['serverId'] as String?) ?? '',
      requestId: json['requestId'] as String?,
      verificationCode: json['verificationCode'] as String?,
      expiresAt: (json['expiresAt'] as num?)?.toInt(),
    );
  }
}

/// Credentials for signing requests with a registered device.
class DeviceAuthCredentials {
  final String deviceId;
  final String privateKeyPem;

  const DeviceAuthCredentials({required this.deviceId, required this.privateKeyPem});
}

typedef SignBytesFunction = Future<List<int>> Function(String privateKeyPem, List<int> message);

/// Result of probing a server entry URL (`/.well-known/rmsend`, falling back to `/health`).
enum DiscoveryErrorKind { dns, tcp, tlsUntrusted, tlsExpired, notRmsend, legacyServer, outdatedVersion, timeout, httpError }

class DiscoveryResult {
  final bool ok;
  final String probedEntryUrl;
  final CapabilityDocument? document;

  /// True when the server responded on `/health` but lacks `/.well-known/rmsend` (old binary).
  final bool isLegacyServer;
  final DiscoveryErrorKind? errorKind;
  final String message;

  const DiscoveryResult._({
    required this.ok,
    required this.probedEntryUrl,
    this.document,
    this.isLegacyServer = false,
    this.errorKind,
    this.message = '',
  });

  factory DiscoveryResult.success(String entry, CapabilityDocument doc) =>
      DiscoveryResult._(ok: true, probedEntryUrl: entry, document: doc, message: '已连接 Rmsend 服务器');

  factory DiscoveryResult.legacy(String entry) => DiscoveryResult._(
    ok: true,
    probedEntryUrl: entry,
    isLegacyServer: true,
    errorKind: DiscoveryErrorKind.legacyServer,
    message: '检测到旧版 Rmsend 服务端（无配置同步能力），请使用频道分享链接或升级服务器',
  );

  factory DiscoveryResult.failure(String entry, DiscoveryErrorKind kind, String message) =>
      DiscoveryResult._(ok: false, probedEntryUrl: entry, errorKind: kind, message: message);
}

/// Factory to build custom [HttpClient] instances (for tests or local CA injection).
typedef HttpClientFactory = HttpClient Function();

/// Control-plane HTTP client. Pure `dart:io` HttpClient with strict TLS by default.
class ControlPlaneClient {
  final String entryUrl;
  final HttpClient _http;
  final SignBytesFunction? _signer;
  final Sha256HexFunction _sha256Hex;
  final Duration timeout;
  final Random _rng = Random.secure();

  ControlPlaneClient({
    required this.entryUrl,
    HttpClient? httpClient,
    HttpClientFactory? httpClientFactory,
    SignBytesFunction? signer,
    Sha256HexFunction sha256Hex = defaultSha256Hex,
    this.timeout = const Duration(seconds: 12),
  }) : _http = httpClient ?? httpClientFactory?.call() ?? HttpClient(),
       _signer = signer,
       _sha256Hex = sha256Hex {
    _http.badCertificateCallback = (_, _, _) => false;
  }

  void close({bool force = false}) => _http.close(force: force);

  Uri _uri(String pathAndQuery) {
    final base = Uri.parse(entryUrl.replaceAll(RegExp(r'/+$'), ''));
    final rel = pathAndQuery.startsWith('/') ? pathAndQuery.substring(1) : pathAndQuery;
    return base.resolve(rel);
  }

  Future<Map<String, String>> buildSignedHeaders({
    required DeviceAuthCredentials creds,
    required String method,
    required String path,
    required List<int> body,
    required bool includeNonce,
  }) async {
    final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final canonical = buildControlAuthMessage(method: method, path: path, bodyBytes: body, timestampSecs: ts, sha256Hex: _sha256Hex);
    final sigBytes = await _signer!(creds.privateKeyPem, utf8.encode(canonical));
    final headers = <String, String>{
      'X-Rmsend-Device': creds.deviceId,
      'X-Rmsend-Timestamp': '$ts',
      'X-Rmsend-Signature': base64UrlNoPad(sigBytes),
      'Content-Type': 'application/json',
      'Accept': 'application/json',
    };
    if (includeNonce) {
      headers['X-Rmsend-Nonce'] = base64UrlNoPad(List<int>.generate(18, (_) => _rng.nextInt(256)));
    }
    return headers;
  }

  Future<dynamic> _send({
    required String method,
    required String pathAndQuery,
    Map<String, dynamic>? bodyMap,
    DeviceAuthCredentials? creds,
    int? ifMatch,
  }) async {
    final pathOnly = pathAndQuery.split('?').first;
    final bodyBytes = (bodyMap == null || (method == 'GET')) ? <int>[] : utf8.encode(jsonEncode(bodyMap));
    Map<String, String> headers = {'Accept': 'application/json'};
    if (bodyBytes.isNotEmpty) headers['Content-Type'] = 'application/json';
    if (creds != null) {
      if (_signer == null) throw ArgumentError('signer is required for authenticated calls');
      headers = await buildSignedHeaders(
        creds: creds,
        method: method,
        path: pathOnly,
        body: bodyBytes,
        includeNonce: method != 'GET',
      );
    }
    if (ifMatch != null) headers['If-Match'] = '$ifMatch';

    HttpClientRequest request;
    try {
      request = await _http.openUrl(method, _uri(pathAndQuery)).timeout(timeout);
    } on SocketException catch (e) {
      throw _mapSocketError(e);
    } on TimeoutException catch (e) {
      throw ControlApiException(statusCode: null, code: 'timeout', message: '连接服务器超时，请检查地址、端口或网络', cause: e);
    } on HandshakeException catch (e) {
      throw ControlApiException(statusCode: null, code: 'tls_error', message: 'TLS 证书校验失败：${e.message}（请检查证书有效期或设备时间）', cause: e);
    } on HttpException catch (e) {
      throw ControlApiException(statusCode: null, code: 'http_error', message: 'HTTP 连接失败：${e.message}', cause: e);
    }
    headers.forEach(request.headers.set);
    if (bodyBytes.isNotEmpty) {
      request.contentLength = bodyBytes.length;
      request.add(bodyBytes);
    }

    HttpClientResponse response;
    List<int> responseBytes;
    try {
      response = await request.close().timeout(timeout);
      responseBytes = await response
          .fold<List<int>>(<int>[], (acc, chunk) {
            acc.addAll(chunk);
            return acc;
          })
          .timeout(timeout);
    } on SocketException catch (e) {
      throw _mapSocketError(e);
    } on HandshakeException catch (e) {
      throw ControlApiException(statusCode: null, code: 'tls_error', message: 'TLS 证书校验失败：${e.message}', cause: e);
    } on TimeoutException catch (e) {
      throw ControlApiException(statusCode: null, code: 'timeout', message: '服务器响应超时', cause: e);
    }

    final bodyText = utf8.decode(responseBytes, allowMalformed: true);
    dynamic decoded;
    if (bodyText.trim().isNotEmpty) {
      try {
        decoded = jsonDecode(bodyText);
      } catch (_) {
        decoded = bodyText;
      }
    }
    if (response.statusCode >= 200 && response.statusCode < 300) {
      return decoded;
    }
    final map = decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
    final code = (map['error'] as String?) ?? 'http_${response.statusCode}';
    final msg = (map['message'] as String?) ?? _defaultErrorMessage(response.statusCode);
    throw ControlApiException(
      statusCode: response.statusCode,
      code: code,
      message: msg,
      extra: map,
    );
  }

  ControlApiException _mapSocketError(SocketException e) {
    final osError = e.osError;
    final desc = (osError?.message ?? e.message).toLowerCase();
    if (desc.contains('failed host lookup') ||
        desc.contains('no such host') ||
        desc.contains('name or service not known') ||
        desc.contains('getaddrinfo')) {
      return ControlApiException(statusCode: null, code: 'dns_error', message: '域名解析失败：请检查服务器域名或 IP 是否填写正确', cause: e);
    }
    return ControlApiException(statusCode: null, code: 'tcp_error', message: '无法连接到服务器（TCP 连接被拒绝或不可达），请确认服务已启动且端口已放行', cause: e);
  }

  String _defaultErrorMessage(int status) {
    switch (status) {
      case 401:
        return '设备认证失败或凭据无效';
      case 403:
        return '没有权限执行此操作（设备可能已被撤销或不是所有者）';
      case 404:
        return '接口或资源不存在';
      case 409:
        return '操作冲突：状态已变化，请刷新后重试';
      case 413:
        return '请求内容过大';
      default:
        return '服务器返回错误 ($status)';
    }
  }

  /// Probes `/.well-known/rmsend` and falls back to `/health` to detect legacy servers.
  static Future<DiscoveryResult> probe({
    required String entryUrl,
    HttpClient? httpClient,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final client = httpClient ?? HttpClient();
    final owned = httpClient == null;
    client.badCertificateCallback = (_, _, _) => false;
    final normalized = entryUrl.trim().replaceAll(RegExp(r'/+$'), '');
    try {
      final uri = Uri.parse(normalized).resolve('/.well-known/rmsend'.substring(1));
      // Keep explicit non-root paths out: capabilities live at well-known root.
      final rootWellKnown = uri.replace(path: '/.well-known/rmsend', queryParameters: {});
      final req = await client.getUrl(rootWellKnown).timeout(timeout);
      final resp = await req.close().timeout(timeout);
      final text = await resp.transform(utf8.decoder).join().timeout(timeout);
      if (resp.statusCode == 200) {
        try {
          final map = jsonDecode(text);
          if (map is Map<String, dynamic> && map['serverId'] is String && map['apiVersion'] != null) {
            return DiscoveryResult.success(normalized, CapabilityDocument.fromJson(map));
          }
          return DiscoveryResult.failure(normalized, DiscoveryErrorKind.notRmsend, '响应不是有效的 Rmsend 能力文档');
        } catch (_) {
          return DiscoveryResult.failure(normalized, DiscoveryErrorKind.notRmsend, '响应不是有效的 Rmsend 能力文档');
        }
      }
      if (resp.statusCode == 404) {
        // Legacy fallback probe: /health
        try {
          final hreq = await client.getUrl(Uri.parse('$normalized/health')).timeout(timeout);
          final hresp = await hreq.close().timeout(timeout);
          await hresp.drain<void>();
          if (hresp.statusCode == 200) {
            return DiscoveryResult.legacy(normalized);
          }
        } catch (_) {}
        return DiscoveryResult.failure(normalized, DiscoveryErrorKind.notRmsend, '未找到 Rmsend 服务（/.well-known/rmsend 返回 404）');
      }
      return DiscoveryResult.failure(normalized, DiscoveryErrorKind.httpError, '能力探测失败（HTTP ${resp.statusCode}）');
    } on TimeoutException {
      return DiscoveryResult.failure(normalized, DiscoveryErrorKind.timeout, '连接超时：请检查服务器地址、端口或防火墙');
    } on HandshakeException catch (e) {
      final msg = e.message.toLowerCase();
      final expired = msg.contains('expired');
      return DiscoveryResult.failure(
        normalized,
        expired ? DiscoveryErrorKind.tlsExpired : DiscoveryErrorKind.tlsUntrusted,
        expired ? '服务器证书已过期，请更新服务器证书后重试' : 'TLS 证书不受信任：请确认使用受信任证书（如 Let\'s Encrypt），不要使用自签名证书',
      );
    } on SocketException catch (e) {
      final desc = '${e.message} ${e.osError?.message ?? ''}'.toLowerCase();
      if (desc.contains('lookup') || desc.contains('no such host') || desc.contains('name or service')) {
        return DiscoveryResult.failure(normalized, DiscoveryErrorKind.dns, '域名解析失败（DNS）：请检查地址拼写');
      }
      return DiscoveryResult.failure(normalized, DiscoveryErrorKind.tcp, '无法连接服务器端口：请确认服务正在运行且安全组/防火墙已放行该端口');
    } catch (e) {
      return DiscoveryResult.failure(normalized, DiscoveryErrorKind.tcp, '连接失败：$e');
    } finally {
      if (owned) client.close(force: true);
    }
  }

  // ---- API methods ----

  Future<CapabilityDocument> getWellKnown() async {
    final data = await _send(method: 'GET', pathAndQuery: '/.well-known/rmsend');
    return CapabilityDocument.fromJson(data as Map<String, dynamic>);
  }

  Future<DeviceRegistrationResult> registerDevice({
    required String name,
    required String platform,
    required String publicKeyPem,
    String? claimCode,
  }) async {
    final data = await _send(
      method: 'POST',
      pathAndQuery: '/rmsend/v1/device/register',
      bodyMap: {
        'name': name,
        'platform': platform,
        'publicKey': publicKeyPem,
        if (claimCode != null && claimCode.trim().isNotEmpty) 'claimCode': claimCode.trim(),
      },
    );
    return DeviceRegistrationResult.fromJson(data as Map<String, dynamic>);
  }

  Future<Map<String, dynamic>> getRequestStatus({
    required DeviceAuthCredentials creds,
    required String requestId,
  }) async {
    final data = await _send(
      method: 'GET',
      pathAndQuery: '/rmsend/v1/device/request/$requestId',
      creds: creds,
    );
    return data as Map<String, dynamic>;
  }

  Future<List<Map<String, dynamic>>> listPending(DeviceAuthCredentials creds) async {
    final data = await _send(method: 'GET', pathAndQuery: '/rmsend/v1/device/pending', creds: creds);
    final list = (data as Map<String, dynamic>)['requests'] as List? ?? const [];
    return list.whereType<Map<String, dynamic>>().toList();
  }

  Future<Map<String, dynamic>> approveDevice({
    required DeviceAuthCredentials approver,
    required String serverId,
    required String requestId,
    required String code,
    required String targetPublicKeyPem,
  }) async {
    final canonical = buildApprovalMessage(
      serverId: serverId,
      requestId: requestId,
      code: code,
      targetPublicKeyPem: targetPublicKeyPem,
    );
    final sig = await _signer!(approver.privateKeyPem, utf8.encode(canonical));
    final data = await _send(
      method: 'POST',
      pathAndQuery: '/rmsend/v1/device/approve',
      creds: approver,
      bodyMap: {
        'requestId': requestId,
        'code': code,
        'role': 'owner',
        'publicKey': targetPublicKeyPem,
        'approvalSignature': base64UrlNoPad(sig),
      },
    );
    return data as Map<String, dynamic>;
  }

  Future<void> rejectDevice({required DeviceAuthCredentials approver, required String requestId}) async {
    await _send(
      method: 'POST',
      pathAndQuery: '/rmsend/v1/device/reject',
      creds: approver,
      bodyMap: {'requestId': requestId},
    );
  }

  Future<List<Map<String, dynamic>>> listDevices(DeviceAuthCredentials creds) async {
    final data = await _send(method: 'GET', pathAndQuery: '/rmsend/v1/device/list', creds: creds);
    final list = (data as Map<String, dynamic>)['devices'] as List? ?? const [];
    return list.whereType<Map<String, dynamic>>().toList();
  }

  Future<void> revokeDevice({required DeviceAuthCredentials creds, required String deviceId}) async {
    await _send(
      method: 'POST',
      pathAndQuery: '/rmsend/v1/device/revoke',
      creds: creds,
      bodyMap: {'deviceId': deviceId},
    );
  }

  Future<SyncResponse> getSync({required DeviceAuthCredentials creds, int since = 0}) async {
    final path = since > 0 ? '/rmsend/v1/sync?since=$since' : '/rmsend/v1/sync';
    final data = await _send(method: 'GET', pathAndQuery: path, creds: creds);
    return SyncResponse.fromJson(data as Map<String, dynamic>);
  }

  Future<({RemoteChannel channel, int revision})> createChannel({
    required DeviceAuthCredentials creds,
    String? name,
    String? channelId,
    String? password,
  }) async {
    final data =
        await _send(
              method: 'POST',
              pathAndQuery: '/rmsend/v1/channels',
              creds: creds,
              bodyMap: {
                if (name != null && name.trim().isNotEmpty) 'name': name.trim(),
                if (channelId != null && channelId.trim().isNotEmpty) 'channelId': channelId.trim(),
                if (password != null && password.trim().isNotEmpty) 'password': password,
              },
            )
            as Map<String, dynamic>;
    return (
      channel: RemoteChannel.fromJson(data['channel'] as Map<String, dynamic>),
      revision: (data['revision'] as num?)?.toInt() ?? 0,
    );
  }

  Future<({RemoteChannel channel, int revision, bool changed})> updateChannel({
    required DeviceAuthCredentials creds,
    required String channelId,
    required int ifMatch,
    String? name,
    String? password,
    bool rotate = false,
  }) async {
    final data =
        await _send(
              method: 'PATCH',
              pathAndQuery: '/rmsend/v1/channels/${Uri.encodeComponent(channelId)}',
              creds: creds,
              ifMatch: ifMatch,
              bodyMap: {
                'name': ?name,
                'password': ?password,
                if (rotate) 'rotate': true,
              },
            )
            as Map<String, dynamic>;
    return (
      channel: RemoteChannel.fromJson(data['channel'] as Map<String, dynamic>),
      revision: (data['revision'] as num?)?.toInt() ?? 0,
      changed: data['changed'] != false,
    );
  }

  Future<void> deleteChannel({
    required DeviceAuthCredentials creds,
    required String channelId,
    int? ifMatch,
    String? confirmName,
  }) async {
    await _send(
      method: 'DELETE',
      pathAndQuery: '/rmsend/v1/channels/${Uri.encodeComponent(channelId)}',
      creds: creds,
      ifMatch: ifMatch,
      bodyMap: {
        if (confirmName != null && confirmName.isNotEmpty) 'confirm_name': confirmName,
      },
    );
  }

  Future<({String ticket, int inviteId, int? expiresAt})> createInvite({
    required DeviceAuthCredentials creds,
    required String channelId,
    int? expiresInSecs,
  }) async {
    final data =
        await _send(
              method: 'POST',
              pathAndQuery: '/rmsend/v1/channels/${Uri.encodeComponent(channelId)}/invite',
              creds: creds,
              bodyMap: {'expiresInSecs': ?expiresInSecs},
            )
            as Map<String, dynamic>;
    return (
      ticket: data['ticket'] as String,
      inviteId: (data['inviteId'] as num).toInt(),
      expiresAt: (data['expiresAt'] as num?)?.toInt(),
    );
  }

  Future<void> revokeInvite({
    required DeviceAuthCredentials creds,
    required String channelId,
    required int inviteId,
  }) async {
    await _send(
      method: 'POST',
      pathAndQuery: '/rmsend/v1/channels/${Uri.encodeComponent(channelId)}/invite/$inviteId',
      creds: creds,
      bodyMap: {},
    );
  }
}
