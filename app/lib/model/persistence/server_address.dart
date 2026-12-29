import 'dart:convert';

import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/persistence/server_profile.dart';

/// Category of input recognized by [parseServerAddress].
enum ServerAddressKind {
  /// Explicit https:// or wss:// URL (probe capability endpoint).
  explicitHttps,

  /// Bare IP / domain (no port) -> try https://host:probePorts (default 3443, 443).
  bareHost,

  /// host:port or [IPv6]:port or [IPv6] -> probe https://host:port.
  hostWithPort,

  /// `rmsend://server?d=...` plain import (may carry one-time claimCode).
  serverPlainUri,

  /// `rmsend://server?e=...` encrypted import.
  serverEncryptedUri,

  /// `rmsend://channel?d=...` single-channel share link.
  channelShareUri,

  /// `ws://` or `http://` rejected (encrypted connections only).
  rejectedPlaintext,

  /// Malformed / unrecognized.
  invalid,
}

class ServerAddressParseResult {
  final ServerAddressKind kind;
  final String? normalizedInput;

  /// Explicit probe entry URLs (https://...), in priority order.
  final List<String> probeUrls;

  /// WebSocket URL derived from entry (`wss://host:port/rmsend/v1/ws`).
  final String? derivedWsUrl;

  final PlainServerUri? plainServer;
  final String? encryptedServerPayload;
  final ChannelConfig? channelShare;
  final String? errorMessage;

  const ServerAddressParseResult._({
    required this.kind,
    this.normalizedInput,
    this.probeUrls = const [],
    this.derivedWsUrl,
    this.plainServer,
    this.encryptedServerPayload,
    this.channelShare,
    this.errorMessage,
  });

  bool get isValid => kind != ServerAddressKind.rejectedPlaintext && kind != ServerAddressKind.invalid;

  bool get isPlaintextRejected => kind == ServerAddressKind.rejectedPlaintext;

  bool get isExistingShareLink =>
      kind == ServerAddressKind.serverPlainUri || kind == ServerAddressKind.serverEncryptedUri || kind == ServerAddressKind.channelShareUri;

  String get displayEntry {
    if (plainServer != null) return plainServer!.profile.serverUrl;
    if (probeUrls.isNotEmpty) return probeUrls.first;
    return normalizedInput ?? '';
  }

  static String? computeDerivedWsUrl(String? entryUrl) {
    if (entryUrl == null) return null;
    final t = entryUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (t.startsWith('wss://') || t.startsWith('ws://')) {
      final uri = Uri.tryParse(t);
      if (uri == null) return null;
      final cleanPath = uri.path.replaceAll(RegExp(r'/+$'), '');
      final path = cleanPath.endsWith('/ws') ? cleanPath : (cleanPath.isEmpty ? wsBasePath : '$cleanPath$wsBasePath');
      return Uri(scheme: uri.scheme, host: uri.host, port: uri.hasPort ? uri.port : null, path: path).toString();
    }
    final uri = Uri.tryParse(t);
    if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) return null;
    final wsScheme = uri.scheme == 'https' ? 'wss' : 'ws';
    final cleanPath = uri.path.replaceAll(RegExp(r'/+$'), '');
    final path = cleanPath.endsWith('/ws') ? cleanPath : (cleanPath.isEmpty ? wsBasePath : '$cleanPath$wsBasePath');
    return Uri(scheme: wsScheme, host: uri.host, port: uri.hasPort ? uri.port : null, path: path).toString();
  }

  static const wsBasePath = '/rmsend/v1/ws';
}

/// Normalizes accidental characters: surrounding whitespace, `<...>`, fullwidth colon/slash/dot.
String cleanServerAddressInput(String raw) {
  var s = raw.trim();
  // Strip surrounding angle brackets or quotes from copy-paste (`<https://...>`).
  if ((s.startsWith('<') && s.endsWith('>')) || (s.startsWith('"') && s.endsWith('"'))) {
    s = s.substring(1, s.length - 1).trim();
  }
  // Fullwidth characters: ： -> :, ／ -> /, ． -> .
  s = s.replaceAll('：', ':').replaceAll('／', '/').replaceAll('．', '.');
  // Collapse accidental internal whitespace.
  s = s.replaceAll(RegExp(r'\s+'), '');
  return s;
}

