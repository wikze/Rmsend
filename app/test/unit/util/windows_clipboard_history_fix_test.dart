import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/util/native/windows_clipboard_history_fix.dart';

void main() {
  const junk = 0x1600000000;
  const ctrl = 0x200000100;
  const v = 0x76;

  KeyData kd(KeyEventType type, int logical, {bool synthesized = false, int physical = junk}) {
    return KeyData(
      timeStamp: Duration.zero,
      type: type,
      physical: physical,
      logical: logical,
      character: null,
      synthesized: synthesized,
    );
  }

  test('rewrites the malformed Win+V sequence into a clean Ctrl+V', () {
    final fix = WindowsClipboardHistoryFix.forTesting();
    final sequence = [
      kd(KeyEventType.down, ctrl),
      kd(KeyEventType.up, ctrl, synthesized: true),
      kd(KeyEventType.down, v),
      kd(KeyEventType.up, v),
      kd(KeyEventType.down, ctrl, synthesized: true),
      kd(KeyEventType.up, ctrl, synthesized: true),
    ];
    final out = sequence.map(fix.rewrite).toList();
    expect(out[0]!.type, KeyEventType.down);
    expect(out[0]!.logical, ctrl);
    expect(out[0]!.physical, 0x700e0);
    expect(out[1], isNull);
    expect(out[2]!.type, KeyEventType.down);
    expect(out[2]!.logical, v);
    expect(out[2]!.physical, 0x70019);
    expect(out[3]!.type, KeyEventType.up);
    expect(out[3]!.logical, v);
    expect(out[4], isNull);
    expect(out[5]!.type, KeyEventType.up);
    expect(out[5]!.logical, ctrl);
    expect(out[5]!.physical, 0x700e0);
  });

  test('passes normal key events and all-zero probes through untouched', () {
    final fix = WindowsClipboardHistoryFix.forTesting();
    final normal = kd(KeyEventType.down, v, physical: 0x70019);
    expect(identical(fix.rewrite(normal), normal), isTrue);
    final probe = kd(KeyEventType.down, 0, physical: 0);
    expect(identical(fix.rewrite(probe), probe), isTrue);
  });

  test('a normal key in the middle of the sequence resets the state machine', () {
    final fix = WindowsClipboardHistoryFix.forTesting();
    final first = fix.rewrite(kd(KeyEventType.down, ctrl));
    expect(first!.physical, 0x700e0);
    final normal = kd(KeyEventType.down, v, physical: 0x70019);
    expect(identical(fix.rewrite(normal), normal), isTrue);
    // After the reset the malformed sequence is recognised from the start again.
    final out = [
      kd(KeyEventType.down, ctrl),
      kd(KeyEventType.up, ctrl, synthesized: true),
      kd(KeyEventType.down, v),
    ].map(fix.rewrite).toList();
    expect(out[1], isNull);
    expect(out[2]!.physical, 0x70019);
  });
}
