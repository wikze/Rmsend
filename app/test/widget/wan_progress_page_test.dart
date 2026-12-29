import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/config/theme.dart';
import 'package:localsend_app/model/persistence/color_mode.dart';
import 'package:localsend_app/model/state/wan_transfer_state.dart';
import 'package:localsend_app/pages/wan_progress_page.dart';
import 'package:localsend_app/provider/network/wan_transfer_provider.dart';
import 'package:localsend_app/widget/wan_transfer_pill.dart';
import 'package:refena_flutter/refena_flutter.dart';

const _sendAlias = '小明的电脑';
const _sendChannel = '家庭频道';
const _routeP2p = 'P2P 直连';

const _receiveAlias = '小美的手机';
const _receiveChannel = '办公室频道';
const _routeTurn = 'TURN 中继';

const _launcherLabel = '打开 WAN 进度页';

List<WanTransferFileState> _sendFiles() => const [
  WanTransferFileState(id: 'clip', name: 'clip.mp4', size: 4000000),
  WanTransferFileState(id: 'report', name: 'report.pdf', size: 1000000),
];

List<WanTransferFileState> _receiveFiles() => const [
  WanTransferFileState(id: 'report', name: 'report.pdf', size: 1000000),
  WanTransferFileState(id: 'photo', name: 'photo.jpg', size: 3000000),
];

({RefenaContainer container, WanTransferService service}) _createService() {
  final container = RefenaContainer();
  addTearDown(container.disposeContainer);
  final service = container.read(wanTransferProvider);
  return (container: container, service: service);
}

/// Creates an already-transferring session. [transferredBytes] is reported with
/// `force: true` so no throttle timer is left behind in widget tests.
WanTransferSession _startSession(
  WanTransferService service, {
  required WanTransferDirection direction,
  required List<WanTransferFileState> files,
  String? peerAlias,
  String? channelName,
  String? routeLabel,
  int transferredBytes = 0,
  String? currentFileId,
}) {
  final isSend = direction == WanTransferDirection.send;
  final session = service.createSession(
    direction: direction,
    peerAlias: peerAlias ?? (isSend ? _sendAlias : _receiveAlias),
    channelName: channelName ?? (isSend ? _sendChannel : _receiveChannel),
    routeLabel: routeLabel ?? (isSend ? _routeP2p : _routeTurn),
    files: files,
    phase: WanTransferPhase.transferring,
  );
  if (transferredBytes > 0) {
    session.reportProgress(transferredBytes, currentFileId: currentFileId, force: true);
  }
  return session;
}

Future<void> _pumpApp(
  WidgetTester tester, {
  required RefenaContainer container,
  required Widget home,
  Size? surfaceSize,
  double textScale = 1.0,
}) async {
  if (surfaceSize != null) {
    tester.view.physicalSize = surfaceSize;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }
  final theme = getTheme(ColorMode.localsend, Colors.teal, Brightness.light, null, isTv: false);
  await tester.pumpWidget(
    RefenaScope.withContainer(
      container: container,
      ownsContainer: false,
      child: MaterialApp(
        theme: theme,
        builder: (context, child) {
          Widget content = child!;
          if (textScale != 1.0) {
            content = MediaQuery(
              data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
              child: content,
            );
          }
          return WanTransferPillHost(child: content);
        },
        home: home,
      ),
    ),
  );
  await tester.pump();
}

/// Pumps a launcher page and pushes [WanProgressPage] on top of it so that the
/// progress page can be popped by its own buttons.
Future<void> _pushProgressPage(
  WidgetTester tester, {
  required RefenaContainer container,
  required String sessionId,
  bool? autoFinish,
  Size? surfaceSize,
  double textScale = 1.0,
}) async {
  await _pumpApp(
    tester,
    container: container,
    surfaceSize: surfaceSize,
    textScale: textScale,
    home: Builder(
      builder: (context) {
        return Scaffold(
          body: Center(
            child: FilledButton(
              onPressed: () {
                unawaited(
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => WanProgressPage(sessionId: sessionId, autoFinish: autoFinish),
                    ),
                  ),
                );
              },
              child: const Text(_launcherLabel),
            ),
          ),
        );
      },
    ),
  );
  await tester.tap(find.text(_launcherLabel));
  await tester.pump();
}

Finder _mainBar() => find.byWidgetPredicate((w) => w is LinearProgressIndicator && w.minHeight == 8);

Finder _fileBars() => find.byWidgetPredicate((w) => w is LinearProgressIndicator && w.minHeight == 4);

LinearProgressIndicator _mainBarWidget(WidgetTester tester) => tester.widget<LinearProgressIndicator>(_mainBar());

ColorScheme _scheme(WidgetTester tester) => Theme.of(tester.element(find.byType(WanProgressPage))).colorScheme;

Finder _statusContainer(Color color) {
  return find.byWidgetPredicate((w) {
    if (w is! Container) {
      return false;
    }
    final decoration = w.decoration;
    return decoration is BoxDecoration && decoration.color == color;
  });
}

