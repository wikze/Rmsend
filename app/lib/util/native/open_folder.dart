import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart' as android_channel;
import 'package:logging/logging.dart';
import 'package:open_file/open_file.dart';

final _logger = Logger('OpenFolder');

typedef OpenFolderProcessRunner = Future<ProcessResult> Function(String executable, List<String> arguments);
typedef OpenFolderFileOpener = Future<OpenResult> Function(String path);
typedef OpenFolderContentUriOpener = Future<bool> Function(String uri);

/// Thrown when a folder cannot be opened.
///
/// [directoryNotFound] is true when the target desktop directory does not
/// exist. Callers can then ask the user whether to create and open it.
class OpenFolderException implements Exception {
  final String message;
  final String folderPath;
  final bool directoryNotFound;
  final Object? cause;

  const OpenFolderException(
    this.message, {
    required this.folderPath,
    this.directoryNotFound = false,
    this.cause,
  });

  @override
  String toString() => message;
}

/// Normalizes a folder path for [platform].
///
/// Windows accepts `/`, but explorer.exe and the open_file plugin expect
/// backslashes, so paths are normalized before being passed on.
String normalizeFolderPathForPlatform(String folderPath, TargetPlatform platform) {
  if (platform == TargetPlatform.windows) {
    return folderPath.replaceAll('/', '\\');
  }
  return folderPath;
}

/// Ensures [folderPath] ends with the platform's path separator.
String ensureTrailingFolderSeparator(String folderPath, TargetPlatform platform) {
  if (folderPath.endsWith('/') || folderPath.endsWith('\\')) {
    return folderPath;
  }
  return '$folderPath${platform == TargetPlatform.windows ? '\\' : '/'}';
}

/// Builds the executable and argument list used to reveal a file in the
/// desktop file manager.
///
/// Arguments are always passed as a list (never through a shell), so paths
/// containing spaces or Chinese characters stay a single argument.
/// Returns `null` for unsupported platforms.
({String executable, List<String> arguments})? buildShowInFileManagerCommand({
  required TargetPlatform platform,
  required String filePath,
}) {
  switch (platform) {
    case TargetPlatform.macOS:
      return (executable: 'open', arguments: ['-R', filePath]);
    case TargetPlatform.windows:
      return (executable: 'explorer.exe', arguments: ['/select,', filePath]);
    case TargetPlatform.linux:
      return (
        executable: 'dbus-send',
        arguments: [
          '--session',
          '--print-reply',
          '--dest=org.freedesktop.FileManager1',
          '/org/freedesktop/FileManager1',
          'org.freedesktop.FileManager1.ShowItems',
          'array:string:${Uri.file(filePath).toString()}',
          'string:',
        ],
      );
    default:
      return null;
  }
}

