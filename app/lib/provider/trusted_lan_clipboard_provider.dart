import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:localsend_app/model/persistence/trusted_lan_clipboard_device.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart' as android_channel;
import 'package:refena_flutter/refena_flutter.dart';

/// Persisted list of LAN devices explicitly trusted for channel-free clipboard sync.
///
/// Only verified mTLS certificate fingerprints are trusted; plain HTTP peers are
/// always rejected by both sender and receiver.
final trustedLanClipboardProvider = NotifierProvider<TrustedLanClipboardNotifier, List<TrustedLanClipboardDevice>>((ref) {
  return TrustedLanClipboardNotifier(ref.read(persistenceProvider));
});

class TrustedLanClipboardNotifier extends Notifier<List<TrustedLanClipboardDevice>> {
  final PersistenceService _persistence;

  TrustedLanClipboardNotifier(this._persistence);

  @override
  List<TrustedLanClipboardDevice> init() => _persistence.getTrustedLanClipboardDevices();

  bool isTrusted(String fingerprint) {
    final normalized = fingerprint.toUpperCase();
    return state.any((d) => d.fingerprint == normalized);
  }

  Future<void> trustDevice({
    required String fingerprint,
    required String alias,
    String? ip,
    int? port,
  }) async {
    final normalized = fingerprint.toUpperCase();
    final entry = TrustedLanClipboardDevice(
      fingerprint: normalized,
      alias: alias.trim().isEmpty ? normalized.substring(0, normalized.length < 8 ? normalized.length : 8) : alias.trim(),
      lastIp: (ip != null && ip.trim().isNotEmpty) ? ip.trim() : null,
      lastPort: (port != null && port > 0) ? port : null,
    );
    final next = [
      for (final existing in state)
        if (existing.fingerprint != normalized) existing,
      entry,
    ];
    state = next;
    await _persistence.setTrustedLanClipboardDevices(next);
  }

  Future<void> untrustDevice(String fingerprint) async {
    final normalized = fingerprint.toUpperCase();
    final next = state.where((d) => d.fingerprint != normalized).toList();
    if (next.length == state.length) {
      return;
    }
    state = next;
    await _persistence.setTrustedLanClipboardDevices(next);
  }

  /// Updates cached alias/ip/port for an already-trusted device without adding untrusted ones.
  void updateDeviceInfo({
    required String fingerprint,
    String? alias,
    String? ip,
    int? port,
  }) {
    final normalized = fingerprint.toUpperCase();
    final index = state.indexWhere((d) => d.fingerprint == normalized);
    if (index == -1) {
      return;
    }
    final current = state[index];
    final nextAlias = (alias != null && alias.trim().isNotEmpty) ? alias.trim() : current.alias;
    final nextIp = (ip != null && ip.trim().isNotEmpty) ? ip.trim() : current.lastIp;
    final nextPort = (port != null && port > 0) ? port : current.lastPort;
    if (nextAlias == current.alias && nextIp == current.lastIp && nextPort == current.lastPort) {
      return;
    }
    final next = [...state];
    next[index] = current.copyWith(alias: nextAlias, lastIp: nextIp, lastPort: nextPort);
    state = next;
    unawaited(_persistence.setTrustedLanClipboardDevices(next));
  }
}

/// Optional persistent silent notification on Android offering one-tap clipboard push.
final clipboardQuickPushNotificationProvider = NotifierProvider<ClipboardQuickPushNotificationNotifier, bool>((ref) {
  return ClipboardQuickPushNotificationNotifier(ref.read(persistenceProvider));
});

class ClipboardQuickPushNotificationNotifier extends Notifier<bool> {
  final PersistenceService _persistence;

  ClipboardQuickPushNotificationNotifier(this._persistence);

  @override
  bool init() => _persistence.isClipboardQuickPushNotificationEnabled();

  /// Updates the preference and syncs the Android persistent notification.
  /// Returns `true` if the resulting state matches [enabled], or `false` if notification permission was denied.
  Future<bool> setEnabled(bool enabled) async {
    if (enabled && defaultTargetPlatform == TargetPlatform.android) {
      final granted = await android_channel.requestNotificationPermissionAndroid();
      if (!granted) {
        return false;
      }
      final shown = await android_channel.setQuickPushNotificationAndroid(true);
      if (!shown) {
        return false;
      }
    } else if (!enabled && defaultTargetPlatform == TargetPlatform.android) {
      await android_channel.setQuickPushNotificationAndroid(false);
    }
    await _persistence.setClipboardQuickPushNotificationEnabled(enabled);
    state = enabled;
    return true;
  }
}

/// Optional Shizuku-backed true background clipboard monitoring on Android.
final shizukuBackgroundClipboardProvider = NotifierProvider<ShizukuBackgroundClipboardNotifier, bool>((ref) {
  return ShizukuBackgroundClipboardNotifier(ref.read(persistenceProvider));
});

class ShizukuBackgroundClipboardNotifier extends Notifier<bool> {
  final PersistenceService _persistence;

  ShizukuBackgroundClipboardNotifier(this._persistence);

  @override
  bool init() => _persistence.isShizukuBackgroundClipboardEnabled();

  Future<bool> setEnabled(bool enabled) async {
    if (defaultTargetPlatform == TargetPlatform.android) {
      if (enabled) {
        var status = await android_channel.getShizukuStatusAndroid();
        if (status == android_channel.ShizukuStatus.permissionDenied) {
          final granted = await android_channel.requestShizukuPermissionAndroid();
          status = granted ? android_channel.ShizukuStatus.ready : status;
        }
        if (status != android_channel.ShizukuStatus.ready) {
          return false;
        }
        final started = await android_channel.setShizukuClipboardMonitorAndroid(true);
        if (!started) {
          return false;
        }
      } else {
        await android_channel.setShizukuClipboardMonitorAndroid(false);
      }
    }
    await _persistence.setShizukuBackgroundClipboardEnabled(enabled);
    state = enabled;
    return true;
  }

  Future<void> syncNativeMonitorOnStartup() async {
    if (defaultTargetPlatform != TargetPlatform.android || !state) {
      return;
    }
    final status = await android_channel.getShizukuStatusAndroid();
    if (status == android_channel.ShizukuStatus.ready) {
      await android_channel.setShizukuClipboardMonitorAndroid(true);
    }
  }
}
