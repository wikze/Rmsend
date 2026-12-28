import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/widget/rmsend_ui.dart';

void main() {
  Widget buildHarness() {
    return MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () {
              unawaited(
                showRmsendResponsiveForm<void>(
                  context: context,
                  builder: (_) => RmsendResponsiveFormDialog(
                    title: '添加公网频道',
                    mobileActions: [
                      OutlinedButton(onPressed: () {}, child: const Text('保存并分享')),
                      FilledButton(onPressed: () {}, child: const Text('保存')),
                    ],
                    desktopActions: [
                      TextButton(onPressed: () {}, child: const Text('取消')),
                      OutlinedButton(onPressed: () {}, child: const Text('保存并分享')),
                      FilledButton(onPressed: () {}, child: const Text('保存')),
                    ],
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        RmsendSectionCard(
                          padding: const EdgeInsets.all(14),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              const RmsendSegmentedSwitch<String>(
                                expand: true,
                                items: [
                                  RmsendSegmentItem(value: 'ws', label: '自建服务器', icon: Icons.dns_outlined),
                                  RmsendSegmentItem(value: 'mqtt', label: '免服务器', icon: Icons.public_outlined),
                                ],
                                selected: 'ws',
                                onChanged: _noop,
                              ),
                              const SizedBox(height: 12),
                              TextField(decoration: rmsendFieldDecoration(context, '信令服务器 URL')),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
  }

  testWidgets('renders fullscreen Scaffold dialog without overflow on mobile (390x844)', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(buildHarness());
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.byType(Dialog), findsOneWidget);
    expect(find.byType(AppBar), findsOneWidget);
    expect(find.text('保存并分享'), findsOneWidget);
    expect(find.text('保存'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('renders constrained centered dialog without overflow on desktop (1024x768)', (tester) async {
    tester.view.physicalSize = const Size(1024, 768);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(buildHarness());
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.byType(Dialog), findsOneWidget);
    expect(find.byType(AppBar), findsNothing);
    expect(find.text('取消'), findsOneWidget);
    expect(find.text('保存并分享'), findsOneWidget);
    expect(find.text('保存'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

void _noop(String _) {}