/// Opens the folder and optionally selects the file in the folder.
///
/// The optional parameters are dependency injections for tests; production
/// callers should only pass [folderPath] and optionally [fileName].
Future<void> openFolder({
  required String folderPath,
  String? fileName,
  @visibleForTesting TargetPlatform? platformOverride,
  @visibleForTesting OpenFolderProcessRunner? processRunner,
  @visibleForTesting OpenFolderFileOpener? openFileRunner,
  @visibleForTesting OpenFolderContentUriOpener? contentUriOpener,
  @visibleForTesting bool Function(String path)? directoryExists,
  @visibleForTesting bool Function(String path)? fileExists,
}) async {
  final platform = platformOverride ?? defaultTargetPlatform;
  final opener = openFileRunner ?? (path) => OpenFile.open(path);
  final openContentUri = contentUriOpener ?? (uri) => android_channel.openContentUri(uri: uri);
  final dirExists = directoryExists ?? (path) => Directory(path).existsSync();
  final targetFileExists = fileExists ?? (path) => File(path).existsSync();
  final runner = processRunner ?? Process.run;

  if (folderPath.startsWith('content://')) {
    try {
      final opened = await openContentUri(folderPath);
      if (!opened) {
        throw OpenFolderException('无法打开文件夹：$folderPath', folderPath: folderPath);
      }
      return;
    } on OpenFolderException {
      rethrow;
    } on PlatformException catch (e) {
      throw OpenFolderException(_describePlatformException(e), folderPath: folderPath, cause: e);
    } catch (e) {
      throw OpenFolderException('无法打开文件夹：$e', folderPath: folderPath, cause: e);
    }
  }

  final isDesktop = platform == TargetPlatform.windows || platform == TargetPlatform.linux || platform == TargetPlatform.macOS;
  final normalizedPath = normalizeFolderPathForPlatform(folderPath, platform);

  if (isDesktop && !dirExists(normalizedPath)) {
    throw OpenFolderException('目录不存在：$folderPath', folderPath: folderPath, directoryNotFound: true);
  }

  if (fileName != null && isDesktop) {
    // open folder and select file
    final result = await _showInFileManager(
      platform: platform,
      folderPath: normalizedPath,
      fileName: fileName,
      processRunner: runner,
      fileExists: targetFileExists,
    );
    _logger.info('Open folder result: $result, path: $normalizedPath, file: $fileName');
    if (result) {
      return;
    }
    // fall through: open the folder without selecting the file
  }

  if (platform == TargetPlatform.android) {
    // Normal Android paths are first handed to the existing channel. The
    // native side may be able to open a directory URI; when it cannot, fall
    // back to the open_file plugin instead of failing the action.
    try {
      final opened = await openContentUri(normalizedPath);
      if (opened) {
        _logger.info('Open folder result: via Android channel, path: $normalizedPath');
        return;
      }
      _logger.info('Android channel did not open folder, falling back to OpenFile: $normalizedPath');
    } on PlatformException catch (e) {
      _logger.warning('Android channel failed to open folder, falling back to OpenFile', e);
    } catch (e) {
      _logger.warning('Android channel failed to open folder, falling back to OpenFile', e);
    }
  }

  final pathToOpen = ensureTrailingFolderSeparator(normalizedPath, platform);
  final OpenResult result;
  try {
    result = await opener(pathToOpen);
  } catch (e) {
    throw OpenFolderException('无法打开文件夹：$e', folderPath: folderPath, cause: e);
  }
  _logger.info('Open folder result: ${result.message}, path: $pathToOpen');
  if (result.type != ResultType.done) {
    throw OpenFolderException(
      result.message.trim().isEmpty ? '无法打开文件夹：${result.type.name}' : '无法打开文件夹：${result.message}',
      folderPath: folderPath,
      cause: result.type,
    );
  }
}

String _describePlatformException(PlatformException e) {
  final detail = e.message?.trim();
  if (detail == null || detail.isEmpty) {
    return '无法打开文件夹（${e.code}）';
  }
  return '无法打开文件夹（${e.code}）：$detail';
}

/// Opens [folderPath] in the platform's file manager with [fileName] selected.
Future<bool> _showInFileManager({
  required TargetPlatform platform,
  required String folderPath,
  required String fileName,
  required OpenFolderProcessRunner processRunner,
  required bool Function(String path) fileExists,
}) async {
  final separator = platform == TargetPlatform.windows ? '\\' : '/';
  final normalizedFolder = normalizeFolderPathForPlatform(folderPath, platform);
  final filePath = normalizedFolder.endsWith('/') || normalizedFolder.endsWith('\\')
      ? '$normalizedFolder$fileName'
      : '$normalizedFolder$separator$fileName';
  if (!fileExists(filePath)) {
    return false;
  }

  final command = buildShowInFileManagerCommand(platform: platform, filePath: filePath);
  if (command == null) {
    return false;
  }

  try {
    final result = await processRunner(command.executable, command.arguments);
    if (platform == TargetPlatform.windows) {
      // explorer.exe exit codes are meaningless (it usually returns 1 even on success)
      return true;
    }
    return result.exitCode == 0;
  } catch (e) {
    _logger.warning('Failed to show file in file manager', e);
    return false;
  }
}
