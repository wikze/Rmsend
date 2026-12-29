import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/config/theme.dart';
import 'package:localsend_app/model/persistence/color_mode.dart';

void main() {
  group('global SnackBar theme', () {
    final cases = <String, (ColorMode, Color, Brightness)>{
      'light': (ColorMode.localsend, Colors.teal, Brightness.light),
      'dark': (ColorMode.localsend, Colors.teal, Brightness.dark),
      'oled': (ColorMode.oled, Colors.teal, Brightness.dark),
      'custom light': (ColorMode.custom, Colors.deepOrange, Brightness.light),
      'custom dark': (ColorMode.custom, Colors.deepOrange, Brightness.dark),
      'yaru light': (ColorMode.yaru, Colors.teal, Brightness.light),
      'yaru dark': (ColorMode.yaru, Colors.teal, Brightness.dark),
    };

    cases.forEach((name, config) {
      test('$name uses surfaceContainerHigh instead of inverseSurface', () {
        final (mode, color, brightness) = config;
        final theme = getTheme(mode, color, brightness, null, isTv: false);
        final cs = theme.colorScheme;
        final snack = theme.snackBarTheme;

        expect(snack.behavior, SnackBarBehavior.floating, reason: name);
        expect(snack.backgroundColor, cs.surfaceContainerHigh, reason: name);
        expect(snack.backgroundColor, isNot(cs.inverseSurface), reason: name);
        expect(snack.contentTextStyle?.color, cs.onSurface, reason: name);
        expect(snack.actionTextColor, cs.primary, reason: name);
        expect(snack.elevation, 3, reason: name);
        final shape = snack.shape as RoundedRectangleBorder?;
        expect(shape?.borderRadius, BorderRadius.circular(16), reason: name);
        expect(snack.insetPadding, const EdgeInsets.fromLTRB(16, 0, 16, 16), reason: name);
      });
    });

    test('light theme snackbar is light, not a black bar', () {
      final theme = getTheme(ColorMode.localsend, Colors.teal, Brightness.light, null, isTv: false);
      final background = theme.snackBarTheme.backgroundColor!;
      expect(background, isNot(equals(Colors.black)));
      expect(ThemeData.estimateBrightnessForColor(background), Brightness.light);
    });
  });
}
