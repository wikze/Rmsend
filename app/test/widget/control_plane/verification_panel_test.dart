import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/pages/control_plane/server_control_pages.dart';

void main() {
  group('formatSixDigitCode', () {
    test('formats 6 digits into two groups of three', () {
      expect(formatSixDigitCode('483921'), '483 921');
      expect(formatSixDigitCode('000000'), '000 000');
    });

    test('returns non-6-digit input unchanged', () {
      expect(formatSixDigitCode(''), '');
      expect(formatSixDigitCode('12345'), '12345');
      expect(formatSixDigitCode('1234567'), '1234567');
      expect(formatSixDigitCode('abc12345'), 'abc12345');
      expect(formatSixDigitCode('123 456'), '123 456');
    });
  });

  group('VerificationCodePanel', () {
    testWidgets('renders formatted code and label', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: VerificationCodePanel(code: '483921', label: '本机申请验证码'),
          ),
        ),
      );

      expect(find.byKey(const Key('verification_code_text')), findsOneWidget);
      expect(find.text('483 921'), findsOneWidget);
      expect(find.text('本机申请验证码'), findsOneWidget);

      final textWidget = tester.widget<Text>(find.byKey(const Key('verification_code_text')));
      expect(textWidget.style?.fontWeight, FontWeight.w800);
    });

    testWidgets('renders without optional label', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: VerificationCodePanel(code: '123456'),
          ),
        ),
      );

      expect(find.text('123 456'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