/// Parses any supported address or link into a [ServerAddressParseResult].
///
/// Never silently downgrades to `ws://` or `http://`: plaintext URLs are
/// rejected with [ServerAddressKind.rejectedPlaintext] unless
/// [allowPlaintextForLoopback] is true AND the host is loopback/private debug
/// (explicitly requested by caller for local testing).
ServerAddressParseResult parseServerAddress(
  String raw, {
  List<int> defaultProbePorts = const [3443, 443],
  bool allowPlaintextForLoopback = false,
}) {
  final cleaned = cleanServerAddressInput(raw);
  if (cleaned.isEmpty) {
    return const ServerAddressParseResult._(kind: ServerAddressKind.invalid, errorMessage: '请输入服务器地址或分享链接');
  }

  // 1. Existing rmsend:// links
  final plain = ServerProfile.tryParseUri(cleaned);
  if (plain != null) {
    if (plain is PlainServerUri) {
      final ws = plain.profile.serverUrl;
      return ServerAddressParseResult._(
        kind: ServerAddressKind.serverPlainUri,
        normalizedInput: ws,
        plainServer: plain,
        derivedWsUrl: ws,
      );
    }
    if (plain is EncryptedServerUri) {
      return ServerAddressParseResult._(
        kind: ServerAddressKind.serverEncryptedUri,
        normalizedInput: cleaned,
        encryptedServerPayload: plain.encodedPayload,
      );
    }
  }
  final ch = ChannelConfig.tryParseShareUri(cleaned);
  if (ch != null) {
    return ServerAddressParseResult._(
      kind: ServerAddressKind.channelShareUri,
      normalizedInput: ch.serverUrl,
      channelShare: ch,
      derivedWsUrl: ch.serverUrl,
    );
  }
  if (cleaned.toLowerCase().startsWith('rmsend://')) {
    return const ServerAddressParseResult._(kind: ServerAddressKind.invalid, errorMessage: 'Rmsend 链接格式无效或缺少必要参数');
  }

  // 2. Explicit schemes
  final lower = cleaned.toLowerCase();
  if (lower.startsWith('ws://') || lower.startsWith('http://')) {
    if (allowPlaintextForLoopback) {
      final scheme = lower.startsWith('ws://') ? 'ws' : 'http';
      final rest = cleaned.substring(scheme.length + 3).split('/').first;
      final host = _extractHost(rest);
      if (_isLoopbackOrPrivate(host)) {
        final uri = Uri.tryParse(cleaned);
        if (uri != null && uri.host.isNotEmpty) {
          final entryScheme = 'http';
          final entry = Uri(scheme: entryScheme, host: uri.host, port: uri.hasPort ? uri.port : null).toString();
          final loopbackWs = Uri(
            scheme: 'ws',
            host: uri.host,
            port: uri.hasPort ? uri.port : null,
            path: uri.path.isEmpty ? ServerAddressParseResult.wsBasePath : uri.path,
          ).toString();
          return ServerAddressParseResult._(
            kind: ServerAddressKind.explicitHttps,
            normalizedInput: cleaned,
            probeUrls: [entry],
            derivedWsUrl: loopbackWs,
          );
        }
      }
    }
    return ServerAddressParseResult._(
      kind: ServerAddressKind.rejectedPlaintext,
      normalizedInput: cleaned,
      errorMessage: '仅支持加密连接（https / wss）。明文 ws:// 或 http:// 不被接受，请改用 https:// 地址。',
    );
  }

  if (lower.startsWith('wss://') || lower.startsWith('https://')) {
    final isWss = lower.startsWith('wss://');
    final rest = cleaned.substring(isWss ? 6 : 8).trim();
    if (rest.isEmpty || rest.startsWith('/')) {
      return const ServerAddressParseResult._(kind: ServerAddressKind.invalid, errorMessage: '服务器地址缺少主机名或 IP');
    }
    final uri = Uri.tryParse(cleaned);
    if (uri == null || uri.host.isEmpty) {
      return ServerAddressParseResult._(kind: ServerAddressKind.invalid, normalizedInput: cleaned, errorMessage: '服务器地址格式无效');
    }
    String derivedWs;
    String entry;
    if (isWss) {
      final cleanPath = uri.path.replaceAll(RegExp(r'/+$'), '');
      final isKnownWsPath = cleanPath.isEmpty || cleanPath == '/v1/ws' || cleanPath == '/rmsend/v1/ws';
      final wsPath = cleanPath.endsWith('/ws') ? cleanPath : (cleanPath.isEmpty ? '/rmsend/v1/ws' : '$cleanPath/rmsend/v1/ws');
      final entryPath = isKnownWsPath ? '' : cleanPath;
      entry = Uri(
        scheme: 'https',
        host: uri.host,
        port: uri.hasPort ? uri.port : null,
        path: entryPath.isEmpty ? null : entryPath,
      ).toString().replaceAll(RegExp(r'/+$'), '');
      derivedWs = Uri(scheme: 'wss', host: uri.host, port: uri.hasPort ? uri.port : null, path: wsPath).toString();
    } else {
      final cleanPath = uri.path.replaceAll(RegExp(r'/+$'), '');
      entry = Uri(
        scheme: 'https',
        host: uri.host,
        port: uri.hasPort ? uri.port : null,
        path: cleanPath.isEmpty ? null : cleanPath,
      ).toString().replaceAll(RegExp(r'/+$'), '');
      derivedWs = ServerAddressParseResult.computeDerivedWsUrl(entry) ?? '';
    }

    return ServerAddressParseResult._(
      kind: ServerAddressKind.explicitHttps,
      normalizedInput: cleaned,
      probeUrls: [entry],
      derivedWsUrl: derivedWs.isEmpty ? null : derivedWs,
    );
  }

  // 3. Bare IPv6 without brackets containing multiple colons -> bracket it.
  if (RegExp(r'^[0-9a-fA-F:]+$').hasMatch(cleaned) && cleaned.split(':').length > 2) {
    final bracketed = '[$cleaned]';
    final probes = _buildProbesForHost(bracketed, defaultProbePorts);
    return ServerAddressParseResult._(
      kind: ServerAddressKind.bareHost,
      normalizedInput: bracketed,
      probeUrls: probes,
      derivedWsUrl: probes.isNotEmpty ? ServerAddressParseResult.computeDerivedWsUrl(probes.first) : null,
    );
  }

  // 4. [IPv6] or [IPv6]:port or domain:port or bare domain / IPv4
  final hostWithPortMatch = RegExp(r'^(\[[0-9a-fA-F:]+\]|[^:]+):(\d{1,5})$').firstMatch(cleaned);
  if (hostWithPortMatch != null) {
    final host = hostWithPortMatch.group(1)!;
    final port = int.tryParse(hostWithPortMatch.group(2)!) ?? 0;
    if (port < 1 || port > 65535) {
      return ServerAddressParseResult._(kind: ServerAddressKind.invalid, normalizedInput: cleaned, errorMessage: '端口号无效（1-65535）');
    }
    final entry = 'https://$host:$port';
    return ServerAddressParseResult._(
      kind: ServerAddressKind.hostWithPort,
      normalizedInput: entry,
      probeUrls: [entry],
      derivedWsUrl: ServerAddressParseResult.computeDerivedWsUrl(entry),
    );
  }

  if (cleaned.startsWith('[') && cleaned.endsWith(']')) {
    final inner = cleaned.substring(1, cleaned.length - 1);
    if (!RegExp(r'^[0-9a-fA-F:]+$').hasMatch(inner) || !inner.contains(':')) {
      return ServerAddressParseResult._(kind: ServerAddressKind.invalid, normalizedInput: cleaned, errorMessage: 'IPv6 地址格式无效');
    }
    final probes = _buildProbesForHost(cleaned, defaultProbePorts);
    return ServerAddressParseResult._(
      kind: ServerAddressKind.bareHost,
      normalizedInput: cleaned,
      probeUrls: probes,
      derivedWsUrl: ServerAddressParseResult.computeDerivedWsUrl(probes.first),
    );
  }

  // Bare domain / IPv4 (no path, no illegal chars).
  final hostPattern = RegExp(r'^[A-Za-z0-9_.-]+$');
  if (!hostPattern.hasMatch(cleaned) || cleaned.startsWith('.') || cleaned.endsWith('.')) {
    return ServerAddressParseResult._(kind: ServerAddressKind.invalid, normalizedInput: cleaned, errorMessage: '无法识别的服务器地址：$cleaned');
  }
  if (cleaned.contains('..')) {
    return ServerAddressParseResult._(kind: ServerAddressKind.invalid, normalizedInput: cleaned, errorMessage: '域名包含连续的点号');
  }
  final probes = _buildProbesForHost(cleaned, defaultProbePorts);
  return ServerAddressParseResult._(
    kind: ServerAddressKind.bareHost,
    normalizedInput: cleaned,
    probeUrls: probes,
    derivedWsUrl: ServerAddressParseResult.computeDerivedWsUrl(probes.first),
  );
}

