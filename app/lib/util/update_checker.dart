import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/version_provider.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart';
import 'package:localsend_app/widget/rmsend_ui.dart';
import 'package:open_file/open_file.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

const String rmsendGitHubRepo = 'wikze/Rmsend';
const String rmsendGiteeMirrorRepo = 'wikze/Rmsend';
const String rmsendLatestReleaseApiUrl = 'https://api.github.com/repos/$rmsendGitHubRepo/releases/latest';
const String rmsendReleasesPageUrl = 'https://github.com/$rmsendGitHubRepo/releases';
const String rmsendLatestReleaseWebUrl = 'https://github.com/$rmsendGitHubRepo/releases/latest';
const String rmsendReleaseDownloadBaseUrl = 'https://github.com/$rmsendGitHubRepo/releases/download';
const String rmsendRawPubspecUrl = 'https://raw.githubusercontent.com/$rmsendGitHubRepo/main/app/pubspec.yaml';
const String rmsendRawChangelogUrl = 'https://raw.githubusercontent.com/$rmsendGitHubRepo/main/app/assets/CHANGELOG.md';
const String rmsendJsDelivrPubspecUrl = 'https://cdn.jsdelivr.net/gh/$rmsendGitHubRepo@main/app/pubspec.yaml';
const String rmsendJsDelivrChangelogUrl = 'https://cdn.jsdelivr.net/gh/$rmsendGitHubRepo@main/app/assets/CHANGELOG.md';
const List<String> defaultChinaMirrorPrefixes = [
  'https://gh-proxy.com/',
  'https://hk.gh-proxy.com/',
  'https://ghproxy.net/',
];

/// Download source for in-app update checks and installer downloads.
enum UpdateDownloadSource {
  github('github', 'GitHub'),
  chinaMirror('china_mirror', '国内镜像'),
  custom('custom', '自定义')
  ;

  const UpdateDownloadSource(this.storageKey, this.label);

  final String storageKey;
  final String label;

  static UpdateDownloadSource fromStorageKey(String? raw) {
    for (final value in values) {
      if (value.storageKey == raw) {
        return value;
      }
    }
    return UpdateDownloadSource.github;
  }
}

/// Applies a GitHub reverse-proxy prefix (e.g. `https://gh-proxy.com/`) to [originalUrl].
String applyMirrorPrefix(String originalUrl, String mirrorPrefix) {
  var prefix = mirrorPrefix.trim();
  if (prefix.isEmpty) {
    return originalUrl;
  }
  if (!prefix.startsWith('http://') && !prefix.startsWith('https://')) {
    prefix = 'https://$prefix';
  }
  if (!prefix.endsWith('/')) {
    prefix = '$prefix/';
  }
  if (originalUrl.startsWith(prefix)) {
    return originalUrl;
  }
  return '$prefix$originalUrl';
}

/// Classifies a custom mirror input as a Gitee repo, GitCode repo, proxy prefix, or invalid string.
({String kind, String normalized}) classifyCustomMirror(String rawUrl) {
  final trimmed = rawUrl.trim();
  if (trimmed.isEmpty) {
    return (kind: 'invalid', normalized: '');
  }
  final withScheme = trimmed.startsWith('http://') || trimmed.startsWith('https://') ? trimmed : 'https://$trimmed';
  final uri = Uri.tryParse(withScheme);
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https') || uri.host.isEmpty) {
    return (kind: 'invalid', normalized: '');
  }

  final host = uri.host.toLowerCase();
  if (host == 'gitee.com' || host == 'www.gitee.com' || host == 'gitcode.com' || host == 'www.gitcode.com') {
    final segments = uri.pathSegments.where((s) => s.trim().isNotEmpty).toList();
    if (segments.length >= 2) {
      final owner = segments[0].trim();
      final repo = segments[1].trim().replaceFirst(RegExp(r'\.git$', caseSensitive: false), '');
      if (owner.isNotEmpty && repo.isNotEmpty) {
        final kind = host.contains('gitee') ? 'gitee' : 'gitcode';
        return (kind: kind, normalized: '$owner/$repo');
      }
    }
    return (kind: 'invalid', normalized: '');
  }

  final normalized = withScheme.endsWith('/') ? withScheme : '$withScheme/';
  return (kind: 'prefix', normalized: normalized);
}

/// Extracts the `X.Y.Z` semantic version from `app/pubspec.yaml` content.
String? parsePubspecVersion(String pubspecContent) {
  final match = RegExp(r'^version:\s*([0-9]+\.[0-9]+\.[0-9]+)', multiLine: true).firstMatch(pubspecContent);
  return match?.group(1);
}

/// Extracts the changelog section body for [version] (with or without leading `v`).
String extractChangelogSection(String changelogContent, String version) {
  final target = version.trim().replaceFirst(RegExp(r'^[vV]'), '');
  if (target.isEmpty) {
    return '';
  }
  final lines = const LineSplitter().convert(changelogContent);
  final headerPattern = RegExp(r'^##\s+v?' + RegExp.escape(target) + r'(?:\s|\(|$)');
  var inSection = false;
  final collected = <String>[];
  for (final line in lines) {
    if (!inSection) {
      if (headerPattern.hasMatch(line.trim())) {
        inSection = true;
      }
      continue;
    }
    if (line.trimLeft().startsWith('## ')) {
      break;
    }
    collected.add(line);
  }
  return collected.join('\n').trim();
}

class RmsendReleaseAsset {
  final String name;
  final String downloadUrl;
  final int size;

  const RmsendReleaseAsset({
    required this.name,
    required this.downloadUrl,
    required this.size,
  });

  factory RmsendReleaseAsset.fromJson(Map<String, dynamic> json) {
    return RmsendReleaseAsset(
      name: json['name'] as String? ?? '',
      downloadUrl: json['browser_download_url'] as String? ?? '',
      size: (json['size'] as num?)?.toInt() ?? 0,
    );
  }
}

class RmsendReleaseInfo {
  final String tagName;
  final String name;
  final String body;
  final String htmlUrl;
  final DateTime? publishedAt;
  final List<RmsendReleaseAsset> assets;
  final String? sourceLabel;

  const RmsendReleaseInfo({
    required this.tagName,
    required this.name,
    required this.body,
    required this.htmlUrl,
    required this.publishedAt,
    required this.assets,
    this.sourceLabel,
  });

  RmsendReleaseInfo copyWith({
    List<RmsendReleaseAsset>? assets,
    String? sourceLabel,
  }) {
    return RmsendReleaseInfo(
      tagName: tagName,
      name: name,
      body: body,
      htmlUrl: htmlUrl,
      publishedAt: publishedAt,
      assets: assets ?? this.assets,
      sourceLabel: sourceLabel ?? this.sourceLabel,
    );
  }

  factory RmsendReleaseInfo.fromJson(Map<String, dynamic> json, {String? sourceLabel}) {
    final rawAssets = json['assets'] as List<dynamic>? ?? const [];
    final publishedRaw = json['published_at'] as String?;
    return RmsendReleaseInfo(
      tagName: json['tag_name'] as String? ?? '',
      name: json['name'] as String? ?? '',
      body: json['body'] as String? ?? '',
      htmlUrl: json['html_url'] as String? ?? rmsendReleasesPageUrl,
      publishedAt: publishedRaw != null ? DateTime.tryParse(publishedRaw) : null,
      assets: rawAssets.whereType<Map<String, dynamic>>().map(RmsendReleaseAsset.fromJson).toList(),
      sourceLabel: sourceLabel,
    );
  }
}

