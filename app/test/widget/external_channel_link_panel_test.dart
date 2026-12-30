import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/persistence/server_profile.dart';
import 'package:localsend_app/provider/control_plane/external_channel_link.dart';
import 'package:localsend_app/widget/external_channel_link_panel.dart';

const _serverUrl = 'wss://sync.example.com/rmsend/v1/ws';

const _channel = ChannelConfig(
  id: 'local-1',
  name: 'Family',
  serverUrl: _serverUrl,
  channelId: 'room-a',
  password: 'pw',
  serverToken: '',
  serverManaged: true,
);

const _owner = ServerProfile(
  id: 'owner-1',
  name: 'My Server',
  serverUrl: _serverUrl,
  serverId: 'srv-1',
  deviceId: 'dev-1',
  role: 'owner',
  entryUrl: 'https://sync.example.com',
);

const _pending = ServerProfile(
  id: 'pending-1',
  name: 'My Server',
  serverUrl: _serverUrl,
  serverId: 'srv-1',
  role: 'pending',
  entryUrl: 'https://sync.example.com',
);

Future<void> _pumpPanel(
  WidgetTester tester,
  ExternalChannelLink? link, {
  String? pendingCode,
  String? errorText,
  bool busy = false,
  Future<void> Function()? onRequestOwner,
  Future<void> Function()? onSaveLegacy,
  Future<String?> Function(String token)? onSubmitLegacyToken,
  Future<void> Function()? onRetry,
  VoidCallback? onViewProgress,
  Future<void> Function()? onRetrySync,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: Scaffold(
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: ExternalChannelLinkPanel(
            channel: _channel,
            link: link,
            pendingCode: pendingCode,
            errorText: errorText,
            busy: busy,
            onRequestOwner: onRequestOwner,
            onSaveLegacy: onSaveLegacy,
            onSubmitLegacyToken: onSubmitLegacyToken,
            onRetry: onRetry,
            onViewProgress: onViewProgress,
            onRetrySync: onRetrySync,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

ExternalChannelLink _linkFor(ExternalChannelLinkKind kind) {
  return switch (kind) {
    ExternalChannelLinkKind.linkedOwner => const ExternalChannelLink(kind: ExternalChannelLinkKind.linkedOwner, profile: _owner),
    ExternalChannelLinkKind.pendingApproval => const ExternalChannelLink(kind: ExternalChannelLinkKind.pendingApproval, profile: _pending),
    ExternalChannelLinkKind.legacyNeedsToken => const ExternalChannelLink(
      kind: ExternalChannelLinkKind.legacyNeedsToken,
      message: '服务器已启用访问令牌保护，请填写访问令牌（403）',
      tokenRejected: true,
    ),
    ExternalChannelLinkKind.guestTicket => const ExternalChannelLink(
      kind: ExternalChannelLinkKind.guestTicket,
      message: '链接中的访客票据只能用于单频道访客邀请',
    ),
    ExternalChannelLinkKind.probeFailed => const ExternalChannelLink(
      kind: ExternalChannelLinkKind.probeFailed,
      message: '无法连接服务器端口：请确认服务正在运行且安全组/防火墙已放行该端口',
    ),
    _ => ExternalChannelLink(kind: kind),
  };
}

void main() {
  group('loading state', () {
    testWidgets('shows progress hint while the link is unresolved', (tester) async {
      await _pumpPanel(tester, null);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.textContaining('正在判断服务器类型'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
    });
  });

  group('linkedOwner', () {
    testWidgets('shows auto-sync copy, no unsaved banner and no token field', (tester) async {
      var opened = 0;
      await _pumpPanel(tester, _linkFor(ExternalChannelLinkKind.linkedOwner), onViewProgress: () => opened++);
      expect(find.textContaining('已关联服务器：My Server'), findsOneWidget);
      expect(find.textContaining('未保存到我的服务器'), findsNothing);
      expect(find.byType(TextField), findsNothing);
      expect(find.textContaining('安全密码'), findsNothing);
      await tester.tap(find.text('查看服务器详情'));
      await tester.pump();
      expect(opened, 1);
    });

    testWidgets('shows retry sync on error and calls the retry callback', (tester) async {
      var retried = 0;
      await _pumpPanel(
        tester,
        _linkFor(ExternalChannelLinkKind.linkedOwner),
        errorText: '网络错误，同步失败',
        onRetrySync: () async => retried++,
      );
      expect(find.text('网络错误，同步失败'), findsOneWidget);
      expect(find.text('重试同步'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      await tester.tap(find.byKey(const Key('external_link_retry_sync_button')));
      await tester.pumpAndSettle();
      expect(retried, 1);
      expect(find.textContaining('SERVER_ACCESS_TOKEN'), findsNothing);
    });
  });

  group('controlPlaneCanApply', () {
    testWidgets('offers 申请成为所有者设备 and never asks for a server token', (tester) async {
      var requested = 0;
      await _pumpPanel(
        tester,
        _linkFor(ExternalChannelLinkKind.controlPlaneCanApply),
        onRequestOwner: () async => requested++,
      );
      expect(find.text('申请成为所有者设备'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(find.textContaining('SERVER_ACCESS_TOKEN'), findsNothing);
      expect(find.textContaining('安全密码'), findsNothing);
      expect(find.textContaining('输入'), findsNothing);
      await tester.tap(find.byKey(const Key('external_link_request_owner_button')));
      await tester.pumpAndSettle();
      expect(requested, 1);
    });

    testWidgets('busy disables the apply button', (tester) async {
      var requested = 0;
      await _pumpPanel(
        tester,
        _linkFor(ExternalChannelLinkKind.controlPlaneCanApply),
        busy: true,
        onRequestOwner: () async => requested++,
      );
      await tester.tap(find.byKey(const Key('external_link_request_owner_button')));
      await tester.pump();
      expect(requested, 0);
    });
  });

  group('pendingApproval', () {
    testWidgets('shows the 6-digit verification code and the progress button', (tester) async {
      var opened = 0;
      await _pumpPanel(
        tester,
        _linkFor(ExternalChannelLinkKind.pendingApproval),
        pendingCode: '123456',
        onViewProgress: () => opened++,
      );
      expect(find.textContaining('等待已有所有者设备批准'), findsOneWidget);
      final codeText = tester.widget<Text>(find.byKey(const Key('verification_code_text')));
      expect(codeText.data!.replaceAll(' ', ''), '123456');
      await tester.tap(find.byKey(const Key('external_link_view_progress_button')));
      await tester.pump();
      expect(opened, 1);
    });
  });

  group('legacyCanSave', () {
    testWidgets('offers one-click 保存为我的服务器 without a token field', (tester) async {
      var saved = 0;
      await _pumpPanel(
        tester,
        _linkFor(ExternalChannelLinkKind.legacyCanSave),
        onSaveLegacy: () async => saved++,
      );
      expect(find.text('保存为我的服务器'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(find.textContaining('安全密码'), findsNothing);
      await tester.tap(find.byKey(const Key('external_link_save_legacy_button')));
      await tester.pumpAndSettle();
      expect(saved, 1);
    });
  });

  group('legacyNeedsToken', () {
    testWidgets('shows the SERVER_ACCESS_TOKEN label and helper but never 安全密码', (tester) async {
      final captured = <String>[];
      String? result;
      await _pumpPanel(
        tester,
        _linkFor(ExternalChannelLinkKind.legacyNeedsToken),
        onSubmitLegacyToken: (token) async {
          captured.add(token);
          return result;
        },
      );
      expect(find.byType(TextField), findsOneWidget);
      expect(find.textContaining('SERVER_ACCESS_TOKEN'), findsOneWidget);
      expect(find.textContaining('由服务器部署者在 .env 中设置'), findsOneWidget);
      expect(find.textContaining('安全密码'), findsNothing);
      expect(find.textContaining('可以留空'), findsOneWidget);

      // An empty submission is allowed (server may not require a token).
      await tester.tap(find.byKey(const Key('external_link_token_submit_button')));
      await tester.pumpAndSettle();
      expect(captured, ['']);

      await tester.enterText(find.byKey(const Key('external_link_token_field')), 'new-token');
      result = '访问令牌无效';
      await tester.tap(find.byKey(const Key('external_link_token_submit_button')));
      await tester.pumpAndSettle();
      expect(captured, ['', 'new-token']);
      expect(find.text('访问令牌无效'), findsOneWidget);

      result = null;
      await tester.tap(find.byKey(const Key('external_link_token_submit_button')));
      await tester.pumpAndSettle();
      expect(captured.last, 'new-token');
    });

    testWidgets('tokenRejected shows the stale-link explanation', (tester) async {
      await _pumpPanel(tester, _linkFor(ExternalChannelLinkKind.legacyNeedsToken));
      expect(find.textContaining('链接中的访问令牌已失效，请向所有者确认，或输入新的服务器访问令牌。'), findsOneWidget);
      expect(find.textContaining('安全密码'), findsNothing);
    });
  });

  group('guestTicket', () {
    testWidgets('has no inline token field; secondary legacy entry is collapsed behind a dialog', (tester) async {
      final captured = <String>[];
      await _pumpPanel(
        tester,
        _linkFor(ExternalChannelLinkKind.guestTicket),
        onSubmitLegacyToken: (token) async {
          captured.add(token);
          return null;
        },
      );
      expect(find.textContaining('单频道访客邀请'), findsWidgets);
      expect(find.byType(TextField), findsNothing);
      expect(find.textContaining('SERVER_ACCESS_TOKEN'), findsNothing);
      expect(find.textContaining('安全密码'), findsNothing);

      await tester.tap(find.text('旧版服务器选项'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing, reason: 'expanding must not put a token field inline');
      await tester.tap(find.byKey(const Key('external_link_legacy_token_entry')));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'legacy-token');
      await tester.tap(find.text('验证'));
      await tester.pumpAndSettle();
      expect(captured, ['legacy-token']);
    });
  });

  group('probeFailed', () {
    testWidgets('shows retry and reason but no apply button or inline token field', (tester) async {
      var retried = 0;
      await _pumpPanel(
        tester,
        _linkFor(ExternalChannelLinkKind.probeFailed),
        onRetry: () async => retried++,
      );
      expect(find.text('无法判断服务器类型'), findsOneWidget);
      expect(find.textContaining('无法连接服务器端口'), findsOneWidget);
      expect(find.text('申请成为所有者设备'), findsNothing);
      expect(find.byType(TextField), findsNothing);
      expect(find.text('重试'), findsOneWidget);
      await tester.tap(find.byKey(const Key('external_link_retry_button')));
      await tester.pumpAndSettle();
      expect(retried, 1);
      expect(find.text('手动填写服务器访问令牌（旧版）'), findsOneWidget);
    });
  });

  group('responsive layout', () {
    for (final size in const [Size(390, 844), Size(1024, 768)]) {
      testWidgets('renders every state without overflow at ${size.width.toInt()}x${size.height.toInt()}', (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        for (final kind in ExternalChannelLinkKind.values) {
          await _pumpPanel(
            tester,
            _linkFor(kind),
            pendingCode: kind == ExternalChannelLinkKind.pendingApproval ? '123456' : null,
          );
          expect(tester.takeException(), isNull, reason: 'overflow at $kind for $size');
        }
        await _pumpPanel(tester, null);
        expect(tester.takeException(), isNull, reason: 'loading overflow for $size');
      });
    }
  });
}
