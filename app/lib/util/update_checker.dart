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
const String rmsendLatestReleaseApiUrl = 'https://api.github.com/repos/$rmsendGitHubRepo/releases/latest';
const String rmsendReleasesPageUrl = 'https://github.com/$rmsendGitHubRepo/releases';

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

  const RmsendReleaseInfo({
    required this.tagName,
    required this.name,
    required this.body,
    required this.htmlUrl,
    required this.publishedAt,
    required this.assets,
  });

  factory RmsendReleaseInfo.fromJson(Map<String, dynamic> json) {
    final rawAssets = json['assets'] as List<dynamic>? ?? const [];
    final publishedRaw = json['published_at'] as String?;
    return RmsendReleaseInfo(
      tagName: json['tag_name'] as String? ?? '',
      name: json['name'] as String? ?? '',
      body: json['body'] as String? ?? '',
      htmlUrl: json['html_url'] as String? ?? rmsendReleasesPageUrl,
      publishedAt: publishedRaw != null ? DateTime.tryParse(publishedRaw) : null,
      assets: rawAssets.whereType<Map<String, dynamic>>().map(RmsendReleaseAsset.fromJson).toList(),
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
      if (asset.downloadUrl.isNotEmpty && predicate(asset.name.toLowerCase())) {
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

/// Queries GitHub Releases API for the latest published Rmsend release.
Future<UpdateCheckResult> checkLatestGitHubRelease({
  required String currentVersion,
  String apiUrl = rmsendLatestReleaseApiUrl,
}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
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
      final release = RmsendReleaseInfo.fromJson(decoded);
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
      return UpdateCheckResult(
        status: UpdateCheckStatus.error,
        currentVersion: currentVersion,
        errorMessage: 'GitHub API 请求受限（HTTP ${response.statusCode}），请稍后重试或直接打开 Releases 页面。',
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
      errorMessage: '无法连接 GitHub，请检查网络或代理设置。',
    );
  } on TimeoutException {
    return UpdateCheckResult(
      status: UpdateCheckStatus.error,
      currentVersion: currentVersion,
      errorMessage: '连接 GitHub 超时，请稍后重试。',
    );
  } catch (e) {
    return UpdateCheckResult(
      status: UpdateCheckStatus.error,
      currentVersion: currentVersion,
      errorMessage: '检查更新时出错：$e',
    );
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

  final isPortable = defaultTargetPlatform == TargetPlatform.windows ? !isWindowsInnoInstall() : ref.read(persistenceProvider).isPortableMode();
  if (!context.mounted) {
    return;
  }

  await showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (_) => _UpdateCheckDialog(
      currentVersion: currentVersion,
      isPortable: isPortable,
    ),
  );
}

class _UpdateCheckDialog extends StatefulWidget {
  final String currentVersion;
  final bool isPortable;

  const _UpdateCheckDialog({
    required this.currentVersion,
    required this.isPortable,
  });

  @override
  State<_UpdateCheckDialog> createState() => _UpdateCheckDialogState();
}

class _UpdateCheckDialogState extends State<_UpdateCheckDialog> {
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
    unawaited(_check());
  }

  @override
  void dispose() {
    _cancelled = true;
    _downloadClient?.close(force: true);
    super.dispose();
  }

  Future<void> _check() async {
    setState(() {
      _checking = true;
      _statusMessage = null;
      _downloadError = null;
    });
    final result = await checkLatestGitHubRelease(currentVersion: widget.currentVersion);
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
        content: const Row(
          children: [
            SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            ),
            SizedBox(width: 14),
            Expanded(child: Text('正在检查 GitHub 最新版本…')),
          ],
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
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.info_outline, color: colorScheme.primary),
                  const SizedBox(width: 8),
                  const Expanded(child: Text('GitHub 暂未发布正式 Release')),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                '当前版本：v${widget.currentVersion}\n推送 v* 标签后会自动构建并发布安装包。',
                style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant, height: 1.5),
              ),
            ],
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
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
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
          actions: [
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
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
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
                  'GitHub 最新 Release：${result.release!.tagName}',
                  style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                ),
              ],
            ],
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
                        '${asset.name} (${_formatBytes(asset.size)})',
                        style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                      ),
                  ],
                ),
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