enum UpdateCheckStatus {
  upToDate,
  updateAvailable,
  noReleaseYet,
  error,
}

class UpdateCheckResult {
  final UpdateCheckStatus status;
  final String currentVersion;
  final RmsendReleaseInfo? release;
  final String? errorMessage;

  const UpdateCheckResult({
    required this.status,
    required this.currentVersion,
    this.release,
    this.errorMessage,
  });
}

/// Parses a version string such as `v1.20.0+68` or `1.21.0-beta.1` into its numeric core parts.
List<int> _parseVersionParts(String raw) {
  var cleaned = raw.trim();
  if (cleaned.startsWith('v') || cleaned.startsWith('V')) {
    cleaned = cleaned.substring(1);
  }
  final core = cleaned.split('+').first.split('-').first;
  if (core.isEmpty) {
    return const [0];
  }
  return core.split('.').map((part) => int.tryParse(part.trim()) ?? 0).toList();
}

/// Returns true if [latest] represents a strictly newer version than [current].
bool isNewerVersion(String latest, String current) {
  final latestParts = _parseVersionParts(latest);
  final currentParts = _parseVersionParts(current);
  final maxLen = latestParts.length > currentParts.length ? latestParts.length : currentParts.length;
  for (var i = 0; i < maxLen; i++) {
    final l = i < latestParts.length ? latestParts[i] : 0;
    final c = i < currentParts.length ? currentParts[i] : 0;
    if (l != c) {
      return l > c;
    }
  }
  return false;
}

final RegExp _versionedSourceArchivePattern = RegExp(
  r'^v?\d+(?:\.\d+)+(?:[-+][0-9A-Za-z.-]+)?\.(?:zip|tar\.gz|tgz)$',
  caseSensitive: false,
);

/// Returns true when [asset] is an auto-generated repository source archive
/// (such as Gitee/GitHub `v2.0.3.zip` or `v2.0.3.tar.gz`) rather than a release binary.
bool isSourceArchiveAsset(RmsendReleaseAsset asset) {
  final lowerUrl = asset.downloadUrl.toLowerCase();
  if (lowerUrl.contains('/archive/refs/tags/') || lowerUrl.contains('/repository/archive/')) {
    return true;
  }
  return _versionedSourceArchivePattern.hasMatch(asset.name.trim());
}

/// Picks the most appropriate downloadable asset for the current platform.
RmsendReleaseAsset? selectPlatformAsset(
  List<RmsendReleaseAsset> assets, {
  required TargetPlatform platform,
  bool isPortable = false,
}) {
  if (assets.isEmpty) {
    return null;
  }

  RmsendReleaseAsset? firstMatch(bool Function(String lowerName) predicate) {
    for (final asset in assets) {
      if (asset.downloadUrl.isNotEmpty && !isSourceArchiveAsset(asset) && predicate(asset.name.toLowerCase())) {
        return asset;
      }
    }
    return null;
  }

  switch (platform) {
    case TargetPlatform.android:
      return firstMatch((n) => n.endsWith('.apk') && n.contains('arm64')) ?? firstMatch((n) => n.endsWith('.apk'));
    case TargetPlatform.windows:
      if (isPortable) {
        return firstMatch((n) => n.endsWith('.zip') && n.contains('portable')) ??
            firstMatch((n) => n.endsWith('.zip')) ??
            firstMatch((n) => n.endsWith('.exe'));
      }
      return firstMatch((n) => n.endsWith('.exe') && n.contains('setup')) ??
          firstMatch((n) => n.endsWith('.exe')) ??
          firstMatch((n) => n.endsWith('.zip'));
    case TargetPlatform.linux:
      return firstMatch((n) => n.endsWith('.appimage')) ??
          firstMatch((n) => n.endsWith('.deb')) ??
          firstMatch((n) => n.endsWith('.tar.gz') && !n.contains('server'));
    case TargetPlatform.macOS:
      return firstMatch((n) => n.endsWith('.dmg')) ?? firstMatch((n) => n.endsWith('.zip'));
    case TargetPlatform.iOS:
    case TargetPlatform.fuchsia:
      return null;
  }
}

final RegExp _sha256HexPattern = RegExp(r'^[a-fA-F0-9]{64}$');

/// Parses a `SHA256SUMS.txt` file into a lowercase basename -> lowercase hex digest map.
Map<String, String> parseSha256Sums(String content) {
  final result = <String, String>{};
  for (final rawLine in const LineSplitter().convert(content)) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#')) {
      continue;
    }
    final match = RegExp(r'^([a-fA-F0-9]{64})\s+[*]?(.+)$').firstMatch(line);
    if (match == null) {
      continue;
    }
    final digest = match.group(1)!.toLowerCase();
    final fileName = p.basename(match.group(2)!.trim().replaceAll('\\', '/')).toLowerCase();
    if (fileName.isNotEmpty) {
      result[fileName] = digest;
    }
  }
  return result;
}

/// Finds a checksum asset matching [targetAssetName] in a release's asset list.
RmsendReleaseAsset? findChecksumAsset(List<RmsendReleaseAsset> assets, String targetAssetName) {
  final lowerTarget = targetAssetName.toLowerCase();
  final candidates = <String>[
    '$lowerTarget.sha256',
    'sha256sums.txt',
    'sha256sums',
    'checksums.txt',
  ];
  for (final candidate in candidates) {
    for (final asset in assets) {
      if (asset.downloadUrl.isNotEmpty && asset.name.toLowerCase() == candidate) {
        return asset;
      }
    }
  }
  return null;
}

class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}

/// Extracts the release tag from a GitHub `/releases/latest` redirect Location header or URL.
/// Returns `null` when no `/releases/tag/<tag>` segment is present (e.g. `/releases`).
String? parseTagFromReleaseRedirectUrl(String locationOrUrl) {
  final trimmed = locationOrUrl.trim();
  if (trimmed.isEmpty) {
    return null;
  }
  final uri = Uri.tryParse(trimmed);
  final path = uri?.path ?? trimmed.split('?').first.split('#').first;
  final segments = path.split('/').where((s) => s.isNotEmpty).toList();
  for (var i = 0; i + 2 < segments.length; i++) {
    if (segments[i] == 'releases' && segments[i + 1] == 'tag') {
      final rawTag = segments[i + 2].trim();
      if (rawTag.isEmpty) {
        return null;
      }
      try {
        return Uri.decodeComponent(rawTag);
      } catch (_) {
        return rawTag;
      }
    }
  }
  return null;
}

