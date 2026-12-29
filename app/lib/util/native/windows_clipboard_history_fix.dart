import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Workaround for https://github.com/flutter/flutter/issues/143997.
///
/// On Windows 11, selecting an entry in the Win+V clipboard history does not
/// produce a normal Ctrl+V key sequence. The engine emits a malformed six
/// event sequence on the KeyData channel (Ctrl down, Ctrl up, V down, V up,
/// Ctrl down, Ctrl up) where every event carries the same bogus physical key
/// (`0x1600000000`). The framework therefore never sees a valid "V down while
/// Ctrl is pressed" and the text field stays unchanged.
///
/// [install] wraps [PlatformDispatcher.onKeyData] and rewrites that sequence
/// into a clean Ctrl+V sequence. Everything else is passed through untouched.
class WindowsClipboardHistoryFix {
  WindowsClipboardHistoryFix._();

  /// Creates a fresh instance for tests.
  @visibleForTesting
  WindowsClipboardHistoryFix.forTesting();

  static final WindowsClipboardHistoryFix instance = WindowsClipboardHistoryFix._();

  static const int _junkPhysical = 0x1600000000;
  static const int _cleanPhysicalCtrl = 0x700e0;
  static const int _cleanPhysicalV = 0x70019;
  static const int _logicalCtrl = 0x200000100;
  static const int _logicalV = 0x76;
  static const int _maxInstallRetries = 5;

  int _step = 0;
  int _installAttempts = 0;
  bool _installed = false;

  /// Installs the workaround once. No-op on non-Windows platforms.
  void install() {
    if (!Platform.isWindows || _installed) return;
    _install();
  }

  void _install() {
    final original = PlatformDispatcher.instance.onKeyData;
    if (original == null) {
      _installAttempts++;
      if (_installAttempts >= _maxInstallRetries) return;
      WidgetsBinding.instance.addPostFrameCallback((_) => _install());
      return;
    }
    _installed = true;
    PlatformDispatcher.instance.onKeyData = (data) {
      final rewritten = rewrite(data);
      if (rewritten == null) return true;
      return original(rewritten);
    };
  }

  KeyData _copyWith(KeyData data, {required KeyEventType type, required int physical, required int logical}) {
    return KeyData(
      timeStamp: data.timeStamp,
      type: type,
      physical: physical,
      logical: logical,
      character: null,
      synthesized: false,
      deviceType: data.deviceType,
    );
  }

  /// Returns the event to forward, or null if it is part of the malformed
  /// Win+V sequence and should be dropped.
  @visibleForTesting
  KeyData? rewrite(KeyData data) {
    // All-zero KeyData events are transit-mode probes from the engine; they
    // must reach the framework untouched (otherwise keyboard input breaks).
    if (data.physical == 0 && data.logical == 0) return data;

    if (data.physical != _junkPhysical) {
      _step = 0;
      return data;
    }

    final down = data.type == KeyEventType.down;
    final up = data.type == KeyEventType.up;
    final isCtrl = data.logical == _logicalCtrl;
    final isV = data.logical == _logicalV;

    if (_step == 0) {
      if (isCtrl && down && !data.synthesized) {
        _step = 1;
        return _copyWith(data, type: KeyEventType.down, physical: _cleanPhysicalCtrl, logical: _logicalCtrl);
      }
    } else if (_step == 1) {
      if (isCtrl && up && data.synthesized) {
        _step = 2;
        return null;
      }
    } else if (_step == 2) {
      if (isV && down) {
        _step = 3;
        return _copyWith(data, type: KeyEventType.down, physical: _cleanPhysicalV, logical: _logicalV);
      }
    } else if (_step == 3) {
      if (isV && up) {
        _step = 4;
        return _copyWith(data, type: KeyEventType.up, physical: _cleanPhysicalV, logical: _logicalV);
      }
    } else if (_step == 4) {
      if (isCtrl && down && data.synthesized) {
        _step = 5;
        return null;
      }
    } else if (_step == 5) {
      if (isCtrl && up && data.synthesized) {
        _step = 0;
        return _copyWith(data, type: KeyEventType.up, physical: _cleanPhysicalCtrl, logical: _logicalCtrl);
      }
    }
    _step = 0;
    return data;
  }
}
