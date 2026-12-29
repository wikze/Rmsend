import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/util/native/background_receive_service.dart';
import 'package:logging/logging.dart';
import 'package:refena_flutter/refena_flutter.dart';

final _logger = Logger('BackgroundReceive');

const backgroundReceiveNotificationTitle = 'Rmsend 后台接收';

enum BackgroundReceiveStatus {
  disabled,
  checking,
  permissionRequired,
  starting,
  running,
  degraded,
  error,
}

class BackgroundReceiveState {
  final bool enabled;
  final bool initialized;
  final bool notificationGranted;
  final bool ignoringBatteryOptimizations;
  final bool serviceRunning;
  final bool starting;
  final int enabledChannelCount;
  final int connectedChannelCount;
  final String? errorMessage;

  const BackgroundReceiveState({
    required this.enabled,
    required this.initialized,
    required this.notificationGranted,
    required this.ignoringBatteryOptimizations,
    required this.serviceRunning,
    required this.starting,
    required this.enabledChannelCount,
    required this.connectedChannelCount,
    required this.errorMessage,
  });

  BackgroundReceiveState copyWith({
    bool? enabled,
    bool? initialized,
    bool? notificationGranted,
    bool? ignoringBatteryOptimizations,
    bool? serviceRunning,
    bool? starting,
    int? enabledChannelCount,
    int? connectedChannelCount,
    String? errorMessage,
    bool clearError = false,
  }) {
    return BackgroundReceiveState(
      enabled: enabled ?? this.enabled,
      initialized: initialized ?? this.initialized,
      notificationGranted: notificationGranted ?? this.notificationGranted,
      ignoringBatteryOptimizations: ignoringBatteryOptimizations ?? this.ignoringBatteryOptimizations,
      serviceRunning: serviceRunning ?? this.serviceRunning,
      starting: starting ?? this.starting,
      enabledChannelCount: enabledChannelCount ?? this.enabledChannelCount,
      connectedChannelCount: connectedChannelCount ?? this.connectedChannelCount,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    );
  }

  bool get hasChannels => enabledChannelCount > 0;

  bool get allChannelsConnected => hasChannels && connectedChannelCount >= enabledChannelCount;

  BackgroundReceiveStatus get status {
    if (!initialized) return BackgroundReceiveStatus.checking;
    if (!enabled) return BackgroundReceiveStatus.disabled;
    if (starting) return BackgroundReceiveStatus.starting;
    if (!notificationGranted) return BackgroundReceiveStatus.permissionRequired;
    if (!hasChannels) return BackgroundReceiveStatus.degraded;
    if (!serviceRunning) return BackgroundReceiveStatus.error;
    if (!allChannelsConnected || !ignoringBatteryOptimizations) {
      return BackgroundReceiveStatus.degraded;
    }
    return BackgroundReceiveStatus.running;
  }

  String? get warningText {
    if (!enabled || !initialized) return null;
    if (!notificationGranted) return '通知权限未授权，后台接收不可用';
    if (!hasChannels) return '未启用任何 WAN 频道，后台服务已停止；启用频道后会自动恢复';
    if (!serviceRunning) return errorMessage ?? '后台服务未运行';
    if (!allChannelsConnected) return '信令重连中… 已连接 $connectedChannelCount/$enabledChannelCount 个频道';
    if (!ignoringBatteryOptimizations) return '未关闭电池优化，息屏后可能被系统冻结';
    return null;
  }
}

final backgroundReceiveProvider = NotifierProvider<BackgroundReceiveService, BackgroundReceiveState>((ref) {
  return BackgroundReceiveService(ref);
});

class BackgroundReceiveService extends Notifier<BackgroundReceiveState> {
  final Ref _ref;
  bool _initialized = false;
  bool _operationInFlight = false;
  bool _serviceStartInFlight = false;
  bool _serviceStopInFlight = false;
  StreamSubscription<Object?>? _signalingSubscription;
  String? _lastStandbyText;

  BackgroundReceiveService(this._ref);

  @override
  BackgroundReceiveState init() {
    final persisted = _ref.read(persistenceProvider).isBackgroundReceiveEnabled();
    return BackgroundReceiveState(
      enabled: isBackgroundReceiveSupported && persisted,
      initialized: false,
      notificationGranted: false,
      ignoringBatteryOptimizations: false,
      serviceRunning: false,
      starting: false,
      enabledChannelCount: 0,
      connectedChannelCount: 0,
      errorMessage: null,
    );
  }