/// Builds downloadable release assets for [tagName] without calling the GitHub REST API.
/// When [sha256SumsContent] is provided, original filename casing is preserved and
/// `SHA256SUMS.txt` is appended so checksum verification continues to work.
List<RmsendReleaseAsset> buildFallbackAssetsForTag(
  String tagName, {
  String? sha256SumsContent,
  String downloadBaseUrl = rmsendReleaseDownloadBaseUrl,
}) {
  final normalizedBase = downloadBaseUrl.replaceAll(RegExp(r'/+$'), '');
  final encodedTag = Uri.encodeComponent(tagName);
  String buildUrl(String name) => '$normalizedBase/$encodedTag/${Uri.encodeComponent(name)}';

  final assets = <RmsendReleaseAsset>[];
  final seenLower = <String>{};
  void addAsset(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      return;
    }
    if (seenLower.add(trimmed.toLowerCase())) {
      assets.add(
        RmsendReleaseAsset(
          name: trimmed,
          downloadUrl: buildUrl(trimmed),
          size: 0,
        ),
      );
    }
  }

  if (sha256SumsContent != null && sha256SumsContent.trim().isNotEmpty) {
    for (final rawLine in const LineSplitter().convert(sha256SumsContent)) {
      final line = rawLine.trim();
      if (line.isEmpty || line.startsWith('#')) {
        continue;
      }
      final match = RegExp(r'^([a-fA-F0-9]{64})\s+[*]?(.+)$').firstMatch(line);
      if (match == null) {
        continue;
      }
      final originalName = p.basename(match.group(2)!.trim().replaceAll('\\', '/'));
      addAsset(originalName);
    }
    if (assets.isNotEmpty) {
      addAsset('SHA256SUMS.txt');
      return assets;
    }
  }

  final ver = tagName.replaceFirst(RegExp(r'^[vV]'), '');
  addAsset('Rmsend-$ver-windows-x64-setup.exe');
  addAsset('Rmsend-$ver-windows-x64-portable.zip');
  addAsset('Rmsend-$ver-android-arm64.apk');
  return assets;
}

Future<UpdateCheckResult?> _checkLatestReleaseViaWebRedirect({
  required HttpClient client,
  required String currentVersion,
  required String webLatestUrl,
  required String downloadBaseUrl,
}) async {
  try {
    final webUri = Uri.parse(webLatestUrl);
    final req = await client.getUrl(webUri).timeout(const Duration(seconds: 15));
    req.followRedirects = false;
    req.headers.set(HttpHeaders.userAgentHeader, 'Rmsend/$currentVersion');
    final resp = await req.close().timeout(const Duration(seconds: 15));
    final location = resp.headers.value(HttpHeaders.locationHeader);
    await resp.drain<void>().timeout(const Duration(seconds: 10));

    final isRedirect = resp.statusCode == 301 || resp.statusCode == 302 || resp.statusCode == 303 || resp.statusCode == 307 || resp.statusCode == 308;
    if (!isRedirect || location == null || location.isEmpty) {
      return null;
    }

    final resolvedUri = webUri.resolve(location);
    final tagName = parseTagFromReleaseRedirectUrl(resolvedUri.toString());
    if (tagName == null) {
      final path = resolvedUri.path.replaceAll(RegExp(r'/+$'), '');
      if (path.endsWith('/releases')) {
        return UpdateCheckResult(
          status: UpdateCheckStatus.noReleaseYet,
          currentVersion: currentVersion,
        );
      }
      return null;
    }

    String? sha256SumsContent;
    try {
      final normalizedBase = downloadBaseUrl.replaceAll(RegExp(r'/+$'), '');
      final sumsUri = Uri.parse('$normalizedBase/${Uri.encodeComponent(tagName)}/SHA256SUMS.txt');
      final sumsReq = await client.getUrl(sumsUri).timeout(const Duration(seconds: 10));
      sumsReq.headers.set(HttpHeaders.userAgentHeader, 'Rmsend/$currentVersion');
      final sumsResp = await sumsReq.close().timeout(const Duration(seconds: 10));
      if (sumsResp.statusCode == 200) {
        sha256SumsContent = await sumsResp.transform(utf8.decoder).join().timeout(const Duration(seconds: 10));
      } else {
        await sumsResp.drain<void>().timeout(const Duration(seconds: 5));
      }
    } catch (_) {}

    final release = RmsendReleaseInfo(
      tagName: tagName,
      name: tagName,
      body: '',
      htmlUrl: resolvedUri.toString(),
      publishedAt: null,
      assets: buildFallbackAssetsForTag(
        tagName,
        sha256SumsContent: sha256SumsContent,
        downloadBaseUrl: downloadBaseUrl,
      ),
    );
    final hasUpdate = isNewerVersion(release.tagName, currentVersion);
    return UpdateCheckResult(
      status: hasUpdate ? UpdateCheckStatus.updateAvailable : UpdateCheckStatus.upToDate,
      currentVersion: currentVersion,
      release: release,
    );
  } catch (_) {
    return null;
  }
}

Future<String?> _fetchTextOrNull(
  HttpClient client,
  String url, {
  required String userAgent,
  Duration timeout = const Duration(seconds: 10),
}) async {
  try {
    final req = await client.getUrl(Uri.parse(url)).timeout(timeout);
    req.headers.set(HttpHeaders.userAgentHeader, userAgent);
    final resp = await req.close().timeout(timeout);
    if (resp.statusCode == 200) {
      return await resp.transform(utf8.decoder).join().timeout(timeout);
    }
    await resp.drain<void>().timeout(const Duration(seconds: 5));
    return null;
  } catch (_) {
    return null;
  }
}