void main() {
  group('准备 / 握手阶段', () {
    testWidgets('preparing：发送方向显示不确定进度条与取消/后台运行按钮', (tester) async {
      final env = _createService();
      final session = env.service.createSession(
        direction: WanTransferDirection.send,
        peerAlias: _sendAlias,
        channelName: _sendChannel,
        routeLabel: _routeP2p,
        files: _sendFiles(),
      );
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pump(const Duration(milliseconds: 400));

      final scheme = _scheme(tester);
      expect(find.byType(WanProgressPage), findsOneWidget);
      expect(find.text('正在发送文件'), findsOneWidget);
      expect(find.text('正在准备文件…'), findsOneWidget);
      expect(find.text('发送给 $_sendAlias'), findsOneWidget);
      expect(find.text('频道：$_sendChannel'), findsOneWidget);
      expect(find.text(_routeP2p), findsOneWidget);

      final bar = _mainBarWidget(tester);
      expect(bar.value, isNull, reason: 'preparing 阶段主进度条应为 indeterminate');
      expect(bar.color, scheme.primary);
      expect(bar.backgroundColor, scheme.surfaceContainerHighest);
      expect(_fileBars(), findsNothing);

      final cancelButton = find.widgetWithText(OutlinedButton, '取消发送');
      final backgroundButton = find.widgetWithText(FilledButton, '后台运行');
      expect(cancelButton, findsOneWidget);
      expect(backgroundButton, findsOneWidget);
      expect(tester.widget<OutlinedButton>(cancelButton).onPressed, isNotNull);
      expect(tester.widget<FilledButton>(backgroundButton).onPressed, isNotNull);
      expect(find.text('关闭'), findsNothing);
      expect(find.text('完成'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('preparing：接收方向显示接收标题、取消接收与后台运行', (tester) async {
      final env = _createService();
      final session = env.service.createSession(
        direction: WanTransferDirection.receive,
        peerAlias: _receiveAlias,
        channelName: _receiveChannel,
        routeLabel: _routeTurn,
        files: _receiveFiles(),
      );
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('正在接收文件'), findsOneWidget);
      expect(find.text('正在准备文件…'), findsOneWidget);
      expect(find.text('来自 $_receiveAlias'), findsOneWidget);
      expect(find.text('频道：$_receiveChannel'), findsOneWidget);
      expect(find.text(_routeTurn), findsOneWidget);
      expect(_mainBarWidget(tester).value, isNull);
      expect(find.widgetWithText(OutlinedButton, '取消接收'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '后台运行'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '取消发送'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('waitingAccept 与 connecting：更新状态文案并保持不确定进度条', (tester) async {
      final env = _createService();
      final session = env.service.createSession(
        direction: WanTransferDirection.send,
        peerAlias: _sendAlias,
        channelName: _sendChannel,
        routeLabel: _routeP2p,
        files: _sendFiles(),
      );
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pump(const Duration(milliseconds: 400));

      session.setPhase(WanTransferPhase.waitingAccept);
      await tester.pump();
      expect(find.text('正在等待对方确认接收…'), findsOneWidget);
      expect(find.text('正在发送文件'), findsOneWidget);
      expect(_mainBarWidget(tester).value, isNull);
      expect(_fileBars(), findsNothing);
      expect(find.widgetWithText(OutlinedButton, '取消发送'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '后台运行'), findsOneWidget);

      session.setPhase(WanTransferPhase.connecting);
      await tester.pump();
      expect(find.text('正在建立 P2P 连接…'), findsOneWidget);
      expect(find.text('正在等待对方确认接收…'), findsNothing);
      expect(_mainBarWidget(tester).value, isNull);
      expect(_mainBarWidget(tester).color, _scheme(tester).primary);
      expect(_fileBars(), findsNothing);
      expect(find.widgetWithText(OutlinedButton, '取消发送'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '后台运行'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('verifying：发送方向显示确认文案且主进度为 100%', (tester) async {
      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.send,
        files: _sendFiles(),
        transferredBytes: 2000000,
        currentFileId: 'clip',
      );
      session.setPhase(WanTransferPhase.verifying);
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pumpAndSettle();

      final scheme = _scheme(tester);
      expect(find.text('正在发送文件'), findsOneWidget);
      expect(find.text('正在确认对方接收完成…'), findsOneWidget);
      final bar = _mainBarWidget(tester);
      expect(bar.value, 1.0);
      expect(bar.color, scheme.primary);
      expect(find.widgetWithText(OutlinedButton, '取消发送'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '后台运行'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('verifying：接收方向显示确认接收文案且主进度为 100%', (tester) async {
      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.receive,
        files: _receiveFiles(),
        transferredBytes: 1000000,
        currentFileId: 'report',
      );
      session.setPhase(WanTransferPhase.verifying);
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pumpAndSettle();

      expect(find.text('正在接收文件'), findsOneWidget);
      expect(find.text('正在确认接收完成…'), findsOneWidget);
      expect(_mainBarWidget(tester).value, 1.0);
      expect(_mainBarWidget(tester).color, _scheme(tester).primary);
      expect(tester.takeException(), isNull);
    });
  });

  group('传输中阶段', () {
    testWidgets('transferring：发送方向显示文案、路由、频道、确定进度条与主题色', (tester) async {
      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.send,
        files: _sendFiles(),
        transferredBytes: 2000000,
        currentFileId: 'clip',
      );
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pumpAndSettle();

      final scheme = _scheme(tester);
      expect(find.text('正在发送文件'), findsOneWidget);
      expect(find.text('正在发送：clip.mp4'), findsOneWidget);
      expect(find.text('发送给 $_sendAlias'), findsOneWidget);
      expect(find.text('频道：$_sendChannel'), findsOneWidget);
      expect(find.text(_routeP2p), findsOneWidget);

      final chipFinder = find.ancestor(of: find.text(_routeP2p), matching: find.byType(Container));
      expect(chipFinder, findsOneWidget);
      final chipDecoration = tester.widget<Container>(chipFinder).decoration! as BoxDecoration;
      expect(chipDecoration.color, scheme.secondaryContainer);
      expect(chipDecoration.borderRadius, BorderRadius.circular(8));

      // 主进度条：2,000,000 / 5,000,000 = 0.4
      final mainBar = _mainBarWidget(tester);
      expect(mainBar.value, closeTo(0.4, 1e-9));
      expect(mainBar.color, scheme.primary);
      expect(mainBar.backgroundColor, scheme.surfaceContainerHighest);

      // 当前文件进度条：clip.mp4 已传 2,000,000 / 4,000,000 = 0.5
      final fileBarFinder = _fileBars();
      expect(fileBarFinder, findsOneWidget);
      final fileBar = tester.widget<LinearProgressIndicator>(fileBarFinder);
      expect(fileBar.value, closeTo(0.5, 1e-9));
      expect(fileBar.color, scheme.primary);
      expect(fileBar.backgroundColor, scheme.surfaceContainerHighest);

      // 文件卡片
      expect(find.text('clip.mp4'), findsOneWidget);
      expect(find.text('report.pdf'), findsOneWidget);
      expect(find.text('4.0 MB'), findsOneWidget);
      expect(find.text('1.0 MB'), findsOneWidget);
      expect(find.text('50%'), findsOneWidget);
      expect(find.text('等待中'), findsOneWidget);
      expect(find.text('2.0 MB / 5.0 MB'), findsOneWidget);

      expect(find.widgetWithText(OutlinedButton, '取消发送'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '后台运行'), findsOneWidget);
      expect(find.text('完成'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('transferring：接收方向显示接收文案、路由、频道、确定进度条与主题色', (tester) async {
      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.receive,
        files: _receiveFiles(),
        transferredBytes: 500000,
        currentFileId: 'report',
      );
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pumpAndSettle();

      final scheme = _scheme(tester);
      expect(find.text('正在接收文件'), findsOneWidget);
      expect(find.text('正在接收：report.pdf'), findsOneWidget);
      expect(find.text('来自 $_receiveAlias'), findsOneWidget);
      expect(find.text('频道：$_receiveChannel'), findsOneWidget);
      expect(find.text(_routeTurn), findsOneWidget);

      final chipFinder = find.ancestor(of: find.text(_routeTurn), matching: find.byType(Container));
      expect(chipFinder, findsOneWidget);
      final chipDecoration = tester.widget<Container>(chipFinder).decoration! as BoxDecoration;
      expect(chipDecoration.color, scheme.secondaryContainer);

      // 主进度条：500,000 / 4,000,000 = 0.125
      final mainBar = _mainBarWidget(tester);
      expect(mainBar.value, closeTo(0.125, 1e-9));
      expect(mainBar.color, scheme.primary);

      // 当前文件进度条：report.pdf 已传 500,000 / 1,000,000 = 0.5
      final fileBarFinder = _fileBars();
      expect(fileBarFinder, findsOneWidget);
      final fileBar = tester.widget<LinearProgressIndicator>(fileBarFinder);
      expect(fileBar.value, closeTo(0.5, 1e-9));
      expect(fileBar.color, scheme.primary);

      expect(find.text('report.pdf'), findsOneWidget);
      expect(find.text('photo.jpg'), findsOneWidget);
      expect(find.text('50%'), findsOneWidget);
      expect(find.text('等待中'), findsOneWidget);
      expect(find.text('500.0 KB / 4.0 MB'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '取消接收'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '后台运行'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '取消发送'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('终态', () {
    testWidgets('completed：发送完成显示 primaryContainer 状态区、check 图标、1.0 主进度与完成按钮', (tester) async {
      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.send,
        files: _sendFiles(),
        transferredBytes: 5000000,
        currentFileId: 'report',
      );
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pumpAndSettle();

      session.complete();
      await tester.pumpAndSettle();

      final scheme = _scheme(tester);
      expect(find.text('发送完成'), findsNWidgets(2)); // AppBar 标题 + 状态区文案

      final statusArea = _statusContainer(scheme.primaryContainer);
      expect(statusArea, findsOneWidget);
      expect(find.descendant(of: statusArea, matching: find.text('发送完成')), findsOneWidget);

      final statusIconFinder = find.byWidgetPredicate((w) => w is Icon && w.icon == Icons.check_circle_outline && w.size == 24);
      expect(statusIconFinder, findsOneWidget);
      expect(tester.widget<Icon>(statusIconFinder).color, scheme.onPrimaryContainer);

      final bar = _mainBarWidget(tester);
      expect(bar.value, 1.0);
      expect(bar.color, scheme.primary);
      expect(_fileBars(), findsNothing);
      expect(find.text('5.0 MB / 5.0 MB'), findsOneWidget);
      expect(find.text('已完成'), findsNWidgets(2));

      final doneButton = find.widgetWithText(FilledButton, '完成');
      expect(doneButton, findsOneWidget);
      expect(tester.widget<FilledButton>(doneButton).onPressed, isNotNull);
      expect(find.descendant(of: doneButton, matching: find.byIcon(Icons.check)), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '关闭'), findsNothing);
      expect(find.text('取消发送'), findsNothing);
      expect(find.text('后台运行'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('completed：接收方向显示文件接收完成、primaryContainer 状态区与完成按钮', (tester) async {
      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.receive,
        files: _receiveFiles(),
        transferredBytes: 4000000,
        currentFileId: 'photo',
      );
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pumpAndSettle();

      session.complete();
      await tester.pumpAndSettle();

      final scheme = _scheme(tester);
      expect(find.text('文件接收完成'), findsNWidgets(2));
      final statusArea = _statusContainer(scheme.primaryContainer);
      expect(statusArea, findsOneWidget);
      expect(find.descendant(of: statusArea, matching: find.text('文件接收完成')), findsOneWidget);
      expect(find.byWidgetPredicate((w) => w is Icon && w.icon == Icons.check_circle_outline && w.size == 24), findsOneWidget);
      expect(_mainBarWidget(tester).value, 1.0);
      expect(_mainBarWidget(tester).color, scheme.primary);
      expect(find.text('4.0 MB / 4.0 MB'), findsOneWidget);
      expect(find.text('已完成'), findsNWidgets(2));
      expect(find.widgetWithText(FilledButton, '完成'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('failed：发送失败显示 errorContainer 状态区、error 色进度条与 error 图标及关闭按钮', (tester) async {
      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.send,
        files: _sendFiles(),
        transferredBytes: 2000000,
        currentFileId: 'clip',
      );
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pumpAndSettle();

      session.fail('网络连接中断');
      await tester.pumpAndSettle();

      final scheme = _scheme(tester);
      expect(find.text('发送失败'), findsOneWidget); // AppBar 标题
      expect(find.text('发送失败：网络连接中断'), findsOneWidget);

      final statusArea = _statusContainer(scheme.errorContainer);
      expect(statusArea, findsOneWidget);
      expect(find.descendant(of: statusArea, matching: find.text('发送失败：网络连接中断')), findsOneWidget);

      // 状态区的 error 图标使用 onErrorContainer
      final statusIconFinder = find.byWidgetPredicate((w) => w is Icon && w.icon == Icons.error_outline && w.size == 24);
      expect(statusIconFinder, findsOneWidget);
      expect(tester.widget<Icon>(statusIconFinder).color, scheme.onErrorContainer);

      // 主进度条保留 0.4 的确定进度，但颜色切换为 error
      final bar = _mainBarWidget(tester);
      expect(bar.value, closeTo(0.4, 1e-9));
      expect(bar.color, scheme.error);
      expect(bar.backgroundColor, scheme.surfaceContainerHighest);
      expect(_fileBars(), findsNothing, reason: '失败文件不再显示文件进度条');

      // 失败文件卡片上的 error 图标使用 error 色
      final fileErrorIconFinder = find.byWidgetPredicate((w) => w is Icon && w.icon == Icons.error_outline && w.size == 16);
      expect(fileErrorIconFinder, findsOneWidget);
      expect(tester.widget<Icon>(fileErrorIconFinder).color, scheme.error);
      expect(find.text('失败'), findsOneWidget);
      expect(find.text('等待中'), findsOneWidget);

      final closeButton = find.widgetWithText(FilledButton, '关闭');
      expect(closeButton, findsOneWidget);
      expect(tester.widget<FilledButton>(closeButton).onPressed, isNotNull);
      expect(find.text('完成'), findsNothing);
      expect(find.text('取消发送'), findsNothing);
      expect(find.text('后台运行'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('failed：接收方向显示文件接收失败：原因与 errorContainer 状态区', (tester) async {
      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.receive,
        files: _receiveFiles(),
        transferredBytes: 500000,
        currentFileId: 'report',
      );
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pumpAndSettle();

      session.fail('连接超时');
      await tester.pumpAndSettle();

      final scheme = _scheme(tester);
      expect(find.text('文件接收失败'), findsOneWidget);
      expect(find.text('文件接收失败：连接超时'), findsOneWidget);
      final statusArea = _statusContainer(scheme.errorContainer);
      expect(statusArea, findsOneWidget);
      expect(find.descendant(of: statusArea, matching: find.text('文件接收失败：连接超时')), findsOneWidget);
      expect(_mainBarWidget(tester).value, closeTo(0.125, 1e-9));
      expect(_mainBarWidget(tester).color, scheme.error);
      expect(find.widgetWithText(FilledButton, '关闭'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('cancelled：发送方向显示已取消发送与关闭按钮', (tester) async {
      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.send,
        files: _sendFiles(),
        transferredBytes: 2000000,
        currentFileId: 'clip',
      );
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pumpAndSettle();

      session.cancel();
      await tester.pumpAndSettle();

      final scheme = _scheme(tester);
      expect(session.value.phase, WanTransferPhase.cancelled);
      expect(find.text('已取消发送'), findsNWidgets(2)); // AppBar 标题 + 状态文案
      expect(find.widgetWithText(FilledButton, '关闭'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '取消发送'), findsNothing);
      expect(find.text('后台运行'), findsNothing);
      expect(find.text('完成'), findsNothing);
      // 取消不是失败：进度条保持 primary，而非 error
      expect(_mainBarWidget(tester).color, scheme.primary);
      expect(_statusContainer(scheme.errorContainer), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('cancelled：接收方向显示已取消接收与关闭按钮', (tester) async {
      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.receive,
        files: _receiveFiles(),
        transferredBytes: 500000,
        currentFileId: 'report',
      );
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pumpAndSettle();

      session.cancel();
      await tester.pumpAndSettle();

      expect(session.value.phase, WanTransferPhase.cancelled);
      expect(find.text('已取消接收'), findsNWidgets(2));
      expect(find.widgetWithText(FilledButton, '关闭'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '取消接收'), findsNothing);
      expect(find.text('后台运行'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('取消确认弹窗', () {
    testWidgets('发送方向：继续传输不取消；确认后进入 cancelled 且 onCancel 只触发一次', (tester) async {
      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.send,
        files: _sendFiles(),
        transferredBytes: 2000000,
        currentFileId: 'clip',
      );
      var cancelCalls = 0;
      session.onCancel = () => cancelCalls++;
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pumpAndSettle();

      // 第一次：打开弹窗并选择继续传输
      await tester.tap(find.widgetWithText(OutlinedButton, '取消发送'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('取消发送？'), findsOneWidget);
      expect(find.text('传输将立即停止，对方会收到取消通知。'), findsOneWidget);
      expect(find.widgetWithText(TextButton, '继续传输'), findsOneWidget);
      expect(find.widgetWithText(TextButton, '取消发送'), findsOneWidget);

      await tester.tap(find.widgetWithText(TextButton, '继续传输'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('取消发送？'), findsNothing);
      expect(session.value.phase, WanTransferPhase.transferring);
      expect(session.isCancelled, isFalse);
      expect(cancelCalls, 0);
      expect(find.text('正在发送：clip.mp4'), findsOneWidget);

      // 第二次：打开弹窗并确认取消
      await tester.tap(find.widgetWithText(OutlinedButton, '取消发送'));
      await tester.pumpAndSettle();
      expect(find.text('取消发送？'), findsOneWidget);
      final confirmFinder = find.widgetWithText(TextButton, '取消发送');
      expect(confirmFinder, findsOneWidget);
      await tester.tap(confirmFinder);
      await tester.pumpAndSettle();

      expect(session.value.phase, WanTransferPhase.cancelled);
      expect(session.isCancelled, isTrue);
      expect(cancelCalls, 1);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('已取消发送'), findsNWidgets(2));
      expect(find.widgetWithText(FilledButton, '关闭'), findsOneWidget);

      // 终态后再次调用 cancel 不应重复触发 onCancel
      session.cancel();
      expect(cancelCalls, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('接收方向：显示取消接收？文案，继续传输不取消，确认后进入 cancelled', (tester) async {
      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.receive,
        files: _receiveFiles(),
        transferredBytes: 500000,
        currentFileId: 'report',
      );
      var cancelCalls = 0;
      session.onCancel = () => cancelCalls++;
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(OutlinedButton, '取消接收'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('取消接收？'), findsOneWidget);
      expect(find.text('接收将立即停止，未完成的文件会被清理。'), findsOneWidget);
      expect(find.widgetWithText(TextButton, '继续传输'), findsOneWidget);
      expect(find.widgetWithText(TextButton, '取消接收'), findsOneWidget);
      expect(find.text('取消发送？'), findsNothing);

      await tester.tap(find.widgetWithText(TextButton, '继续传输'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(session.value.phase, WanTransferPhase.transferring);
      expect(cancelCalls, 0);

      await tester.tap(find.widgetWithText(OutlinedButton, '取消接收'));
      await tester.pumpAndSettle();
      expect(find.text('取消接收？'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, '取消接收'));
      await tester.pumpAndSettle();

      expect(session.value.phase, WanTransferPhase.cancelled);
      expect(session.isCancelled, isTrue);
      expect(cancelCalls, 1);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('已取消接收'), findsNWidgets(2));
      expect(find.widgetWithText(FilledButton, '关闭'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('Semantics 无障碍', () {
    testWidgets('发送方向：进度语义 label 为发送进度、value 为 50%，文件卡片语义含文件名与百分比', (tester) async {
      final semantics = tester.ensureSemantics();

      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.send,
        files: const [WanTransferFileState(id: 'clip', name: 'clip.mp4', size: 4000000)],
        transferredBytes: 2000000,
        currentFileId: 'clip',
      );
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pumpAndSettle();

      // 主进度条是独立的语义节点：label 精确为“发送进度”，value 为百分比。
      final progressFinder = find.bySemanticsLabel('发送进度');
      expect(progressFinder, findsOneWidget);
      final progressNode = tester.getSemantics(progressFinder);
      expect(progressNode.label, '发送进度');
      expect(progressNode.value, '50%');

      // 文件卡片是合并后的独立语义节点，label 同时包含文件名与百分比。
      final cardFinder = find.bySemanticsLabel('clip.mp4，4.0 MB，50%');
      expect(cardFinder, findsOneWidget);
      final cardNode = tester.getSemantics(cardFinder);
      expect(cardNode.label, contains('clip.mp4'));
      expect(cardNode.label, contains('50%'));
      expect(tester.takeException(), isNull);
      // SemanticsHandle 必须在测试体结束前释放（addTearDown 晚于框架的句柄检查）。
      semantics.dispose();
    });

    testWidgets('接收方向：进度语义 label 为接收进度、value 为 50%，文件卡片语义含文件名与百分比', (tester) async {
      final semantics = tester.ensureSemantics();

      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.receive,
        files: const [WanTransferFileState(id: 'report', name: 'report.pdf', size: 1000000)],
        transferredBytes: 500000,
        currentFileId: 'report',
      );
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pumpAndSettle();

      final progressFinder = find.bySemanticsLabel('接收进度');
      expect(progressFinder, findsOneWidget);
      final progressNode = tester.getSemantics(progressFinder);
      expect(progressNode.label, '接收进度');
      expect(progressNode.value, '50%');

      final cardFinder = find.bySemanticsLabel('report.pdf，1.0 MB，50%');
      expect(cardFinder, findsOneWidget);
      final cardNode = tester.getSemantics(cardFinder);
      expect(cardNode.label, contains('report.pdf'));
      expect(cardNode.label, contains('50%'));
      expect(tester.takeException(), isNull);
      semantics.dispose();
    });
  });

  group('窄屏 / 大字体 / 横屏布局', () {
    testWidgets('360x800 + textScaler 2.0 + 超长文件名/peerAlias：折叠与展开高级均不溢出', (tester) async {
      final env = _createService();
      final longNameA = '超长文件名_${'这是一段非常非常长的文件名片段用来测试窄屏大字体换行与省略_' * 4}最终版本_2026.tar.gz';
      final longNameB = '${'a' * 120}_${'B' * 40}.bin';
      final longAlias = '这是一台名字非常非常非常长的设备_${'AVeryLongDeviceAliasWithoutSpaces' * 3}_尾巴';
      final longChannel = '家庭共享频道_${'很长的频道名称片段' * 4}';
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.send,
        files: [
          WanTransferFileState(id: 'long-a', name: longNameA, size: 4000000),
          WanTransferFileState(id: 'long-b', name: longNameB, size: 2000000),
        ],
        peerAlias: longAlias,
        channelName: longChannel,
        routeLabel: 'TURN 中继（备用线路）',
        transferredBytes: 2000000,
        currentFileId: 'long-a',
      );
      await _pushProgressPage(
        tester,
        container: env.container,
        sessionId: session.id,
        autoFinish: false,
        surfaceSize: const Size(360, 800),
        textScale: 2.0,
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull, reason: '折叠状态不应有布局溢出');
      expect(find.text('发送给 $longAlias'), findsOneWidget);
      expect(_mainBar(), findsOneWidget);

      // 大字体下超长 alias 会把头部撑高，文件列表在 ListView 中懒加载；先滚动到文件卡片，
      // 确保超长文件名真正完成布局后再断言不溢出。
      final fileListScrollable = find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable));
      expect(fileListScrollable, findsOneWidget);
      await tester.scrollUntilVisible(find.text(longNameA), 160, scrollable: fileListScrollable);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '滚动到第一张文件卡片后不应有布局溢出');
      expect(find.text(longNameA), findsOneWidget);
      await tester.scrollUntilVisible(find.text(longNameB), 160, scrollable: fileListScrollable);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '滚动到第二张文件卡片后不应有布局溢出');
      expect(find.text(longNameB), findsOneWidget);
      expect(_fileBars(), findsOneWidget);

      final advanced = find.text('高级');
      expect(advanced, findsOneWidget);
      await tester.ensureVisible(advanced);
      await tester.pumpAndSettle();
      await tester.tap(advanced);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull, reason: '展开高级后不应有布局溢出');
      expect(find.text('高级'), findsNothing);
      expect(find.text('收起'), findsOneWidget);
      expect(find.text('路由：TURN 中继（备用线路）'), findsOneWidget);
      expect(find.text('文件：0 / 2'), findsOneWidget);
      expect(find.text('已发送：2.0 MB / 6.0 MB'), findsOneWidget);
      expect(find.textContaining('传输中'), findsWidgets);

      // 再推进几帧，确认动画/滚动后没有延迟报出的溢出异常
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
    });

    testWidgets('740x360 小横屏 + textScaler 2.0：展开高级后仍不溢出', (tester) async {
      final env = _createService();
      final longName = '横屏超长文件名_${'landscape_long_segment_' * 6}.zip';
      final longAlias = '横屏超长设备别名_${'LongLandscapeAlias' * 4}';
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.send,
        files: [
          WanTransferFileState(id: 'long-a', name: longName, size: 4000000),
          const WanTransferFileState(id: 'long-b', name: 'notes.txt', size: 2000000),
        ],
        peerAlias: longAlias,
        channelName: '横屏测试频道',
        routeLabel: _routeP2p,
        transferredBytes: 2000000,
        currentFileId: 'long-a',
      );
      await _pushProgressPage(
        tester,
        container: env.container,
        sessionId: session.id,
        autoFinish: false,
        surfaceSize: const Size(740, 360),
        textScale: 2.0,
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '折叠状态不应有布局溢出');

      final advanced = find.text('高级');
      expect(advanced, findsOneWidget);
      await tester.ensureVisible(advanced);
      await tester.pumpAndSettle();
      await tester.tap(advanced);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull, reason: '展开高级后不应有布局溢出');
      expect(find.text('收起'), findsOneWidget);
      expect(find.text('路由：$_routeP2p'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
    });
  });

  group('导航与浮动胶囊', () {
    testWidgets('后台运行：页面 pop、会话保持 transferring、胶囊显示标题/百分比/查看与主题表面', (tester) async {
      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.send,
        files: _sendFiles(),
        transferredBytes: 2000000,
        currentFileId: 'clip',
      );
      var cancelCalls = 0;
      session.onCancel = () => cancelCalls++;
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pumpAndSettle();

      expect(find.byType(WanProgressPage), findsOneWidget);
      expect(find.byType(WanTransferPill), findsNothing, reason: '进度页可见时胶囊应隐藏');

      await tester.tap(find.widgetWithText(FilledButton, '后台运行'));
      await tester.pumpAndSettle();

      expect(find.byType(WanProgressPage), findsNothing);
      expect(find.text(_launcherLabel), findsOneWidget);
      expect(session.value.phase, WanTransferPhase.transferring);
      expect(env.service.byId(session.id), same(session));
      expect(env.service.visibleSessionId, isNull);
      expect(env.service.pillSession?.id, session.id);
      expect(cancelCalls, 0);

      final pill = find.byType(WanTransferPill);
      expect(pill, findsOneWidget);
      expect(find.descendant(of: pill, matching: find.text('正在发送：clip.mp4')), findsOneWidget);
      expect(find.descendant(of: pill, matching: find.text('40%')), findsOneWidget);
      expect(find.descendant(of: pill, matching: find.text('查看')), findsOneWidget);

      final pillMaterialFinder = find.descendant(of: pill, matching: find.byWidgetPredicate((w) => w is Material && w.elevation == 3));
      expect(pillMaterialFinder, findsOneWidget);
      final material = tester.widget<Material>(pillMaterialFinder);
      final scheme = Theme.of(tester.element(pill)).colorScheme;
      expect(material.color, scheme.surfaceContainerHigh);
      expect(material.elevation, 3);
      expect(material.borderRadius, BorderRadius.circular(16));
      expect(tester.takeException(), isNull);

      // 页面关闭后进度继续更新，胶囊实时反映百分比
      session.reportProgress(3000000, currentFileId: 'clip', force: true);
      await tester.pumpAndSettle();
      expect(find.descendant(of: pill, matching: find.text('60%')), findsOneWidget);
      expect(find.descendant(of: pill, matching: find.text('40%')), findsNothing);
      expect(find.descendant(of: pill, matching: find.text('正在发送：clip.mp4')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('完成按钮：点击后 pop 页面并从 service 注销会话', (tester) async {
      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.send,
        files: _sendFiles(),
        transferredBytes: 5000000,
        currentFileId: 'report',
      );
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pumpAndSettle();
      session.complete();
      await tester.pumpAndSettle();

      expect(find.byType(WanProgressPage), findsOneWidget);
      expect(env.service.byId(session.id), same(session));
      final doneButton = find.widgetWithText(FilledButton, '完成');
      expect(doneButton, findsOneWidget);

      await tester.tap(doneButton);
      await tester.pumpAndSettle();

      expect(find.byType(WanProgressPage), findsNothing);
      expect(find.text(_launcherLabel), findsOneWidget);
      expect(env.service.byId(session.id), isNull);
      expect(env.service.visibleSessionId, isNull);
      expect(env.service.pillSession, isNull);
      expect(find.byType(WanTransferPill), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('关闭按钮：失败页点击关闭后 pop 页面并从 service 注销会话', (tester) async {
      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.send,
        files: _sendFiles(),
        transferredBytes: 2000000,
        currentFileId: 'clip',
      );
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pumpAndSettle();
      session.fail('网络连接中断');
      await tester.pumpAndSettle();

      final closeButton = find.widgetWithText(FilledButton, '关闭');
      expect(closeButton, findsOneWidget);
      await tester.tap(closeButton);
      await tester.pumpAndSettle();

      expect(find.byType(WanProgressPage), findsNothing);
      expect(find.text(_launcherLabel), findsOneWidget);
      expect(env.service.byId(session.id), isNull);
      expect(env.service.visibleSessionId, isNull);
      expect(env.service.pillSession, isNull);
      expect(find.byType(WanTransferPill), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('autoFinish 倒计时', () {
    testWidgets('autoFinish: true 时完成页显示完成 (3)，每秒递减，第三次 tick 自动 pop 并 dismiss', (tester) async {
      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.send,
        files: _sendFiles(),
        transferredBytes: 5000000,
        currentFileId: 'report',
      );
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: true);
      // 等待路由过渡与进度条动画完成，但尚未进入完成态，不启动倒计时
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(WanProgressPage), findsOneWidget);
      expect(find.text('完成'), findsNothing);

      session.complete();
      await tester.pump();
      expect(find.text('完成 (3)'), findsOneWidget);
      expect(find.text('完成'), findsNothing);
      expect(env.service.byId(session.id), same(session));

      await tester.pump(const Duration(milliseconds: 1000));
      expect(find.text('完成 (2)'), findsOneWidget);
      expect(find.text('完成 (3)'), findsNothing);
      expect(find.byType(WanProgressPage), findsOneWidget);
      expect(env.service.byId(session.id), isNotNull);

      await tester.pump(const Duration(milliseconds: 1000));
      expect(find.text('完成 (1)'), findsOneWidget);
      expect(find.text('完成 (2)'), findsNothing);
      expect(find.byType(WanProgressPage), findsOneWidget);
      expect(env.service.byId(session.id), isNotNull);

      // 第三个 1s：触发 _close() -> Navigator.pop()，再等待退出动画完成 dispose/dismiss
      await tester.pump(const Duration(milliseconds: 1000));
      await tester.pumpAndSettle();
      expect(find.byType(WanProgressPage), findsNothing);
      expect(find.text(_launcherLabel), findsOneWidget);
      expect(find.textContaining('完成'), findsNothing);
      expect(env.service.byId(session.id), isNull);
      expect(env.service.visibleSessionId, isNull);
      expect(env.service.pillSession, isNull);
      expect(find.byType(WanTransferPill), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('autoFinish: false 时完成页停留数秒且按钮始终为完成', (tester) async {
      final env = _createService();
      final session = _startSession(
        env.service,
        direction: WanTransferDirection.send,
        files: _sendFiles(),
        transferredBytes: 5000000,
        currentFileId: 'report',
      );
      await _pushProgressPage(tester, container: env.container, sessionId: session.id, autoFinish: false);
      await tester.pumpAndSettle();
      session.complete();
      await tester.pumpAndSettle();

      expect(find.text('完成'), findsOneWidget);
      expect(find.textContaining('完成 ('), findsNothing);
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(seconds: 1));
        expect(find.byType(WanProgressPage), findsOneWidget);
        expect(find.text('完成'), findsOneWidget);
        expect(find.textContaining('完成 ('), findsNothing);
        expect(env.service.byId(session.id), isNotNull);
        expect(find.byType(WanTransferPill), findsNothing);
      }
      expect(tester.takeException(), isNull);
    });
  });

  group('边界场景', () {
    testWidgets('会话不存在时显示已结束占位页', (tester) async {
      final env = _createService();
      await _pushProgressPage(tester, container: env.container, sessionId: 'missing-session', autoFinish: false);
      await tester.pumpAndSettle();

      expect(find.text('WAN 传输'), findsOneWidget);
      expect(find.text('传输会话已结束'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '关闭'), findsOneWidget);
      expect(find.byType(WanTransferPill), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
