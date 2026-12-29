import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/util/native/directories.dart';
import 'package:localsend_app/util/native/open_folder.dart';

typedef OpenFolderRunner = Future<void> Function(String folderPath);

/// Shared UI action for "打开下载文件夹".
///
/// [destination] is the configured receive folder. When it is `null`, the
/// platform default downloads directory is resolved lazily. Failures are shown
/// to the user with a [SnackBar], and a missing desktop directory offers to be
/// created before opening it again.
Future<void> openDownloadFolderWithFeedback(
  BuildContext context, {
  String? destination,
  OpenFolderRunner? openFolderRunner,
  Future<String> Function()? defaultDestinationProvider,
  Future<void> Function(String path)? createDirectory,
}) async {
  final open = openFolderRunner ?? (path) => openFolder(folderPath: path);
  final create = createDirectory ?? (path) => Directory(path).create(recursive: true);

  String folderPath;
  try {
    folderPath = (destination == null || destination.trim().isEmpty)
        ? await (defaultDestinationProvider ?? getDefaultDestinationDirectory)()
        : destination;
  } catch (e) {
    if (context.mounted) {
      _showOpenFolderMessage(context, '无法获取下载文件夹：${_describeGenericError(e)}');
    }
    return;
  }

  if (folderPath.trim().isEmpty) {
    if (context.mounted) {
      _showOpenFolderMessage(context, '无法获取下载文件夹路径');
    }
    return;
  }

  try {
    await open(folderPath);
  } on OpenFolderException catch (e) {
    if (!context.mounted) {
      return;
    }
    if (e.directoryNotFound && !folderPath.startsWith('content://')) {
      final shouldCreate = await showDialog<bool>(
        context: context,
        builder: (dialogContext) {
          return AlertDialog(
            title: const Text('目录不存在'),
            content: Text('目录不存在：$folderPath\n是否创建并打开？'),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('创建并打开'),
              ),
            ],
          );
        },
      );
      if (shouldCreate != true) {
        return;
      }
      try {
        await create(folderPath);
        await open(folderPath);
      } catch (retryError) {
        if (context.mounted) {
          _showOpenFolderMessage(context, _describeOpenError(retryError));
        }
      }
      return;
    }
    _showOpenFolderMessage(context, _describeOpenError(e));
  } catch (e) {
    if (context.mounted) {
      _showOpenFolderMessage(context, _describeOpenError(e));
    }
  }
}

String _describeOpenError(Object error) {
  if (error is OpenFolderException) {
    return error.message;
  }
  if (error is PlatformException) {
    return '无法打开文件夹：${_describeGenericError(error)}';
  }
  return '无法打开文件夹：$error';
}

String _describeGenericError(Object error) {
  if (error is PlatformException) {
    final detail = error.message?.trim();
    if (detail != null && detail.isNotEmpty) {
      return '${error.code}: $detail';
    }
    return error.code;
  }
  if (error is OpenFolderException) {
    return error.message;
  }
  return error.toString();
}

void _showOpenFolderMessage(BuildContext context, String message) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) {
    return;
  }
  messenger.showSnackBar(SnackBar(content: Text(message)));
}