Future<UpdateCheckResult> _checkLatestReleaseViaMirrorPrefixes({
  required HttpClient client,
  required String currentVersion,
  required List<String> prefixes,
  required String labelPrefix,
  required String apiUrl,
  required String webLatestUrl,
  required String downloadBaseUrl,
  required String rawPubspecUrl,
  required String rawChangelogUrl,
  required String jsDelivrPubspecUrl,
  required String jsDelivrChangelogUrl,
}) async {
  final userAgent = 'Rmsend/$currentVersion';
  final normalizedPrefixes = prefixes.map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
  if (normalizedPrefixes.isEmpty) {
    return UpdateCheckResult(
      status: UpdateCheckStatus.error,
      currentVersion: currentVersion,
      errorMessage: '未配置有效的镜像前缀。',
    );
  }

  // 1) Resolve latest candidate version via mirrored pubspec.yaml / jsDelivr (no GitHub API needed).
  String? candidateVersion;
  final pubspecUrls = <String>[
    for (final prefix in normalizedPrefixes) applyMirrorPrefix(rawPubspecUrl, prefix),
    jsDelivrPubspecUrl,
  ];
  for (final pubspecUrl in pubspecUrls) {
    final content = await _fetchTextOrNull(client, pubspecUrl, userAgent: userAgent, timeout: const Duration(seconds: 8));
    if (content == null) {
      continue;
    }
    final parsed = parsePubspecVersion(content);
    if (parsed != null) {
      candidateVersion = parsed;
      break;
    }
  }

  // 2) Verify the release exists on each mirror by fetching SHA256SUMS.txt.
  if (candidateVersion != null) {
    final tagName = 'v$candidateVersion';
    for (final prefix in normalizedPrefixes) {
      final mirroredDownloadBase = applyMirrorPrefix(downloadBaseUrl, prefix);
      final sumsUrl = '${mirroredDownloadBase.replaceAll(RegExp(r'/+$'), '')}/${Uri.encodeComponent(tagName)}/SHA256SUMS.txt';
      final sums = await _fetchTextOrNull(client, sumsUrl, userAgent: userAgent, timeout: const Duration(seconds: 8));
      if (sums == null || sums.trim().isEmpty) {
        continue;
      }

      String body = '';
      final changelogUrls = <String>[
        applyMirrorPrefix(rawChangelogUrl, prefix),
        jsDelivrChangelogUrl,
      ];
      for (final changelogUrl in changelogUrls) {
        final changelog = await _fetchTextOrNull(client, changelogUrl, userAgent: userAgent, timeout: const Duration(seconds: 6));
        if (changelog != null) {
          body = extractChangelogSection(changelog, candidateVersion);
          if (body.isNotEmpty) {
            break;
          }
        }
      }

      final host = Uri.tryParse(applyMirrorPrefix('https://github.com/', prefix))?.host ?? prefix;
      final release = RmsendReleaseInfo(
        tagName: tagName,
        name: tagName,
        body: body,
        htmlUrl: 'https://github.com/$rmsendGitHubRepo/releases/tag/$tagName',
        publishedAt: null,
        assets: buildFallbackAssetsForTag(
          tagName,
          sha256SumsContent: sums,
          downloadBaseUrl: mirroredDownloadBase,
        ),
        sourceLabel: '$labelPrefix ($host)',
      );
      final hasUpdate = isNewerVersion(release.tagName, currentVersion);
      return UpdateCheckResult(
        status: hasUpdate ? UpdateCheckStatus.updateAvailable : UpdateCheckStatus.upToDate,
        currentVersion: currentVersion,
        release: release,
      );
    }
  }

  // 3) Fallback: if main bumped before CI finished releasing, ask GitHub directly and rewrite asset URLs via mirror.
  final directResult = await _checkLatestReleaseDirectGitHub(
    client: client,
    currentVersion: currentVersion,
    apiUrl: apiUrl,
    webLatestUrl: webLatestUrl,
    downloadBaseUrl: downloadBaseUrl,
  );
  if (directResult.release != null &&
      (directResult.status == UpdateCheckStatus.updateAvailable || directResult.status == UpdateCheckStatus.upToDate)) {
    final chosenPrefix = normalizedPrefixes.first;
    final host = Uri.tryParse(applyMirrorPrefix('https://github.com/', chosenPrefix))?.host ?? chosenPrefix;
    final rewrittenAssets = directResult.release!.assets
        .map(
          (a) => RmsendReleaseAsset(
            name: a.name,
            downloadUrl: applyMirrorPrefix(a.downloadUrl, chosenPrefix),
            size: a.size,
          ),
        )
        .toList();
    return UpdateCheckResult(
      status: directResult.status,
      currentVersion: currentVersion,
      release: directResult.release!.copyWith(
        assets: rewrittenAssets,
        sourceLabel: '$labelPrefix ($host)',
      ),
    );
  }

  return UpdateCheckResult(
    status: UpdateCheckStatus.error,
    currentVersion: currentVersion,
    errorMessage: '国内镜像暂时不可用，请重试、切换 GitHub 或在「自定义」中填入其他镜像地址。',
  );
}

Future<UpdateCheckResult> _checkLatestReleaseViaGiteeStyleApi({
  required HttpClient client,
  required String currentVersion,
  required String apiBaseUrl,
  required String ownerRepo,
  required String platformName,
  required String webHost,
}) async {
  try {
    final normalizedApi = apiBaseUrl.replaceAll(RegExp(r'/+$'), '');
    final url = '$normalizedApi/repos/$ownerRepo/releases/latest';
    final req = await client.getUrl(Uri.parse(url)).timeout(const Duration(seconds: 15));
    req.headers.set(HttpHeaders.acceptHeader, 'application/json');
    req.headers.set(HttpHeaders.userAgentHeader, 'Rmsend/$currentVersion');
    final resp = await req.close().timeout(const Duration(seconds: 20));
    final body = await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 20));

    if (resp.statusCode == 404) {
      return UpdateCheckResult(
        status: UpdateCheckStatus.noReleaseYet,
        currentVersion: currentVersion,
      );
    }
    if (resp.statusCode != 200) {
      return UpdateCheckResult(
        status: UpdateCheckStatus.error,
        currentVersion: currentVersion,
        errorMessage: '$platformName API 请求失败（HTTP ${resp.statusCode}）。',
      );
    }

    final decoded = jsonDecode(body);
    if (decoded is! Map<String, dynamic>) {
      return UpdateCheckResult(
        status: UpdateCheckStatus.error,
        currentVersion: currentVersion,
        errorMessage: '$platformName 返回了无法解析的数据格式。',
      );
    }

    final tagName = (decoded['tag_name'] as String? ?? '').trim();
    if (tagName.isEmpty) {
      return UpdateCheckResult(
        status: UpdateCheckStatus.noReleaseYet,
        currentVersion: currentVersion,
      );
    }

    final rawAssets = decoded['assets'] as List<dynamic>? ?? const [];
    final assets = <RmsendReleaseAsset>[];
    for (final entry in rawAssets.whereType<Map<String, dynamic>>()) {
      final rawUrl = (entry['browser_download_url'] as String? ?? entry['download_url'] as String? ?? '').trim();
      if (rawUrl.isEmpty) {
        continue;
      }
      var name = (entry['name'] as String? ?? '').trim();
      if (name.isEmpty) {
        name = p.basename(Uri.tryParse(rawUrl)?.path ?? '');
      }
      if (name.isEmpty) {
        continue;
      }
      final candidate = RmsendReleaseAsset(
        name: name,
        downloadUrl: rawUrl,
        size: (entry['size'] as num?)?.toInt() ?? 0,
      );
      if (isSourceArchiveAsset(candidate)) {
        continue;
      }
      assets.add(candidate);
    }

    final release = RmsendReleaseInfo(
      tagName: tagName,
      name: (decoded['name'] as String? ?? tagName).trim(),
      body: decoded['body'] as String? ?? '',
      htmlUrl: (decoded['html_url'] as String? ?? 'https://$webHost/$ownerRepo/releases/tag/$tagName').trim(),
      publishedAt: decoded['published_at'] != null
          ? DateTime.tryParse(decoded['published_at'] as String)
          : (decoded['created_at'] != null ? DateTime.tryParse(decoded['created_at'] as String) : null),
      assets: assets,
      sourceLabel: '$platformName ($ownerRepo)',
    );
    final hasUpdate = isNewerVersion(release.tagName, currentVersion);
    return UpdateCheckResult(
      status: hasUpdate ? UpdateCheckStatus.updateAvailable : UpdateCheckStatus.upToDate,
      currentVersion: currentVersion,
      release: release,
    );
  } on SocketException {
    return UpdateCheckResult(
      status: UpdateCheckStatus.error,
      currentVersion: currentVersion,
      errorMessage: '无法连接 $platformName，请检查网络或仓库地址。',
    );
  } on TimeoutException {
    return UpdateCheckResult(
      status: UpdateCheckStatus.error,
      currentVersion: currentVersion,
      errorMessage: '连接 $platformName 超时，请稍后重试。',
    );
  } catch (e) {
    return UpdateCheckResult(
      status: UpdateCheckStatus.error,
      currentVersion: currentVersion,
      errorMessage: '检查 $platformName 更新失败：$e',
    );
  }
}

