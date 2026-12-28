import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/provider/trusted_lan_clipboard_provider.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart';
import 'package:logging/logging.dart';
import 'package:refena_flutter/refena_flutter.dart';

final _logger = Logger('ClipboardSync');

final clipboardSyncProvider = Provider<ClipboardSyncService>((ref) {
  return ClipboardSyncService(ref);
});

/// Syncs local clipboard updates to:
/// 1. Connected personal channels (`ChannelConfig.isPersonal == true`).
/// 2. Explicitly trusted LAN devices (`trustedLanClipboardProvider`, HTTPS mTLS only).
///
/// By design, continuous 1.2s polling is OFF by default so no idle timer runs.
/// When [syncClipboardOnResumeProvider] is enabled on mobile (e.g. Xiaomi/HyperOS),
/// bringing Rmsend to the foreground triggers a single one-shot clipboard check.
///
/// Anti-loop protection: callers MUST invoke [markLocalClipboardKnown] before
/// writing any received text into the local clipboard so it is never echoed back.
///
/// Unified deduplication: incoming clipboard messages from both LAN and personal
/// channels share [_seenClipboardIds] so dual-reachable peers never double-apply
/// or double-notify.
class ClipboardSyncService with WidgetsBindingObserver {
  final Ref _ref;
  final Set<String> _seenClipboardIds = {};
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
    if (_isMobile && _ref.read(syncClipboardOnResumeProvider) && _hasSyncTargets()) {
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

  /// Records [text] as already known locally so neither Dart polling nor the
  /// Android Shizuku background monitor re-broadcasts it.
  void markLocalClipboardKnown(String text) {
    _lastSeenClipboard = text;
    if (defaultTargetPlatform == TargetPlatform.android) {
      unawaited(markNativeClipboardKnownAndroid(text));
    }
  }

  /// Handles an incoming clipboard payload from either a personal channel or a
  /// verified trusted LAN peer. Returns `true` if applied/notified, or `false`
  /// if ignored as a duplicate [messageId].
  Future<bool> handleIncomingClipboard({
    required String messageId,
    required String senderAlias,
    required String text,
    bool isOffline = false,
    String? sourceTag,
  }) async {
    if (_seenClipboardIds.contains(messageId)) {
      return false;
    }
    while (_seenClipboardIds.length >= 200) {
      _seenClipboardIds.remove(_seenClipboardIds.first);
    }
    _seenClipboardIds.add(messageId);

    final msgState = _ref.read(channelMessagesProvider);
    if (!isOffline && msgState.autoCopyIncomingClipboard) {
      markLocalClipboardKnown(text);
      try {
        await Clipboard.setData(ClipboardData(text: text));
      } catch (e) {
        _logger.warning('Failed to auto-apply incoming clipboard', e);
      }
    }

    final title = sourceTag != null ? '剪贴板已同步 ($sourceTag) · $senderAlias' : '剪贴板已同步 · $senderAlias';
    await showMessageNotificationAndroid(
      title: title,
      body: text,
      copyText: text,
      notificationId: messageId.hashCode & 0x7fffffff,
    );
    return true;
  }

  /// Pushes clipboard text captured by Android's translucent quick-push activity
  /// (Quick Settings Tile or persistent notification) to all available targets.
  Future<ClipboardPushResult> quickPushFromNative(String text) async {
    if (text.trim().isEmpty) {
      return const ClipboardPushResult(lanCount: 0, channelCount: 0, errorMessage: '本机剪贴板为空');
    }
    if (utf8.encode(text).length > maxChannelTextUtf8Bytes) {
      return const ClipboardPushResult(
        lanCount: 0,
        channelCount: 0,
        errorMessage: '剪贴板超过 ${maxChannelTextUtf8Bytes ~/ 1024}KB 上限',
      );
    }
    markLocalClipboardKnown(text);
    return pushClipboardToTargets(ref: _ref, text: text);
  }

  /// Handles clipboard text captured silently in the background via Shizuku.
  Future<void> pushFromBackgroundMonitor(String text) async {
    if (text.trim().isEmpty || text == _lastSeenClipboard) {
      return;
    }
    if (utf8.encode(text).length > maxChannelTextUtf8Bytes) {
      return;
    }
    if (!_hasSyncTargets()) {
      return;
    }
    _lastSeenClipboard = text;
    await pushClipboardToTargets(ref: _ref, text: text);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _inForeground = state == AppLifecycleState.resumed;
    if (state == AppLifecycleState.resumed && _ref.read(syncClipboardOnResumeProvider)) {
      if (_hasSyncTargets()) {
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

  bool _hasSyncTargets() {
    return _hasConnectedPersonalChannel() || _ref.read(trustedLanClipboardProvider).isNotEmpty;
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
      if (!_hasSyncTargets()) {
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
      await pushClipboardToTargets(ref: _ref, text: text);
    } catch (_) {
      // Ignore transient platform clipboard access denials.
    } finally {
      _polling = false;
    }
  }
}
