import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/util/native/open_folder.dart';
import 'package:localsend_app/util/native/open_folder_action.dart';

void main() {
  Future<void> pumpHost(WidgetTester tester, Future<void> Function(BuildContext context) onTap) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) {
              return Center(
                child: ElevatedButton(
                  onPressed: () => onTap(context),
                  child: const Text('go'),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  testWidgets('目录不存在时询问，取消后不创建不打开', (tester) async {
    var openCalls = 0;
    var createCalls = 0;
    await pumpHost(tester, (context) {
      return openDownloadFolderWithFeedback(
        context,
        destination: r'C:\不存在的目录',
        openFolderRunner: (_) async {
          openCalls++;
          throw const OpenFolderException('目录不存在：C:\\不存在的目录', folderPath: r'C:\不存在的目录', directoryNotFound: true);
        },
        createDirectory: (_) async => createCalls++,
      );
    });
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();

    expect(find.text('目录不存在'), findsOneWidget);
    expect(find.textContaining('是否创建并打开'), findsOneWidget);
    expect(find.text('创建并打开'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(createCalls, 0);
    expect(openCalls, 1);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('目录不存在时确认后创建并重新打开', (tester) async {
    final operations = <String>[];
    var attempts = 0;
    await pumpHost(tester, (context) {
      return openDownloadFolderWithFeedback(
        context,
        destination: r'C:\新的下载 目录',
        openFolderRunner: (path) async {
          attempts++;
          operations.add('open:$path');
          if (attempts == 1) {
            throw OpenFolderException('目录不存在：$path', folderPath: path, directoryNotFound: true);
          }
        },
        createDirectory: (path) async => operations.add('create:$path'),
      );
    });
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('创建并打开'));
    await tester.pumpAndSettle();

    expect(operations, [
      r'open:C:\新的下载 目录',
      r'create:C:\新的下载 目录',
      r'open:C:\新的下载 目录',
    ]);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('未配置目录时解析默认目录并打开', (tester) async {
    String? opened;
    String? resolvedDefault;
    await pumpHost(tester, (context) {
      return openDownloadFolderWithFeedback(
        context,
        destination: null,
        defaultDestinationProvider: () async {
          resolvedDefault = '/home/用户/Downloads';
          return resolvedDefault!;
        },
        openFolderRunner: (path) async => opened = path,
      );
    });
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();

    expect(resolvedDefault, '/home/用户/Downloads');
    expect(opened, '/home/用户/Downloads');
  });

  testWidgets('打开失败显示可见 SnackBar', (tester) async {
    await pumpHost(tester, (context) {
      return openDownloadFolderWithFeedback(
        context,
        destination: 'content://com.android.externalstorage.documents/tree/primary%3ADownload',
        openFolderRunner: (_) async {
          throw const OpenFolderException(
            '无法打开文件夹（OPEN_URI_FAILED）：No app available',
            folderPath: 'content://com.android.externalstorage.documents/tree/primary%3ADownload',
          );
        },
      );
    });
    await tester.tap(find.text('go'));
    await tester.pump();

    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.textContaining('OPEN_URI_FAILED'), findsOneWidget);
    expect(find.textContaining('No app available'), findsOneWidget);
  });

  testWidgets('PlatformException 也显示可见 SnackBar', (tester) async {
    await pumpHost(tester, (context) {
      return openDownloadFolderWithFeedback(
        context,
        destination: 'content://com.android.externalstorage.documents/tree/primary%3ADownload',
        openFolderRunner: (_) async {
          throw PlatformException(code: 'OPEN_URI_FAILED', message: 'No app available');
        },
      );
    });
    await tester.tap(find.text('go'));
    await tester.pump();

    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.textContaining('OPEN_URI_FAILED'), findsOneWidget);
  });

  testWidgets('获取默认目录失败时显示可见 SnackBar', (tester) async {
    var opened = false;
    await pumpHost(tester, (context) {
      return openDownloadFolderWithFeedback(
        context,
        destination: null,
        defaultDestinationProvider: () async => throw StateError('path unavailable'),
        openFolderRunner: (_) async => opened = true,
      );
    });
    await tester.tap(find.text('go'));
    await tester.pump();

    expect(opened, isFalse);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.textContaining('无法获取下载文件夹'), findsOneWidget);
  });
}