Future<UpdateCheckResult> _checkLatestReleaseDirectGitHub({
  required HttpClient client,
  required String currentVersion,
  required String apiUrl,
  required String webLatestUrl,
  required String downloadBaseUrl,
}) async {
  try {
    final request = await client.getUrl(Uri.parse(apiUrl)).timeout(const Duration(seconds: 15));
    request.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
    request.headers.set(HttpHeaders.userAgentHeader, 'Rmsend/$currentVersion');
    final response = await request.close().timeout(const Duration(seconds: 20));
    final body = await response.transform(utf8.decoder).join().timeout(const Duration(seconds: 20));

    if (response.statusCode == 200) {
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) {
        return UpdateCheckResult(
          status: UpdateCheckStatus.error,
          currentVersion: currentVersion,
          errorMessage: 'GitHub 返回了无法解析的数据格式。',
        );
      }
      final release = RmsendReleaseInfo.fromJson(decoded, sourceLabel: 'GitHub');
      if (release.tagName.isEmpty) {
        return UpdateCheckResult(
          status: UpdateCheckStatus.noReleaseYet,
          currentVersion: currentVersion,
        );
      }
      final hasUpdate = isNewerVersion(release.tagName, currentVersion);
      return UpdateCheckResult(
        status: hasUpdate ? UpdateCheckStatus.updateAvailable : UpdateCheckStatus.upToDate,
        currentVersion: currentVersion,
        release: release,
      );
    }

    if (response.statusCode == 404) {
      return UpdateCheckResult(
        status: UpdateCheckStatus.noReleaseYet,
        currentVersion: currentVersion,
      );
    }

    if (response.statusCode == 403 || response.statusCode == 429) {
      final fallback = await _checkLatestReleaseViaWebRedirect(
        client: client,
        currentVersion: currentVersion,
        webLatestUrl: webLatestUrl,
        downloadBaseUrl: downloadBaseUrl,
      );
      if (fallback != null) {
        return UpdateCheckResult(
          status: fallback.status,
          currentVersion: fallback.currentVersion,
          release: fallback.release?.copyWith(sourceLabel: 'GitHub 网页直连'),
          errorMessage: fallback.errorMessage,
        );
      }
      return UpdateCheckResult(
        status: UpdateCheckStatus.error,
        currentVersion: currentVersion,
        errorMessage: 'GitHub API 请求受限（HTTP ${response.statusCode}），可切换「国内镜像」或稍后重试。',
      );
    }

    return UpdateCheckResult(
      status: UpdateCheckStatus.error,
      currentVersion: currentVersion,
      errorMessage: '检查更新失败（HTTP ${response.statusCode}）。',
    );
  } on SocketException {
    return UpdateCheckResult(
      status: UpdateCheckStatus.error,
      currentVersion: currentVersion,
      errorMessage: '无法连接 GitHub，请切换「国内镜像」或检查网络/代理设置。',
    );
  } on TimeoutException {
    return UpdateCheckResult(
      status: UpdateCheckStatus.error,
      currentVersion: currentVersion,
      errorMessage: '连接 GitHub 超时，可切换「国内镜像」重试。',
    );
  } catch (e) {
    return UpdateCheckResult(
      status: UpdateCheckStatus.error,
      currentVersion: currentVersion,
      errorMessage: '检查更新时出错：$e',
    );
  }
}

/// Queries the latest published Rmsend release from GitHub, a China mirror prefix list,
/// or a custom proxy prefix / Gitee / GitCode repository.
Future<UpdateCheckResult> checkLatestGitHubRelease({
  required String currentVersion,
  UpdateDownloadSource source = UpdateDownloadSource.github,
  TargetPlatform? platform,
  bool isPortable = false,
  String customMirrorUrl = '',
  List<String> chinaMirrorPrefixes = defaultChinaMirrorPrefixes,
  String? defaultGiteeMirrorRepo = rmsendGiteeMirrorRepo,
  String apiUrl = rmsendLatestReleaseApiUrl,
  String webLatestUrl = rmsendLatestReleaseWebUrl,
  String downloadBaseUrl = rmsendReleaseDownloadBaseUrl,
  String rawPubspecUrl = rmsendRawPubspecUrl,
  String rawChangelogUrl = rmsendRawChangelogUrl,
  String jsDelivrPubspecUrl = rmsendJsDelivrPubspecUrl,
  String jsDelivrChangelogUrl = rmsendJsDelivrChangelogUrl,
  String giteeApiBaseUrl = 'https://gitee.com/api/v5',
  String gitcodeApiBaseUrl = 'https://api.gitcode.com/api/v5',
}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
  try {
    switch (source) {
      case UpdateDownloadSource.github:
        return await _checkLatestReleaseDirectGitHub(
          client: client,
          currentVersion: currentVersion,
          apiUrl: apiUrl,
          webLatestUrl: webLatestUrl,
          downloadBaseUrl: downloadBaseUrl,
        );
      case UpdateDownloadSource.chinaMirror:
        final giteeRepo = defaultGiteeMirrorRepo?.trim() ?? '';
        if (giteeRepo.isNotEmpty) {
          final giteeResult = await _checkLatestReleaseViaGiteeStyleApi(
            client: client,
            currentVersion: currentVersion,
            apiBaseUrl: giteeApiBaseUrl,
            ownerRepo: giteeRepo,
            platformName: 'Gitee',
            webHost: 'gitee.com',
          );
          final giteeAssets = giteeResult.release?.assets ?? const <RmsendReleaseAsset>[];
          final hasUsableBinary = platform != null
              ? selectPlatformAsset(giteeAssets, platform: platform, isPortable: isPortable) != null
              : giteeAssets.any((a) => !isSourceArchiveAsset(a));
          if (giteeResult.status == UpdateCheckStatus.upToDate || (giteeResult.status == UpdateCheckStatus.updateAvailable && hasUsableBinary)) {
            return giteeResult;
          }
        }
        return await _checkLatestReleaseViaMirrorPrefixes(
          client: client,
          currentVersion: currentVersion,
          prefixes: chinaMirrorPrefixes,
          labelPrefix: '国内镜像',
          apiUrl: apiUrl,
          webLatestUrl: webLatestUrl,
          downloadBaseUrl: downloadBaseUrl,
          rawPubspecUrl: rawPubspecUrl,
          rawChangelogUrl: rawChangelogUrl,
          jsDelivrPubspecUrl: jsDelivrPubspecUrl,
          jsDelivrChangelogUrl: jsDelivrChangelogUrl,
        );
      case UpdateDownloadSource.custom:
        final classified = classifyCustomMirror(customMirrorUrl);
        switch (classified.kind) {
          case 'gitee':
            return await _checkLatestReleaseViaGiteeStyleApi(
              client: client,
              currentVersion: currentVersion,
              apiBaseUrl: giteeApiBaseUrl,
              ownerRepo: classified.normalized,
              platformName: 'Gitee',
              webHost: 'gitee.com',
            );
          case 'gitcode':
            return await _checkLatestReleaseViaGiteeStyleApi(
              client: client,
              currentVersion: currentVersion,
              apiBaseUrl: gitcodeApiBaseUrl,
              ownerRepo: classified.normalized,
              platformName: 'GitCode',
              webHost: 'gitcode.com',
            );
          case 'prefix':
            return await _checkLatestReleaseViaMirrorPrefixes(
              client: client,
              currentVersion: currentVersion,
              prefixes: [classified.normalized],
              labelPrefix: '自定义镜像',
              apiUrl: apiUrl,
              webLatestUrl: webLatestUrl,
              downloadBaseUrl: downloadBaseUrl,
              rawPubspecUrl: rawPubspecUrl,
              rawChangelogUrl: rawChangelogUrl,
              jsDelivrPubspecUrl: jsDelivrPubspecUrl,
              jsDelivrChangelogUrl: jsDelivrChangelogUrl,
            );
          default:
            return UpdateCheckResult(
              status: UpdateCheckStatus.error,
              currentVersion: currentVersion,
              errorMessage: '请填入有效的镜像前缀（如 https://gh-proxy.com/）或 Gitee / GitCode 仓库地址。',
            );
        }
    }
  } finally {
    client.close(force: true);
  }
}

