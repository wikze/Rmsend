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

/// Watches the local clipboard for changes and pushes updates ONLY to connected
/// personal channels (`ChannelConfig.isPersonal == true`).
///
/// Anti-loop protection: callers MUST invoke [markLocalClipboardKnown] before
/// writing any received text into the local clipboard so it is never echoed back.
class ClipboardSyncService with WidgetsBindingObserver {
  final Ref _ref;
  String? _lastSeenClipboard;
  Timer? _timer;
  bool _started = false;
  bool _inForeground = true;
  bool _polling = false;

  ClipboardSyncService(this._ref);

  void start() {
    if (_started) {
      return;
    }
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    _timer = Timer.periodic(const Duration(milliseconds: 1200), (_) {
      unawaited(_pollOnce());
    });
  }

  void dispose() {
    if (!_started) {
      return;
    }
    _started = false;
    _timer?.cancel();
    _timer = null;
    WidgetsBinding.instance.removeObserver(this);
  }

  /// Records [text] as already known locally so the watcher will not re-broadcast it.
  void markLocalClipboardKnown(String text) {
    _lastSeenClipboard = text;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _inForeground = state == AppLifecycleState.resumed;
  }

  Future<void> _pollOnce() async {
    if (_polling) {
      return;
    }
    _polling = true;
    try {
      final msgState = _ref.read(channelMessagesProvider);
      if (!msgState.autoClipboardSyncEnabled) {
        return;
      }

      // Android 10+ and iOS restrict background clipboard reads.
      final isMobile = defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS;
      if (isMobile && !_inForeground) {
        return;
      }

      final connections = _ref.read(signalingProvider).connections;
      if (connections.isEmpty) {
        return;
      }
      final hasConnectedPersonal = _ref.read(channelsProvider).any((c) => c.enabled && c.isPersonal && connections.containsKey(c.id));
      if (!hasConnectedPersonal) {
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

      // Seed the initial snapshot on first read so launching the app doesn't surprise-broadcast old clipboard data.
      if (_lastSeenClipboard == null) {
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
