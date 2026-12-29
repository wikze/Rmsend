import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart' as android_channel;
import 'package:localsend_isolates/util/foreground_service.dart';
import 'package:logging/logging.dart';

final _logger = Logger('BackgroundReceiveService');

/// Thin Android-only adapter around the shared foreground service. All
/// network/signaling state stays in the main isolate; this file only handles
/// notification permissions, system settings shortcuts and service calls.
class BackgroundReceivePermissions {
  final bool notificationGranted;
  final bool ignoringBatteryOptimizations;

  const BackgroundReceivePermissions({
    required this.notificationGranted,
    required this.ignoringBatteryOptimizations,
  });
}

typedef BackgroundReceiveCommandCallback = void Function(String action);

BackgroundReceiveCommandCallback? _commandCallback;
bool _taskDataListenerInstalled = false;

bool get isBackgroundReceiveSupported => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

/// Must run once before runApp (the OS may restore the service before the UI).
void initializeBackgroundReceiveCommunicationPort() {
  if (!isBackgroundReceiveSupported) return;
  FlutterForegroundTask.initCommunicationPort();
}

void setBackgroundReceiveCommandCallback(BackgroundReceiveCommandCallback? callback) {
  _commandCallback = callback;
  if (callback == null || _taskDataListenerInstalled) return;
  _taskDataListenerInstalled = true;
  FlutterForegroundTask.addTaskDataCallback((Object data) {
    if (data is Map && data['action'] is String) {
      final action = data['action'] as String;
      if (action == foregroundServiceStopBackgroundReceiveMessage || action == foregroundServiceOpenAppMessage) {
        _commandCallback?.call(action);
      }
    }
  });
}

Future<BackgroundReceivePermissions> readBackgroundReceivePermissions() async {
  if (!isBackgroundReceiveSupported) {
    return const BackgroundReceivePermissions(notificationGranted: false, ignoringBatteryOptimizations: false);
  }
  var notificationGranted = false;
  try {
    notificationGranted = await FlutterForegroundTask.checkNotificationPermission() == NotificationPermission.granted;
  } catch (e) {
    _logger.warning('Could not read notification permission', e);
  }
  var ignoring = false;
  try {
    ignoring = await FlutterForegroundTask.isIgnoringBatteryOptimizations;
  } catch (e) {
    _logger.warning('Could not read battery optimization exemption', e);
  }
  return BackgroundReceivePermissions(
    notificationGranted: notificationGranted,
    ignoringBatteryOptimizations: ignoring,
  );
}

Future<bool> requestBackgroundReceiveNotificationPermission() async {
  if (!isBackgroundReceiveSupported) return false;
  try {
    return await android_channel.requestNotificationPermissionAndroid();
  } catch (e) {
    _logger.warning('Could not request notification permission', e);
    return false;
  }
}

Future<bool> requestIgnoreBatteryOptimizationForBackgroundReceive() async {
  if (!isBackgroundReceiveSupported) return false;
  try {
    return await FlutterForegroundTask.requestIgnoreBatteryOptimization();
  } catch (e) {
    _logger.warning('Could not request ignore-battery-optimization', e);
    return false;
  }
}

void launchBackgroundReceiveAppFromNotification() => FlutterForegroundTask.launchApp();

Future<bool> openBackgroundReceiveNotificationSettings() => android_channel.openNotificationSettingsAndroid();

Future<bool> openBackgroundReceiveAutoStartSettings() => android_channel.openAutoStartSettingsAndroid();

Future<bool> openBackgroundReceiveBatterySettings() => android_channel.openBatterySettingsAndroid();

List<NotificationButton> buildBackgroundReceiveNotificationButtons() => const [
  NotificationButton(id: foregroundServiceActionOpenApp, text: '打开 Rmsend'),
  NotificationButton(id: foregroundServiceActionStopBackgroundReceive, text: '关闭后台接收'),
];

Future<bool> startBackgroundReceiveStandby({required String title, required String text}) async {
  if (!isBackgroundReceiveSupported) return false;
  try {
    return await ForegroundService.startStandby(
      title: title,
      text: text,
      buttons: buildBackgroundReceiveNotificationButtons(),
    );
  } catch (e) {
    _logger.warning('Could not start background receive foreground service', e);
    return false;
  }
}

Future<bool> updateBackgroundReceiveStandby({required String title, required String text}) async {
  if (!isBackgroundReceiveSupported) return false;
  try {
    return await ForegroundService.updateStandby(title: title, text: text);
  } catch (e) {
    _logger.warning('Could not update background receive notification', e);
    return false;
  }
}

Future<bool> stopBackgroundReceiveStandby() async {
  if (!isBackgroundReceiveSupported) return false;
  try {
    return await ForegroundService.stopStandby();
  } catch (e) {
    _logger.warning('Could not stop background receive foreground service', e);
    return false;
  }
}

String? get backgroundReceiveLastServiceError => ForegroundService.lastFailure;

/// Converts plugin/platform exception text into a concise user-facing reason.
String describeBackgroundReceiveServiceError(String? raw) {
  final text = raw ?? '';
  if (text.contains('ForegroundServiceStartNotAllowedException') || text.contains('startForegroundService')) {
    return '系统暂时不允许启动后台服务，请回到 Rmsend 后再试';
  }
  if (text.contains('SecurityException') || text.contains('ForegroundServicePermission')) {
    return '缺少后台服务权限，请检查系统设置';
  }
  if (text.contains('ServiceTimeoutException')) {
    return '系统未确认后台服务启动，请重试';
  }
  return '无法启动后台接收，请重试';
}