  /// Call once after the first frame. Restores a persisted ON switch and
  /// starts the service, which is allowed because the app is in the foreground.
  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;
    if (!isBackgroundReceiveSupported) {
      state = state.copyWith(initialized: true, enabled: false);
      return;
    }
    setBackgroundReceiveCommandCallback(_handleServiceCommand);
    // Refena's ReduxProvider.onChanged only fires when an observer is
    // installed. Production builds have no observer, so subscribe to the
    // notifier event stream instead to keep the standby notification live.
    _signalingSubscription = _ref.stream(signalingProvider).listen((_) => _onSignalingChanged());
    final permissions = await readBackgroundReceivePermissions();
    state = state.copyWith(
      initialized: true,
      notificationGranted: permissions.notificationGranted,
      ignoringBatteryOptimizations: permissions.ignoringBatteryOptimizations,
    );
    _syncChannelStats();
    // A persisted ON switch must not silently pretend to work after Android
    // revoked notification permission. The UI reports permissionRequired.
    if (state.enabled && permissions.notificationGranted && state.hasChannels) {
      await _ensureServiceRunning();
    }
  }

  bool _canStartServiceFromCurrentLifecycle() {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return lifecycle == null || lifecycle == AppLifecycleState.resumed;
  }

  /// Re-checks permissions when returning from system settings and restores
  /// the service if needed. Called for AppLifecycleState.resumed.
  Future<void> onAppResumed() async {
    if (!isBackgroundReceiveSupported) return;
    if (!_initialized) {
      await initialize();
      return;
    }
    await refreshPermissions();
    if (state.enabled && state.notificationGranted && state.hasChannels && !state.serviceRunning) {
      await _ensureServiceRunning();
    }
  }

  Future<void> refreshPermissions() async {
    if (!isBackgroundReceiveSupported) return;
    final permissions = await readBackgroundReceivePermissions();
    state = state.copyWith(
      notificationGranted: permissions.notificationGranted,
      ignoringBatteryOptimizations: permissions.ignoringBatteryOptimizations,
    );
  }

  Future<void> setEnabled(bool enabled) async {
    if (!isBackgroundReceiveSupported || _operationInFlight) return;
    _operationInFlight = true;
    try {
      final persistence = _ref.read(persistenceProvider);
      if (!enabled) {
        _lastStandbyText = null;
        state = state.copyWith(enabled: false, starting: false, clearError: true);
        await persistence.setBackgroundReceiveEnabled(false);
        await stopBackgroundReceiveStandby();
        state = state.copyWith(enabled: false, serviceRunning: false, starting: false, clearError: true);
        return;
      }

      state = state.copyWith(enabled: true, starting: true, clearError: true);
      await persistence.setBackgroundReceiveEnabled(true);
      var permissions = await readBackgroundReceivePermissions();
      state = state.copyWith(
        notificationGranted: permissions.notificationGranted,
        ignoringBatteryOptimizations: permissions.ignoringBatteryOptimizations,
      );
      if (!permissions.notificationGranted) {
        // The switch was just turned on by the user: ask now. If denied, keep
        // the requested ON state but never report the service as running.
        await requestBackgroundReceiveNotificationPermission();
        permissions = await readBackgroundReceivePermissions();
        state = state.copyWith(
          notificationGranted: permissions.notificationGranted,
          ignoringBatteryOptimizations: permissions.ignoringBatteryOptimizations,
        );
      }
      if (!permissions.notificationGranted) {
        state = state.copyWith(starting: false, serviceRunning: false);
        return;
      }
      await _ensureServiceRunning();
    } finally {
      _operationInFlight = false;
    }
  }

  Future<void> _ensureServiceRunning() async {
    if (!state.enabled || !state.notificationGranted || _serviceStartInFlight) return;
    _syncChannelStats();
    if (!state.hasChannels) {
      state = state.copyWith(starting: false, serviceRunning: false);
      return;
    }
    if (state.serviceRunning && !state.starting) return;
    if (!_canStartServiceFromCurrentLifecycle()) {
      state = state.copyWith(starting: false);
      return;
    }
    _serviceStartInFlight = true;
    try {
      state = state.copyWith(starting: true, clearError: true);
      final text = _standbyText();
      _lastStandbyText = text;
      final started = await startBackgroundReceiveStandby(
        title: backgroundReceiveNotificationTitle,
        text: text,
      );
      if (!started) {
        state = state.copyWith(
          starting: false,
          serviceRunning: false,
          errorMessage: describeBackgroundReceiveServiceError(backgroundReceiveLastServiceError),
        );
        return;
      }
      state = state.copyWith(starting: false, serviceRunning: true, clearError: true);
      // The service gives the main isolate priority; also ask signaling to
      // verify/reconnect its WAN channels now that the FGS is active.
      _ref.notifier(signalingProvider).scheduleResumeConnectionCheck();
    } finally {
      _serviceStartInFlight = false;
    }
  }

  Future<void> _stopServiceForNoChannels() async {
    if (_serviceStopInFlight || _serviceStartInFlight) return;
    _serviceStopInFlight = true;
    try {
      _lastStandbyText = null;
      await stopBackgroundReceiveStandby();
      if (!state.hasChannels) {
        state = state.copyWith(serviceRunning: false, starting: false, clearError: true);
      }
    } finally {
      _serviceStopInFlight = false;
    }
  }

  void _handleServiceCommand(String action) {
    if (action == 'openApp') {
      launchBackgroundReceiveAppFromNotification();
      return;
    }
    if (action != 'stopBackgroundReceive') return;
    if (!state.enabled && !state.serviceRunning) {
      unawaited(stopBackgroundReceiveStandby());
      return;
    }
    unawaited(setEnabled(false));
  }

  void _onSignalingChanged() {
    _syncChannelStats();
    if (!state.enabled) return;
    if (!state.hasChannels) {
      // Disabling every WAN channel must not leave a foreground service and
      // its "waiting for files" notification running with nothing to receive.
      if (state.serviceRunning) unawaited(_stopServiceForNoChannels());
      return;
    }
    if (state.notificationGranted && !state.serviceRunning && !_serviceStartInFlight) {
      // A channel may be enabled after the background-receive switch was
      // already on. Start only while the activity is visible/foreground.
      unawaited(_ensureServiceRunning());
    }
    unawaited(_updateStandbyNotification());
  }

  void _syncChannelStats() {
    try {
      final channels = _ref.read(channelsProvider).where((c) => c.enabled).toList();
      final signaling = _ref.read(signalingProvider);
      final connected = channels.where((c) {
        return signaling.connections[c.id] != null && signaling.statuses[c.id]?.phase == ChannelConnectionPhase.connected;
      }).length;
      if (state.enabledChannelCount == channels.length && state.connectedChannelCount == connected) return;
      state = state.copyWith(enabledChannelCount: channels.length, connectedChannelCount: connected);
    } catch (e) {
      _logger.fine('Could not read signaling channel stats yet', e);
    }
  }

  Future<void> _updateStandbyNotification() async {
    if (!state.enabled || !state.serviceRunning || state.starting) return;
    final text = _standbyText();
    if (text == _lastStandbyText) return;
    _lastStandbyText = text;
    await updateBackgroundReceiveStandby(title: backgroundReceiveNotificationTitle, text: text);
  }

  String _standbyText() {
    final enabledCount = state.enabledChannelCount;
    if (enabledCount == 0) return '未启用 WAN 频道 · 打开 Rmsend 配置';
    final connected = state.connectedChannelCount;
    if (connected >= enabledCount) return '已连接 $connected 个频道 · 正在等待接收文件';
    if (connected == 0) return '信令重连中… 打开 Rmsend 查看详情';
    return '已连接 $connected/$enabledCount 个频道 · 其余重连中';
  }

  Future<bool> requestNotificationPermission() async {
    if (!isBackgroundReceiveSupported) return false;
    await requestBackgroundReceiveNotificationPermission();
    await refreshPermissions();
    if (state.enabled && state.notificationGranted && state.hasChannels && !state.serviceRunning) {
      await _ensureServiceRunning();
    }
    return state.notificationGranted;
  }

  Future<bool> requestIgnoreBatteryOptimization() async {
    if (!isBackgroundReceiveSupported) return false;
    final requested = await requestIgnoreBatteryOptimizationForBackgroundReceive();
    // The system dialog is asynchronous; the next resumed event re-reads the
    // actual exemption instead of trusting this return value.
    await refreshPermissions();
    return requested;
  }

  Future<void> openNotificationSettings() async {
    await openBackgroundReceiveNotificationSettings();
  }

  Future<void> openAutoStartSettings() async {
    await openBackgroundReceiveAutoStartSettings();
  }

  Future<void> openBatterySettings() async {
    await openBackgroundReceiveBatterySettings();
  }

  @override
  void dispose() {
    unawaited(_signalingSubscription?.cancel());
    _signalingSubscription = null;
    super.dispose();
  }
}