/// Returns true when the running Windows binary appears to be an Inno Setup
/// installation (detected via `unins000.exe` next to the executable).
bool isWindowsInnoInstall() {
  if (defaultTargetPlatform != TargetPlatform.windows) {
    return false;
  }
  try {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    return File(p.join(exeDir, 'unins000.exe')).existsSync();
  } catch (_) {
    return false;
  }
}

/// Builds a PowerShell script that waits for the current portable process to
/// exit, extracts [zipPath], overwrites [appDir], relaunches [exeName], and
/// removes temporary update files.
String buildWindowsPortableUpdaterScript({
  required int pid,
  required String zipPath,
  required String appDir,
  required String exeName,
}) {
  String esc(String value) => value.replaceAll("'", "''");
  final safeZip = esc(zipPath);
  final safeDir = esc(appDir);
  final safeExe = esc(exeName);
  return '''
\$ErrorActionPreference = 'Stop'
\$targetPid = $pid
\$zipPath = '$safeZip'
\$appDir = '$safeDir'
\$exePath = Join-Path \$appDir '$safeExe'
\$extractDir = Join-Path ([System.IO.Path]::GetDirectoryName(\$zipPath)) ('extract_' + [System.Guid]::NewGuid().ToString('N'))

for (\$i = 0; \$i -lt 40; \$i++) {
  if (-not (Get-Process -Id \$targetPid -ErrorAction SilentlyContinue)) { break }
  Start-Sleep -Milliseconds 500
}

try {
  New-Item -ItemType Directory -Force -Path \$extractDir | Out-Null
  Expand-Archive -LiteralPath \$zipPath -DestinationPath \$extractDir -Force
  Copy-Item -Path (Join-Path \$extractDir '*') -Destination \$appDir -Recurse -Force
  if (Test-Path -LiteralPath \$exePath) {
    Start-Process -FilePath \$exePath -WorkingDirectory \$appDir
  }
} finally {
  Remove-Item -LiteralPath \$extractDir -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath \$zipPath -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath \$PSCommandPath -Force -ErrorAction SilentlyContinue
}
''';
}

/// Opens the in-app GitHub Release checker dialog.
Future<void> showUpdateCheckDialog(BuildContext context, Ref ref) async {
  final cachedVersion = ref
      .read(versionProvider)
      .maybeWhen(
        data: (version) => version.version,
        orElse: () => null,
      );
  final String currentVersion;
  if (cachedVersion != null && cachedVersion.isNotEmpty) {
    currentVersion = cachedVersion;
  } else {
    final info = await PackageInfo.fromPlatform();
    currentVersion = info.version;
  }

  final persistence = ref.read(persistenceProvider);
  final isPortable = defaultTargetPlatform == TargetPlatform.windows ? !isWindowsInnoInstall() : persistence.isPortableMode();
  if (!context.mounted) {
    return;
  }

  await showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (_) => _UpdateCheckDialog(
      currentVersion: currentVersion,
      isPortable: isPortable,
      persistence: persistence,
    ),
  );
}

class _UpdateCheckDialog extends StatefulWidget {
  final String currentVersion;
  final bool isPortable;
  final PersistenceService persistence;

  const _UpdateCheckDialog({
    required this.currentVersion,
    required this.isPortable,
    required this.persistence,
  });

  @override
  State<_UpdateCheckDialog> createState() => _UpdateCheckDialogState();
}

class _UpdateCheckDialogState extends State<_UpdateCheckDialog> {
  late UpdateDownloadSource _source;
  late final TextEditingController _customUrlController;
  UpdateCheckResult? _result;
  bool _checking = true;
  bool _downloading = false;
  bool _cancelled = false;
  double? _progress;
  int _receivedBytes = 0;
  int _totalBytes = 0;
  String? _statusMessage;
  String? _downloadError;
  HttpClient? _downloadClient;
  String? _partialFilePath;

  @override
  void initState() {
    super.initState();
    _source = UpdateDownloadSource.fromStorageKey(widget.persistence.getUpdateDownloadSource());
    _customUrlController = TextEditingController(text: widget.persistence.getCustomUpdateMirrorUrl());
    unawaited(_check());
  }

  @override
  void dispose() {
    _cancelled = true;
    _downloadClient?.close(force: true);
    _customUrlController.dispose();
    super.dispose();
  }

  Future<void> _selectSource(UpdateDownloadSource next) async {
    if (_downloading || _source == next) {
      return;
    }
    setState(() {
      _source = next;
    });
    await widget.persistence.setUpdateDownloadSource(next.storageKey);
    if (next != UpdateDownloadSource.custom || _customUrlController.text.trim().isNotEmpty) {
      await _check();
    } else if (mounted) {
      setState(() {
        _checking = false;
        _result = UpdateCheckResult(
          status: UpdateCheckStatus.error,
          currentVersion: widget.currentVersion,
          errorMessage: '请填入镜像前缀（如 https://gh-proxy.com/）或 Gitee / GitCode 仓库地址，然后点击「应用」。',
        );
      });
    }
  }

  Future<void> _applyCustomMirror() async {
    final trimmed = _customUrlController.text.trim();
    await widget.persistence.setCustomUpdateMirrorUrl(trimmed);
    await _check();
  }

