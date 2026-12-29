import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/config/theme.dart';
import 'package:localsend_app/model/persistence/color_mode.dart';
import 'package:localsend_app/model/state/wan_transfer_state.dart';
import 'package:localsend_app/pages/wan_progress_page.dart';
import 'package:localsend_app/provider/network/wan_transfer_provider.dart';
import 'package:localsend_app/widget/wan_transfer_pill.dart';
import 'package:refena_flutter/refena_flutter.dart';

const _launcherLabel = '打开 WAN 进度页';

({RefenaContainer container, WanTransferService service}) _createService() {
  final container = RefenaContainer();
  addTearDown(container.disposeContainer);
  return (container: container, service: container.read(wanTransferProvider));
}

WanTransferSession _completedSession(WanTransferService service, {required WanTransferDirection direction}) {
  final session = service.createSession(
    direction: direction,
    peerAlias: '对端',
    channelName: '测试频道',
    routeLabel: 'P2P 直连',
    files: const [WanTransferFileState(id: 'a', name: '报告 final.pdf', size: 1000)],
    phase: WanTransferPhase.completed,
  );
  return session;
}

Future<void> _pushProgressPage(WidgetTester tester, {required RefenaContainer container, required String sessionId}) async {
  final theme = getTheme(ColorMode.localsend, Colors.teal, Brightness.light, null, isTv: false);
  await tester.pumpWidget(
    RefenaScope.withContainer(
      container: container,
      ownsContainer: false,
      child: MaterialApp(
        theme: theme,
        builder: (context, child) => WanTransferPillHost(child: child!),
        home: Builder(
          builder: (context) {
            return Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () {
                    unawaited(
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(builder: (_) => WanProgressPage(sessionId: sessionId, autoFinish: false)),
                      ),
                    );
                  },
                  child: const Text(_launcherLabel),
                ),
              ),
            );
          },
        ),
      ),
    ),
  );
  await tester.tap(find.text(_launcherLabel));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('接收 completed 显示「打开下载文件夹」按钮', (tester) async {
    final env = _createService();
    final session = _completedSession(env.service, direction: WanTransferDirection.receive);
    await _pushProgressPage(tester, container: env.container, sessionId: session.id);

    final button = find.widgetWithText(OutlinedButton, '打开下载文件夹');
    expect(button, findsOneWidget);
    expect(find.descendant(of: button, matching: find.byIcon(Icons.folder_open)), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 无 settingsProvider override 时点击也不能抛错，应走默认目录并在失败时给出可见提示。
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    Future<Object?> failOpen(String method) async {
      throw PlatformException(code: 'OPEN_URI_FAILED', message: 'No app available');
    }

    messenger.setMockMethodCallHandler(const MethodChannel('org.localsend.localsend_app/localsend'), (call) => failOpen(call.method));
    messenger.setMockMethodCallHandler(const MethodChannel('open_file'), (call) => failOpen(call.method));
    addTearDown(() {
      messenger.setMockMethodCallHandler(const MethodChannel('org.localsend.localsend_app/localsend'), null);
      messenger.setMockMethodCallHandler(const MethodChannel('open_file'), null);
    });

    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.takeException(), isNull);
    // 打开目录的原生通道失败时，必须弹出可见提示（SnackBar），不能静默吞错。
    final hasFeedback = find.byType(SnackBar).evaluate().isNotEmpty || find.byType(AlertDialog).evaluate().isNotEmpty;
    expect(hasFeedback, isTrue, reason: '打开失败必须给出可见提示，不能静默吞错');
    expect(find.byType(WanProgressPage), findsOneWidget);
    expect(find.text('完成'), findsOneWidget);
  });

  testWidgets('发送 completed 不显示「打开下载文件夹」按钮', (tester) async {
    final env = _createService();
    final session = _completedSession(env.service, direction: WanTransferDirection.send);
    await _pushProgressPage(tester, container: env.container, sessionId: session.id);

    expect(find.widgetWithText(OutlinedButton, '打开下载文件夹'), findsNothing);
    expect(find.byIcon(Icons.folder_open), findsNothing);
    expect(find.text('完成'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('非 completed 的接收页不显示「打开下载文件夹」按钮', (tester) async {
    final env = _createService();
    final session = env.service.createSession(
      direction: WanTransferDirection.receive,
      peerAlias: '对端',
      channelName: '测试频道',
      routeLabel: 'P2P 直连',
      files: const [WanTransferFileState(id: 'a', name: 'a.txt', size: 1000)],
      phase: WanTransferPhase.transferring,
    );
    await _pushProgressPage(tester, container: env.container, sessionId: session.id);

    expect(find.widgetWithText(OutlinedButton, '打开下载文件夹'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
