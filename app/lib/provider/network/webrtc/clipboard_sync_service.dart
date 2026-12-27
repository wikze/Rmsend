import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:refena_flutter/refena_flutter.dart';

final clipboardSyncProvider = Provider<ClipboardSyncService>((ref) {
  return ClipboardSyncService(ref);
});

/// Syncs local clipboard updates ONLY to connected personal channels
/// (`ChannelConfig.isPersonal == true`).
///
/// By design, continuous 1.2s polling is OFF by default so no idle timer runs.
/// When [syncClipboardOnResumeProvider] is enabled on mobile (e.g. Xiaomi/HyperOS),
/// bringing Rmsend to the foreground triggers a single one-shot clipboard check.
///
/// Anti-loop protection: callers MUST invoke [markLocalClipboardKnown] before
/// writing any received text into the local clipboard so it is never echoed back.
class ClipboardSyncService with WidgetsBindingObserver {
  final Ref _ref;
  String? _lastSeenClipboard;
  Timer? _timer;
  Timer? _resumeTimer;
  bool _started = false;
  bool _inForeground = true;
  bool _polling = false;
  bool _pendingColdStartSync = true;

  ClipboardSyncService(this._ref);

  /// Whether the optional continuous polling timer is currently running.
  bool get isPollingActive => _timer != null;

  bool get _isMobile => defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS;

  void start() {
    if (_started) {
      return;
    }
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    syncPollingTimer();
    if (_isMobile && _ref.read(syncClipboardOnResumeProvider) && _hasConnectedPersonalChannel()) {
      _pendingColdStartSync = false;
      _scheduleResumeSync();
    }
  }

  void dispose() {
    if (!_started) {
      return;
    }
    _started = false;
    _timer?.cancel();
    _timer = null;
    _resumeTimer?.cancel();
    _resumeTimer = null;
    WidgetsBinding.instance.removeObserver(this);
  }

  /// Starts or stops the continuous 1.2s polling timer based on the current setting.
  /// When disabled, no periodic timer exists at all.
  void syncPollingTimer() {
    if (!_started) {
      return;
    }
    final enabled = _ref.read(channelMessagesProvider).autoClipboardSyncEnabled;
    if (enabled && _timer == null) {
      _timer = Timer.periodic(const Duration(milliseconds: 1200), (_) {
        unawaited(_pollOnce(seedOnlyOnFirst: true));
      });
    } else if (!enabled && _timer != null) {
      _timer?.cancel();
      _timer = null;
    }
  }

  /// Called when a personal signaling channel finishes its initial handshake.
  /// On mobile, runs the one-shot foreground clipboard sync if the app was just opened.
  void onPersonalChannelConnected() {
    if (!_started || !_isMobile || !_inForeground || !_pendingColdStartSync) {
      return;
    }
    if (!_ref.read(syncClipboardOnResumeProvider)) {
      return;
    }
    _pendingColdStartSync = false;
    _scheduleResumeSync();
  }

  /// Records [text] as already known locally so the watcher will not re-broadcast it.
  void markLocalClipboardKnown(String text) {
    _lastSeenClipboard = text;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _inForeground = state == AppLifecycleState.resumed;
    if (state == AppLifecycleState.resumed && _ref.read(syncClipboardOnResumeProvider)) {
      if (_hasConnectedPersonalChannel()) {
        _pendingColdStartSync = false;
        _scheduleResumeSync();
      } else {
        // Channel may still be reconnecting; wait for onPersonalChannelConnected().
        _pendingColdStartSync = true;
      }
    }
  }

  bool _hasConnectedPersonalChannel() {
    final connections = _ref.read(signalingProvider).connections;
    if (connections.isEmpty) {
      return false;
    }
    return _ref.read(channelsProvider).any((c) => c.enabled && c.isPersonal && connections.containsKey(c.id));
  }

  void _scheduleResumeSync() {
    _resumeTimer?.cancel();
    // Wait briefly so Android 10+ / Xiaomi HyperOS grants window focus before reading clipboard.
    _resumeTimer = Timer(const Duration(milliseconds: 350), () {
      _resumeTimer = null;
      if (!_started || !_inForeground) {
        return;
      }
      if (!_ref.read(syncClipboardOnResumeProvider)) {
        return;
      }
      unawaited(_pollOnce(seedOnlyOnFirst: false));
    });
  }

  Future<void> _pollOnce({required bool seedOnlyOnFirst}) async {
    if (_polling) {
      return;
    }
    _polling = true;
    try {
      if (_isMobile && !_inForeground) {
        return;
      }
      if (!_hasConnectedPersonalChannel()) {
        return;
      }

      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text;
      if (text == null || text.isEmpty || text == _lastSeenClipboard) {
        return;
      }
      if (utf8.encode(text).length > maxChannelTextUtf8Bytes) {
        return;
      }

      // Continuous polling seeds the initial snapshot so enabling it doesn't surprise-broadcast old clipboard data.
      // Explicit open/resume sync on mobile pushes immediately when the user opens the app after copying text.
      if (seedOnlyOnFirst && _lastSeenClipboard == null) {
        _lastSeenClipboard = text;
        return;
      }

      _lastSeenClipboard = text;
      await pushClipboardToPersonalChannels(ref: _ref, text: text);
    } catch (_) {
      // Ignore transient platform clipboard access denials.
    } finally {
      _polling = false;
    }
  }
}