List<String> _buildProbesForHost(String host, List<int> defaultProbePorts) {
  final ports = defaultProbePorts.isEmpty ? const [3443, 443] : defaultProbePorts;
  return [
    for (final p in ports)
      if (p == 443) 'https://$host' else 'https://$host:$p',
  ];
}

String _extractHost(String authority) {
  if (authority.startsWith('[')) {
    final end = authority.indexOf(']');
    if (end != -1) return authority.substring(1, end);
  }
  final idx = authority.indexOf(':');
  return idx == -1 ? authority : authority.substring(0, idx);
}

bool _isLoopbackOrPrivate(String host) {
  if (host == 'localhost' || host == '::1') return true;
  final parts = host.split('.').map(int.tryParse).toList();
  if (parts.length == 4 && parts.every((e) => e != null)) {
    final a = parts[0]!, b = parts[1]!;
    if (a == 127 || a == 10) return true;
    if (a == 172 && b >= 16 && b <= 31) return true;
    if (a == 192 && b == 168) return true;
  }
  return false;
}

/// Helper to encode a `rmsend://server?d=...` import link that carries a one-time claimCode.
String buildServerImportUriWithClaimCode({
  required String serverUrl,
  required String name,
  String? claimCode,
  String? serverToken,
}) {
  final map = <String, dynamic>{
    'name': name,
    'serverUrl': serverUrl,
    'serverToken': serverToken ?? '',
    if (claimCode != null && claimCode.isNotEmpty) 'claimCode': claimCode,
  };
  final b64 = base64Url.encode(utf8.encode(jsonEncode(map))).replaceAll('=', '');
  return 'rmsend://server?d=$b64';
}