  Widget _buildSourceSelector(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              '下载源：',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            for (final option in UpdateDownloadSource.values)
              ChoiceChip(
                label: Text(option.label),
                visualDensity: VisualDensity.compact,
                selected: _source == option,
                onSelected: _downloading ? null : (_) => unawaited(_selectSource(option)),
              ),
          ],
        ),
        if (_source == UpdateDownloadSource.custom) ...[
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _customUrlController,
                  enabled: !_downloading,
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: '镜像前缀或 Gitee/GitCode 仓库地址',
                    hintStyle: theme.textTheme.bodySmall,
                    border: const OutlineInputBorder(),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  ),
                  style: theme.textTheme.bodySmall,
                  onSubmitted: (_) => unawaited(_applyCustomMirror()),
                ),
              ),
              const SizedBox(width: 6),
              TextButton(
                onPressed: _downloading ? null : () => unawaited(_applyCustomMirror()),
                child: const Text('应用'),
              ),
            ],
          ),
        ],
      ],
    );
  }

  Future<void> _check() async {
    final customUrl = _customUrlController.text.trim();
    setState(() {
      _checking = true;
      _statusMessage = null;
      _downloadError = null;
    });
    final result = await checkLatestGitHubRelease(
      currentVersion: widget.currentVersion,
      source: _source,
      platform: defaultTargetPlatform,
      isPortable: widget.isPortable,
      customMirrorUrl: customUrl,
    );
    if (!mounted) {
      return;
    }
    setState(() {
      _result = result;
      _checking = false;
    });
  }

  Future<void> _openUrl(String url) async {
    await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
  }

  Future<void> _cancelDownload() async {
    _cancelled = true;
    _downloadClient?.close(force: true);
    _downloadClient = null;
    final partial = _partialFilePath;
    if (partial != null) {
      try {
        final file = File(partial);
        if (await file.exists()) {
          await file.delete();
        }
      } catch (_) {}
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _downloading = false;
      _progress = null;
      _receivedBytes = 0;
      _totalBytes = 0;
      _downloadError = '已取消下载。';
    });
  }

  Future<void> _downloadAndInstall(RmsendReleaseAsset asset) async {
    setState(() {
      _downloading = true;
      _cancelled = false;
      _progress = null;
      _receivedBytes = 0;
      _totalBytes = asset.size;
      _statusMessage = null;
      _downloadError = null;
    });

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    _downloadClient = client;
    IOSink? sink;
    File? targetFile;

    try {
      final tempDir = await getTemporaryDirectory();
      final updatesDir = Directory(p.join(tempDir.path, 'rmsend_updates'));
      await updatesDir.create(recursive: true);
      try {
        await for (final entity in updatesDir.list()) {
          if (entity is File) {
            await entity.delete();
          }
        }
      } catch (_) {}

      final safeName = asset.name.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_');
      targetFile = File(p.join(updatesDir.path, safeName));
      _partialFilePath = targetFile.path;

      final request = await client.getUrl(Uri.parse(asset.downloadUrl)).timeout(const Duration(seconds: 20));
      request.headers.set(HttpHeaders.userAgentHeader, 'Rmsend/${widget.currentVersion}');
      final response = await request.close().timeout(const Duration(seconds: 30));

      if (response.statusCode != 200) {
        throw HttpException('下载失败（HTTP ${response.statusCode}）');
      }

      final contentLength = response.contentLength > 0 ? response.contentLength : asset.size;
      if (mounted) {
        setState(() {
          _totalBytes = contentLength > 0 ? contentLength : 0;
        });
      }

      final digestSink = _DigestSink();
      final hashInput = sha256.startChunkedConversion(digestSink);
      sink = targetFile.openWrite();
      var received = 0;
      var lastProgressUpdate = DateTime.fromMillisecondsSinceEpoch(0);
      await for (final chunk in response) {
        if (_cancelled) {
          throw const _DownloadCancelledException();
        }
        sink.add(chunk);
        hashInput.add(chunk);
        received += chunk.length;
        final now = DateTime.now();
        if (mounted && now.difference(lastProgressUpdate) >= const Duration(milliseconds: 100)) {
          lastProgressUpdate = now;
          setState(() {
            _receivedBytes = received;
            _progress = contentLength > 0 ? (received / contentLength).clamp(0.0, 1.0) : null;
          });
        }
      }

      hashInput.close();
      await sink.flush();
      await sink.close();
      sink = null;

      if (mounted) {
        setState(() {
          _receivedBytes = received;
          _progress = 1.0;
        });
      }

      final releaseAssets = _result?.release?.assets ?? const <RmsendReleaseAsset>[];
      final checksumAsset = findChecksumAsset(releaseAssets, asset.name);
      if (checksumAsset != null && digestSink.value != null) {
        final checksumReq = await client.getUrl(Uri.parse(checksumAsset.downloadUrl)).timeout(const Duration(seconds: 10));
        checksumReq.headers.set(HttpHeaders.userAgentHeader, 'Rmsend/${widget.currentVersion}');
        final checksumResp = await checksumReq.close().timeout(const Duration(seconds: 10));
        if (checksumResp.statusCode == 200) {
          final checksumBody = await checksumResp.transform(utf8.decoder).join().timeout(const Duration(seconds: 10));
          final parsed = parseSha256Sums(checksumBody);
          String? expectedHash = parsed[asset.name.toLowerCase()];
          if (expectedHash == null && checksumAsset.name.toLowerCase().endsWith('.sha256')) {
            final parts = checksumBody.trim().split(RegExp(r'\s+'));
            final trimmed = parts.isNotEmpty ? parts.first : '';
            if (_sha256HexPattern.hasMatch(trimmed)) {
              expectedHash = trimmed.toLowerCase();
            }
          }
          final actualHash = digestSink.value.toString().toLowerCase();
          if (expectedHash != null && expectedHash != actualHash) {
            try {
              await targetFile.delete();
            } catch (_) {}
            if (!mounted) {
              return;
            }
            setState(() {
              _downloading = false;
              _progress = null;
              _downloadError = '安装包 SHA-256 校验失败，已自动删除，请重试或前往 GitHub 手动下载。';
            });
            return;
          }
        }
      }

      if (!mounted) {
        return;
      }
      setState(() {
        _downloading = false;
        _progress = 1.0;
      });

      if (defaultTargetPlatform == TargetPlatform.android) {
        final installStatus = await installApkAndroid(targetFile.path);
        if (!mounted) {
          return;
        }
        if (installStatus == 'started') {
          setState(() => _statusMessage = '校验通过，正在调起系统覆盖安装…');
          return;
        }
        if (installStatus == 'permission_required') {
          setState(() => _statusMessage = '请在系统设置中允许 Rmsend 安装未知应用，返回后将自动继续覆盖安装。');
          return;
        }
        final openResult = await OpenFile.open(targetFile.path, type: 'application/vnd.android.package-archive');
        if (!mounted) {
          return;
        }
        if (openResult.type != ResultType.done) {
          setState(() {
            _downloadError = '安装包已下载至 ${targetFile!.path}，但无法自动打开：${openResult.message}（请确认已允许安装未知来源应用）';
          });
        }
        return;
      }

      if (defaultTargetPlatform == TargetPlatform.windows) {
        final resolvedExe = File(Platform.resolvedExecutable);
        final appDir = resolvedExe.parent.path;
        final lowerName = targetFile.path.toLowerCase();
        if (lowerName.endsWith('.exe')) {
          setState(() => _statusMessage = '校验通过，正在自动静默覆盖安装并重启…');
          await Process.start(
            targetFile.path,
            [
              '/SILENT',
              '/SUPPRESSMSGBOXES',
              '/NORESTART',
              '/CLOSEAPPLICATIONS',
              '/RESTARTAPPLICATIONS',
              '/DIR=$appDir',
            ],
            mode: ProcessStartMode.detached,
          );
          await Future<void>.delayed(const Duration(milliseconds: 400));
          exit(0);
        }
        if (lowerName.endsWith('.zip')) {
          setState(() => _statusMessage = '校验通过，正在自动覆盖旧版本并重启…');
          final scriptFile = File(p.join(updatesDir.path, 'apply_update.ps1'));
          final script = buildWindowsPortableUpdaterScript(
            pid: pid,
            zipPath: targetFile.path,
            appDir: appDir,
            exeName: p.basename(resolvedExe.path),
          );
          await scriptFile.writeAsString(script, flush: true);
          await Process.start(
            'powershell.exe',
            ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', scriptFile.path],
            mode: ProcessStartMode.detached,
          );
          await Future<void>.delayed(const Duration(milliseconds: 400));
          exit(0);
        }
      }

      final openResult = await OpenFile.open(targetFile.path);
      if (!mounted) {
        return;
      }
      if (openResult.type != ResultType.done) {
        setState(() {
          _downloadError = '安装包已下载至 ${targetFile!.path}，但无法自动打开：${openResult.message}';
        });
      }
    } on _DownloadCancelledException {
      await sink?.close();
      sink = null;
      if (targetFile != null && await targetFile.exists()) {
        await targetFile.delete();
      }
    } catch (e) {
      await sink?.close();
      sink = null;
      if (targetFile != null && await targetFile.exists()) {
        try {
          await targetFile.delete();
        } catch (_) {}
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _downloading = false;
        _progress = null;
        _downloadError = '下载失败：$e';
      });
    } finally {
      await sink?.close();
      client.close(force: true);
      if (identical(_downloadClient, client)) {
        _downloadClient = null;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    if (_checking) {
      return AlertDialog(
        title: const Text('检查更新'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildSourceSelector(context),
              const SizedBox(height: 16),
              Row(
                children: [
                  const SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(strokeWidth: 2.5),
                  ),
                  const SizedBox(width: 14),
                  Expanded(child: Text('正在从「${_source.label}」检查最新版本…')),
                ],
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
        ],
      );
    }

    final result = _result;
    if (result == null) {
      return const SizedBox.shrink();
    }

    switch (result.status) {
      case UpdateCheckStatus.noReleaseYet:
        return AlertDialog(
          title: const Text('检查更新'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildSourceSelector(context),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Icon(Icons.info_outline, color: colorScheme.primary),
                    const SizedBox(width: 8),
                    const Expanded(child: Text('当前源暂未发布正式 Release')),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  '当前版本：v${widget.currentVersion}\n推送 v* 标签后会自动构建并发布安装包。',
                  style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant, height: 1.5),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => _openUrl(rmsendReleasesPageUrl),
              child: const Text('打开 Releases'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('知道了'),
            ),
          ],
        );

      case UpdateCheckStatus.error:
        return AlertDialog(
          title: const Text('检查更新'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildSourceSelector(context),
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.error_outline, color: colorScheme.error),
                    const SizedBox(width: 8),
                    Expanded(child: Text(result.errorMessage ?? '检查更新失败。')),
                  ],
                ),
              ],
            ),
          ),
          actions: [
            if (_source == UpdateDownloadSource.github)
              TextButton(
                onPressed: () => unawaited(_selectSource(UpdateDownloadSource.chinaMirror)),
                child: const Text('改用国内镜像重试'),
              ),
            TextButton(
              onPressed: () => _openUrl(rmsendReleasesPageUrl),
              child: const Text('打开 Releases'),
            ),
            TextButton(
              onPressed: _check,
              child: const Text('重试'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('关闭'),
            ),
          ],
        );

      case UpdateCheckStatus.upToDate:
        return AlertDialog(
          title: const Text('检查更新'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildSourceSelector(context),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Icon(Icons.check_circle_outline, color: colorScheme.primary),
                    const SizedBox(width: 8),
                    Expanded(child: Text('已是最新版本（v${widget.currentVersion}）')),
                  ],
                ),
                if (result.release != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    '最新 Release：${result.release!.tagName}'
                    '${result.release!.sourceLabel != null ? ' · ${result.release!.sourceLabel}' : ''}',
                    style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => _openUrl(result.release?.htmlUrl ?? rmsendReleasesPageUrl),
              child: const Text('打开 Releases'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('知道了'),
            ),
          ],
        );

      case UpdateCheckStatus.updateAvailable:
        final release = result.release!;
        final asset = selectPlatformAsset(
          release.assets,
          platform: defaultTargetPlatform,
          isPortable: widget.isPortable,
        );

        return AlertDialog(
          title: const Text('发现新版本'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildSourceSelector(context),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    RmsendStatusPill(
                      label: 'v${widget.currentVersion} → ${release.tagName}',
                      icon: Icons.system_update_alt,
                    ),
                    if (asset != null)
                      Text(
                        asset.size > 0 ? '${asset.name} (${_formatBytes(asset.size)})' : asset.name,
                        style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                      ),
                  ],
                ),
                if (release.sourceLabel != null) ...[
                  const SizedBox(height: 6),
                  Text(
                    '当前来源：${release.sourceLabel}',
                    style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                  ),
                ],
                if (release.body.trim().isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text('更新内容', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold)),
                  const SizedBox(height: 6),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 220),
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: colorScheme.secondaryContainer.withValues(alpha: 0.45),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: SingleChildScrollView(
                        child: SelectableText(
                          release.body.trim(),
                          style: theme.textTheme.bodySmall?.copyWith(height: 1.5),
                        ),
                      ),
                    ),
                  ),
                ],
                if (asset == null) ...[
                  const SizedBox(height: 10),
                  Text(
                    '未找到当前平台的直链安装包，请点击「浏览器打开」手动下载。',
                    style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                  ),
                ],
                if (_downloading) ...[
                  const SizedBox(height: 14),
                  LinearProgressIndicator(value: _progress),
                  const SizedBox(height: 6),
                  Text(
                    _totalBytes > 0 ? '正在下载：${_formatBytes(_receivedBytes)} / ${_formatBytes(_totalBytes)}' : '正在下载：${_formatBytes(_receivedBytes)}',
                    style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                  ),
                ],
                if (_statusMessage != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    _statusMessage!,
                    style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.primary, height: 1.4),
                  ),
                ],
                if (_downloadError != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    _downloadError!,
                    style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.error),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            if (_downloading)
              TextButton(
                onPressed: _cancelDownload,
                child: const Text('取消'),
              )
            else
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('稍后'),
              ),
            TextButton(
              onPressed: () => _openUrl(release.htmlUrl),
              child: const Text('浏览器打开'),
            ),
            if (asset != null && !_downloading)
              FilledButton.icon(
                onPressed: () => _downloadAndInstall(asset),
                icon: const Icon(Icons.download, size: 18),
                label: const Text('立即下载并更新'),
              ),
          ],
        );
    }
  }
}

String _formatBytes(int bytes) {
  if (bytes <= 0) {
    return '0 B';
  }
  const mb = 1024 * 1024;
  const kb = 1024;
  if (bytes >= mb) {
    return '${(bytes / mb).toStringAsFixed(1)} MB';
  }
  if (bytes >= kb) {
    return '${(bytes / kb).toStringAsFixed(1)} KB';
  }
  return '$bytes B';
}

class _DownloadCancelledException implements Exception {
  const _DownloadCancelledException();
}
