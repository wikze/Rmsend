import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/util/native/open_folder.dart';
import 'package:open_file/open_file.dart';

void main() {
  group('normalizeFolderPathForPlatform / ensureTrailingFolderSeparator', () {
    test('Windows 将正斜杠规范为反斜杠', () {
      expect(normalizeFolderPathForPlatform('C:/用户/我的 下载', TargetPlatform.windows), r'C:\用户\我的 下载');
    });

    test('非 Windows 保留原始分隔符', () {
      expect(normalizeFolderPathForPlatform('/home/user/下载', TargetPlatform.linux), '/home/user/下载');
    });

    test('补全平台分隔符', () {
      expect(ensureTrailingFolderSeparator(r'C:\下载', TargetPlatform.windows), r'C:\下载\');
      expect(ensureTrailingFolderSeparator('/home/user/下载/', TargetPlatform.linux), '/home/user/下载/');
    });
  });

  group('buildShowInFileManagerCommand', () {
    test('Windows explorer.exe 列表传参且路径作为单个参数', () {
      final cmd = buildShowInFileManagerCommand(platform: TargetPlatform.windows, filePath: r'C:\用户\我的 文件\报告 final.pdf')!;
      expect(cmd.executable, 'explorer.exe');
      expect(cmd.arguments, [r'/select,', r'C:\用户\我的 文件\报告 final.pdf']);
      expect(cmd.arguments.length, 2);
    });

    test('macOS open -R', () {
      final cmd = buildShowInFileManagerCommand(platform: TargetPlatform.macOS, filePath: '/Users/me/下载/报告 final.pdf')!;
      expect(cmd.executable, 'open');
      expect(cmd.arguments, ['-R', '/Users/me/下载/报告 final.pdf']);
    });

    test('Linux dbus-send ShowItems', () {
      final cmd = buildShowInFileManagerCommand(platform: TargetPlatform.linux, filePath: '/home/me/下载/报告 final.pdf')!;
      expect(cmd.executable, 'dbus-send');
      expect(cmd.arguments.first, '--session');
      expect(cmd.arguments.contains('array:string:${Uri.file('/home/me/下载/报告 final.pdf')}'), isTrue);
    });
  });

  group('openFolder 桌面', () {
    test('Windows 有文件名时通过列表传参打开并选中，路径为反斜杠', () async {
      String? executable;
      List<String>? arguments;
      await openFolder(
        folderPath: 'C:/用户/我的 下载',
        fileName: '报告 final.pdf',
        platformOverride: TargetPlatform.windows,
        directoryExists: (_) => true,
        fileExists: (path) => path == r'C:\用户\我的 下载\报告 final.pdf',
        processRunner: (exe, args) async {
          executable = exe;
          arguments = args;
          return ProcessResult(1, 0, '', '');
        },
        openFileRunner: (_) async => fail('不应回退到 OpenFile'),
      );
      expect(executable, 'explorer.exe');
      expect(arguments, [r'/select,', r'C:\用户\我的 下载\报告 final.pdf']);
    });

    test('macOS 文件存在且返回 0 时不再打开目录', () async {
      String? executed;
      List<String>? args;
      await openFolder(
        folderPath: '/Users/测试 用户/下载',
        fileName: 'a.txt',
        platformOverride: TargetPlatform.macOS,
        directoryExists: (_) => true,
        fileExists: (_) => true,
        processRunner: (exe, arguments) async {
          executed = exe;
          args = arguments;
          return ProcessResult(0, 0, '', '');
        },
        openFileRunner: (_) async => fail('不应回退到 OpenFile'),
      );
      expect(executed, 'open');
      expect(args, ['-R', '/Users/测试 用户/下载/a.txt']);
    });

    test('Linux 文件不存在时回退为打开目录', () async {
      String? openedPath;
      await openFolder(
        folderPath: '/home/测试用户/我的 下载',
        fileName: 'missing.txt',
        platformOverride: TargetPlatform.linux,
        directoryExists: (_) => true,
        fileExists: (_) => false,
        processRunner: (_, _) async => fail('文件不存在不应调用 dbus-send'),
        openFileRunner: (path) async {
          openedPath = path;
          return OpenResult(type: ResultType.done, message: 'done');
        },
      );
      expect(openedPath, '/home/测试用户/我的 下载/');
    });

    test('目录不存在抛出 directoryNotFound 的 OpenFolderException，不调用任何打开器', () async {
      await expectLater(
        openFolder(
          folderPath: r'C:\不存在的目录\中文 空格',
          platformOverride: TargetPlatform.windows,
          directoryExists: (_) => false,
          openFileRunner: (_) async => fail('目录不存在不应调用 OpenFile'),
          processRunner: (_, _) async => fail('目录不存在不应调用 Process.run'),
        ),
        throwsA(
          isA<OpenFolderException>()
              .having((e) => e.directoryNotFound, 'directoryNotFound', isTrue)
              .having((e) => e.message, 'message', contains('目录不存在'))
              .having((e) => e.message, 'message', contains('中文 空格')),
        ),
      );
    });

    test('OpenFile 返回非 done 时抛出 OpenFolderException', () async {
      await expectLater(
        openFolder(
          folderPath: '/home/me/downloads',
          platformOverride: TargetPlatform.linux,
          directoryExists: (_) => true,
          openFileRunner: (_) async => OpenResult(type: ResultType.noAppToOpen, message: 'no app'),
        ),
        throwsA(
          isA<OpenFolderException>()
              .having((e) => e.directoryNotFound, 'directoryNotFound', isFalse)
              .having((e) => e.message, 'message', contains('no app')),
        ),
      );
    });

    test('OpenFile 抛异常时包装为 OpenFolderException', () async {
      await expectLater(
        openFolder(
          folderPath: '/home/me/downloads',
          platformOverride: TargetPlatform.linux,
          directoryExists: (_) => true,
          openFileRunner: (_) async => throw StateError('boom'),
        ),
        throwsA(isA<OpenFolderException>().having((e) => e.message, 'message', contains('boom'))),
      );
    });
  });

  group('openFolder content://', () {
    test('直接走 content URI 打开器', () async {
      final calls = <String>[];
      await openFolder(
        folderPath: 'content://com.android.externalstorage.documents/tree/primary%3ADownload',
        directoryExists: (_) => fail('content URI 不应检查本地目录'),
        contentUriOpener: (uri) async {
          calls.add(uri);
          return true;
        },
        openFileRunner: (_) async => fail('content URI 不应回退 OpenFile'),
      );
      expect(calls, ['content://com.android.externalstorage.documents/tree/primary%3ADownload']);
    });

    test('PlatformException 转为带清晰信息的 OpenFolderException', () async {
      await expectLater(
        openFolder(
          folderPath: 'content://com.android.externalstorage.documents/tree/primary%3ADownload',
          contentUriOpener: (_) async => throw PlatformException(code: 'OPEN_URI_FAILED', message: 'No app available'),
        ),
        throwsA(
          isA<OpenFolderException>()
              .having((e) => e.message, 'message', contains('OPEN_URI_FAILED'))
              .having((e) => e.message, 'message', contains('No app available')),
        ),
      );
    });

    test('打开器返回 false 时抛出 OpenFolderException', () async {
      await expectLater(
        openFolder(
          folderPath: 'content://com.android.externalstorage.documents/tree/primary%3ADownload',
          contentUriOpener: (_) async => false,
        ),
        throwsA(isA<OpenFolderException>()),
      );
    });
  });

  group('openFolder Android 普通路径', () {
    test('优先通过既有 Android channel 打开目录', () async {
      final calls = <String>[];
      await openFolder(
        folderPath: '/storage/emulated/0/Download',
        platformOverride: TargetPlatform.android,
        contentUriOpener: (path) async {
          calls.add(path);
          return true;
        },
        openFileRunner: (_) async => fail('channel 成功时不应回退 OpenFile'),
      );
      expect(calls, ['/storage/emulated/0/Download']);
    });

    test('channel 返回 false 时回退 OpenFile.open', () async {
      final calls = <String>[];
      await openFolder(
        folderPath: '/storage/emulated/0/Download',
        platformOverride: TargetPlatform.android,
        contentUriOpener: (path) async {
          calls.add('channel:$path');
          return false;
        },
        openFileRunner: (path) async {
          calls.add('open:$path');
          return OpenResult(type: ResultType.done, message: 'done');
        },
      );
      expect(calls, ['channel:/storage/emulated/0/Download', 'open:/storage/emulated/0/Download/']);
    });

    test('channel 抛 PlatformException 时回退 OpenFile.open', () async {
      String? opened;
      await openFolder(
        folderPath: '/storage/emulated/0/我的 下载',
        platformOverride: TargetPlatform.android,
        contentUriOpener: (_) async => throw PlatformException(code: 'OPEN_URI_FAILED', message: 'no activity'),
        openFileRunner: (path) async {
          opened = path;
          return OpenResult(type: ResultType.done, message: 'done');
        },
      );
      expect(opened, '/storage/emulated/0/我的 下载/');
    });

    test('channel 与 OpenFile 都失败时抛出清晰的 OpenFolderException', () async {
      await expectLater(
        openFolder(
          folderPath: '/storage/emulated/0/Download',
          platformOverride: TargetPlatform.android,
          contentUriOpener: (_) async => throw PlatformException(code: 'OPEN_URI_FAILED', message: 'no activity'),
          openFileRunner: (_) async => OpenResult(type: ResultType.error, message: 'open failed'),
        ),
        throwsA(isA<OpenFolderException>().having((e) => e.message, 'message', contains('open failed'))),
      );
    });
  });
}
