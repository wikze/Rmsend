import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/pages/control_plane/server_control_pages.dart';
import 'package:localsend_app/provider/control_plane/control_plane_service.dart';

void main() {
  final publicKeyB64 = base64.encode(List<int>.generate(32, (i) => i + 1));
  final request = <String, dynamic>{
    'requestId': 'req1',
    'code': '654321',
    'name': 'Windows PC',
    'platform': 'windows',
    'publicKey': publicKeyB64,
  };

  Future<void> setLargeViewport(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 1920);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  Widget buildHost({
    required Future<String?> Function(Map<String, dynamic> request, String code) onApprove,
    required Future<String?> Function(Map<String, dynamic> request) onReject,
    void Function(bool? result)? onResult,
  }) {
    return MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () async {
                final result = await ApproveDeviceDialog.show(
                  context,
                  request: request,
                  onApprove: onApprove,
                  onReject: onReject,
                );
                onResult?.call(result);
              },
              child: const Text('打开审批'),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> openDialog(WidgetTester tester) async {
    await tester.tap(find.text('打开审批'));
    await tester.pumpAndSettle();
  }

  Future<void> tapApprove(WidgetTester tester) async {
    final btn = find.byKey(const Key('approve_owner_button'));
    await tester.ensureVisible(btn);
    await tester.pumpAndSettle();
    await tester.tap(btn);
    await tester.pumpAndSettle();
  }

  testWidgets('shows device name, platform, fingerprint, formatted 6-digit code and security warning', (tester) async {
    await setLargeViewport(tester);
    await tester.pumpWidget(
      buildHost(onApprove: (_, _) async => null, onReject: (_) async => null),
    );
    await openDialog(tester);

    final expectedFingerprint = PendingApprovalInfo(
      requestId: '',
      verificationCode: '',
      expiresAtEpochSec: 0,
      publicKeyPem: publicKeyB64,
      serverId: '',
      entryUrl: '',
      wsUrl: '',
    ).publicKeyFingerprint;

    expect(find.text('设备：Windows PC (windows)'), findsOneWidget);
    expect(find.text('654 321'), findsOneWidget);
    expect(find.byKey(const Key('verification_code_text')), findsOneWidget);
    expect(find.text('公钥指纹：$expectedFingerprint'), findsOneWidget);
    expect(find.textContaining('安全提示：批准后对方将成为'), findsOneWidget);
    expect(find.text('设为所有者设备'), findsOneWidget);
    expect(find.text('拒绝'), findsOneWidget);
  });

  testWidgets('wrong code length shows validation error and does not call onApprove', (tester) async {
    await setLargeViewport(tester);
    var approveCalls = 0;
    await tester.pumpWidget(
      buildHost(
        onApprove: (_, _) async {
          approveCalls++;
          return null;
        },
        onReject: (_) async => null,
      ),
    );
    await openDialog(tester);

    await tester.enterText(find.byKey(const Key('approve_code_input')), '12');
    await tapApprove(tester);

    expect(find.text('请输入完整的 6 位验证码'), findsOneWidget);
    expect(approveCalls, 0);
    expect(find.byType(AlertDialog), findsOneWidget);
  });

  testWidgets('correct code calls onApprove; non-null error keeps dialog, null error pops true', (tester) async {
    await setLargeViewport(tester);
    final calls = <String>[];
    var approveShouldFail = true;
    bool? popped;

    await tester.pumpWidget(
      buildHost(
        onApprove: (req, code) async {
          calls.add('${req['requestId']}:$code');
          return approveShouldFail ? '验证码不正确' : null;
        },
        onReject: (_) async => null,
        onResult: (r) => popped = r,
      ),
    );
    await openDialog(tester);

    // Dialog pre-fills controller with request code; overwrite to ensure typed input is used.
    await tester.enterText(find.byKey(const Key('approve_code_input')), '654 321');
    await tapApprove(tester);

    expect(calls, ['req1:654321']);
    expect(find.text('验证码不正确'), findsOneWidget);
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(popped, isNull);

    approveShouldFail = false;
    await tester.enterText(find.byKey(const Key('approve_code_input')), '654321');
    await tapApprove(tester);

    expect(calls, ['req1:654321', 'req1:654321']);
    expect(find.byType(AlertDialog), findsNothing);
    expect(popped, isTrue);
  });

  testWidgets('reject calls onReject and pops false', (tester) async {
    await setLargeViewport(tester);
    var rejectCalls = 0;
    bool? popped;

    await tester.pumpWidget(
      buildHost(
        onApprove: (_, _) async => null,
        onReject: (req) async {
          rejectCalls++;
          expect(req['requestId'], 'req1');
          return null;
        },
        onResult: (r) => popped = r,
      ),
    );
    await openDialog(tester);

    final rejectBtn = find.text('拒绝');
    await tester.ensureVisible(rejectBtn);
    await tester.pumpAndSettle();
    await tester.tap(rejectBtn);
    await tester.pumpAndSettle();

    expect(rejectCalls, 1);
    expect(find.byType(AlertDialog), findsNothing);
    expect(popped, isFalse);
  });
}
