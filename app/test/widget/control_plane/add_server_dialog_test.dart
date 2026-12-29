import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/persistence/server_profile.dart';
import 'package:localsend_app/pages/control_plane/server_control_pages.dart';
import 'package:localsend_app/provider/control_plane/control_plane_service.dart';

void main() {
  Future<void> setLargeViewport(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 1920);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  Future<AddServerOutcome> Function(String raw, {String? claimCode}) noopSubmit(AddServerOutcome outcome) {
    return (String raw, {String? claimCode}) async => outcome;
  }

  Widget buildDialogHost({
    String? initialValue,
    required Future<AddServerOutcome> Function(String raw, {String? claimCode}) onSubmit,
    void Function(AddServerOutcome? result)? onResult,
  }) {
    return MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () async {
                final result = await showDialog<AddServerOutcome>(
                  context: context,
                  barrierDismissible: false,
                  builder: (_) => AddServerDialog(initialValue: initialValue, onSubmit: onSubmit),
                );
                onResult?.call(result);
              },
              child: const Text('打开对话框'),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> openDialog(WidgetTester tester) async {
    await tester.tap(find.text('打开对话框'));
    await tester.pumpAndSettle();
  }

  Future<void> tapSubmit(WidgetTester tester) async {
    final submitButton = find.text('连接 / 认领');
    await tester.ensureVisible(submitButton);
    await tester.pumpAndSettle();
    await tester.tap(submitButton);
    await tester.pumpAndSettle();
  }

  group('AddServerDialog', () {
    testWidgets('initial empty input shows no preview; fullwidth / angle brackets normalize into probe hint', (tester) async {
      await setLargeViewport(tester);
      final outcome = AddServerOutcome(kind: AddServerOutcomeKind.failed, message: 'unused');
      await tester.pumpWidget(buildDialogHost(onSubmit: noopSubmit(outcome)));
      await openDialog(tester);

      expect(find.textContaining('将探测：'), findsNothing);

      final input = find.byKey(const Key('add_server_input'));
      await tester.enterText(input, '<203.0.113.42>');
      await tester.pump();
      expect(find.text('将探测：https://203.0.113.42:3443 → https://203.0.113.42'), findsOneWidget);

      await tester.enterText(input, '203．0．113．42');
      await tester.pump();
      expect(find.text('将探测：https://203.0.113.42:3443 → https://203.0.113.42'), findsOneWidget);

      await tester.enterText(input, '');
      await tester.pump();
      expect(find.textContaining('将探测：'), findsNothing);
    });

    testWidgets('bare IP preview hint and plaintext ws:// failure shows error box', (tester) async {
      await setLargeViewport(tester);
      String? submittedRaw;
      final dialogResult = ValueNotifier<AddServerOutcome?>(null);
      addTearDown(dialogResult.dispose);

      await tester.pumpWidget(
        buildDialogHost(
          onSubmit: (raw, {claimCode}) async {
            submittedRaw = raw;
            return const AddServerOutcome(
              kind: AddServerOutcomeKind.failed,
              message: '仅支持加密连接（https / wss）。明文 ws:// 或 http:// 不被接受。',
            );
          },
          onResult: (r) => dialogResult.value = r,
        ),
      );
      await openDialog(tester);

      await tester.enterText(find.byKey(const Key('add_server_input')), '203.0.113.42');
      await tester.pump();
      expect(find.text('将探测：https://203.0.113.42:3443 → https://203.0.113.42'), findsOneWidget);

      await tester.enterText(find.byKey(const Key('add_server_input')), 'ws://1.2.3.4');
      await tester.pump();
      expect(find.textContaining('将探测：'), findsNothing);

      await tapSubmit(tester);

      expect(submittedRaw, 'ws://1.2.3.4');
      expect(find.byKey(const Key('add_server_error_box')), findsOneWidget);
      expect(find.textContaining('仅支持加密连接'), findsOneWidget);
      expect(find.text('等待所有者批准'), findsNothing);
      expect(dialogResult.value, isNull);
      expect(find.byType(AlertDialog), findsOneWidget);
    });

    testWidgets('domain resolution failure keeps dialog open with error message', (tester) async {
      await setLargeViewport(tester);
      await tester.pumpWidget(
        buildDialogHost(
          onSubmit: (raw, {claimCode}) async => const AddServerOutcome(
            kind: AddServerOutcomeKind.failed,
            message: '域名解析失败：无法解析 nonexistent.invalid',
          ),
        ),
      );
      await openDialog(tester);

      await tester.enterText(find.byKey(const Key('add_server_input')), 'nonexistent.invalid');
      await tester.pump();
      await tapSubmit(tester);

      expect(find.byKey(const Key('add_server_error_box')), findsOneWidget);
      expect(find.text('域名解析失败：无法解析 nonexistent.invalid'), findsOneWidget);
      expect(find.text('连接服务器'), findsOneWidget);
      expect(find.byType(AlertDialog), findsOneWidget);
    });

    testWidgets('pendingApproval switches to approval view and background button pops outcome', (tester) async {
      await setLargeViewport(tester);
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final pending = PendingApprovalInfo(
        requestId: 'r1',
        verificationCode: '483921',
        expiresAtEpochSec: nowSec + 600,
        publicKeyPem: 'fake',
        serverId: 'srv',
        entryUrl: 'https://x',
        wsUrl: 'wss://x/ws',
      );
      AddServerOutcome? popped;

      await tester.pumpWidget(
        buildDialogHost(
          onSubmit: noopSubmit(
            AddServerOutcome(kind: AddServerOutcomeKind.pendingApproval, pendingApproval: pending, message: '已提交申请，等待所有者批准'),
          ),
          onResult: (r) => popped = r,
        ),
      );
      await openDialog(tester);

      await tester.enterText(find.byKey(const Key('add_server_input')), 'https://x');
      await tapSubmit(tester);

      expect(find.text('等待所有者批准'), findsOneWidget);
      expect(find.text('483 921'), findsOneWidget);
      expect(find.text('公钥指纹：${pending.publicKeyFingerprint}'), findsOneWidget);
      expect(find.text('后台等待批准'), findsOneWidget);

      final bgButton = find.text('后台等待批准');
      await tester.ensureVisible(bgButton);
      await tester.pumpAndSettle();
      await tester.tap(bgButton);
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsNothing);
      expect(popped, isNotNull);
      expect(popped!.kind, AddServerOutcomeKind.pendingApproval);
      expect(popped!.pendingApproval?.requestId, 'r1');
      expect(popped!.pendingApproval?.verificationCode, '483921');
    });

    testWidgets('successful claim pops dialog automatically with outcome', (tester) async {
      await setLargeViewport(tester);
      const profile = ServerProfile(id: 'p1', name: '测试', serverUrl: 'wss://x/rmsend/v1/ws');
      const outcome = AddServerOutcome(kind: AddServerOutcomeKind.claimedOwner, profile: profile, message: '认领成功');
      AddServerOutcome? popped;

      await tester.pumpWidget(
        buildDialogHost(
          onSubmit: (raw, {claimCode}) async => outcome,
          onResult: (r) => popped = r,
        ),
      );
      await openDialog(tester);

      await tester.enterText(find.byKey(const Key('add_server_input')), 'x');
      await tapSubmit(tester);

      expect(find.byType(AlertDialog), findsNothing);
      expect(popped, same(outcome));
      expect(popped?.kind, AddServerOutcomeKind.claimedOwner);
      expect(popped?.profile?.id, 'p1');
    });
  });
}
