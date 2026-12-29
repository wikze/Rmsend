import 'dart:async';
import 'dart:ui' show Color;

import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:localsend_isolates/util/future_queue.dart';
import 'package:logging/logging.dart';

final _logger = Logger('ForegroundService');

/// The single notification channel used by the foreground service. It is
/// silent and low-importance: it exists to keep the process alive, not to
/// alert the user. Incoming file offers still use their own alerting
/// notification channel.
const foregroundServiceChannelId = 'rmsend_background_receive';
const foregroundServiceActionOpenApp = 'rmsend.open_app';
const foregroundServiceActionStopBackgroundReceive = 'rmsend.stop_background_receive';
const foregroundServiceStopBackgroundReceiveMessage = 'stopBackgroundReceive';
const foregroundServiceOpenAppMessage = 'openApp';

/// Transparent single-colour silhouette used by Android notification small
/// icons. The full-colour adaptive launcher icon renders as a square inside
/// status bars and HyperOS Super Island notifications.
const _foregroundServiceNotificationIcon = NotificationIcon(
  metaDataName: 'org.rmsend.rmsend_app.background_receive_icon',
  backgroundColor: Color(0xFF00897B),
);

/// Entry point executed in the foreground-service isolate. It deliberately
/// does no networking or polling: the normal app isolate owns signaling and
/// file reception. The handler only forwards notification-button commands.
@pragma('vm:entry-point')
void foregroundServiceEntryPoint() {
  FlutterForegroundTask.setTaskHandler(_ForegroundServiceTaskHandler());
}

class _ForegroundServiceTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}

  @override
  void onNotificationButtonPressed(String id) {
    if (id == foregroundServiceActionStopBackgroundReceive) {
      FlutterForegroundTask.sendDataToMain(<String, dynamic>{'action': foregroundServiceStopBackgroundReceiveMessage});
    } else if (id == foregroundServiceActionOpenApp) {
      // Notification buttons only send commands; all actions are handled by
      // the main isolate (which owns navigation and the signaling provider).
      FlutterForegroundTask.sendDataToMain(<String, dynamic>{'action': foregroundServiceOpenAppMessage});
    }
  }
}

/// One Android foreground service shared by short transfers and the optional
/// long-lived background-receive mode.
///
/// Android only permits one notification/service instance for the plugin. A
/// transfer must not stop the standby service when it finishes, and enabling
/// standby during a transfer must not replace the transfer notification.
/// This class reconciles those two desired states into the single service.
class ForegroundService {
  ForegroundService._();

  /// Start, update and stop must not overlap, otherwise they would read a
  /// state that a still-pending action is about to change.
  static final _queue = FutureQueue(
    onError: (e, st) => _logger.warning('Foreground service operation failed', e, st),
  );

  static bool get _supported => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  static bool _running = false;
  static bool _standbyRequested = false;
  static bool _transferActive = false;
  static String _standbyTitle = '';
  static String _standbyText = '';
  static List<NotificationButton> _standbyButtons = const [];
  static String _transferTitle = '';
  static String _transferText = '';
  static String? _renderedTitle;
  static String? _renderedText;
  static String? _renderedButtons;
  static String? _lastFailure;
  static DateTime? _lastUpdate;

  /// Whether the service is currently keeping the process alive.
  static bool get isRunning => _running;

  /// Whether foreground-receive mode is currently requested and running.
  static bool get isStandbyRunning => _standbyRequested && _running;

  /// The last error returned by the plugin, for a readable UI message.
  static String? get lastFailure => _lastFailure;

  /// Whether [updateNotification] would actually forward an update right now.
  static bool get shouldUpdateNotification {
    if (!_supported || !_running || !_transferActive) {
      return false;
    }
    final lastUpdate = _lastUpdate;
    return lastUpdate == null || DateTime.now().difference(lastUpdate) >= _updateInterval;
  }

  /// Notifications cannot sensibly be redrawn as often as transfer progress arrives.
  static const _updateInterval = Duration(milliseconds: 500);

  /// Starts the service for a transfer and shows its notification. Keeps a
  /// running standby service alive underneath (the transfer takes priority).
  static void start({
    required String channelName,
    required String title,
    required String text,
  }) {
    if (!_supported) return;
    _transferActive = true;
    _transferTitle = title;
    _transferText = text;
    _lastUpdate = null;
    _enqueueReconcile();
  }

  /// Updates the transfer notification, throttled to [_updateInterval].
  static void updateNotification({required String title, required String text}) {
    if (!_supported || !_transferActive) return;
    final now = DateTime.now();
    final lastUpdate = _lastUpdate;
    if (lastUpdate != null && now.difference(lastUpdate) < _updateInterval) return;
    _lastUpdate = now;
    if (title == _transferTitle && text == _transferText) return;
    _transferTitle = title;
    _transferText = text;
    _enqueueReconcile();
  }

  /// Finishes the transfer. If background receive is enabled the same service
  /// switches back to its standby notification instead of stopping.
  static void stop() {
    if (!_supported) return;
    _transferActive = false;
    _lastUpdate = null;
    _enqueueReconcile();
  }

  /// Requests long-lived background receive mode and resolves to whether the
  /// service is actually running afterwards. The notification has no high-
  /// frequency updates; call [updateStandby] only when its text changes.
  static Future<bool> startStandby({
    required String title,
    required String text,
    List<NotificationButton> buttons = const [],
  }) {
    if (!_supported) return Future.value(false);
    _standbyRequested = true;
    _standbyTitle = title;
    _standbyText = text;
    _standbyButtons = List.unmodifiable(buttons);
    return _enqueueReconcileWithResult();
  }

  /// Updates the standby text. Ignored by the visible notification while a
  /// transfer is active; the new text is applied when that transfer ends.
  static Future<bool> updateStandby({required String title, required String text}) {
    if (!_supported || !_standbyRequested) return Future.value(false);
    if (title == _standbyTitle && text == _standbyText) {
      return Future.value(isStandbyRunning);
    }
    _standbyTitle = title;
    _standbyText = text;
    return _enqueueReconcileWithResult();
  }

  /// Disables standby mode. Stops the service unless a transfer is still active.
  static Future<bool> stopStandby() {
    if (!_supported) return Future.value(false);
    _standbyRequested = false;
    _standbyTitle = '';
    _standbyText = '';
    _standbyButtons = const [];
    return _enqueueReconcileWithResult();
  }

  static void _enqueueReconcile() {
    _queue.add(_reconcile);
  }

  static Future<bool> _enqueueReconcileWithResult() {
    final done = Completer<bool>();
    _queue.add(() async {
      try {
        await _reconcile();
        if (!done.isCompleted) done.complete(_standbyRequested && _running);
      } catch (e, st) {
        if (!done.isCompleted) done.completeError(e, st);
        rethrow;
      }
    });
    return done.future;
  }

  static void _initializePlugin() {
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: foregroundServiceChannelId,
        channelName: 'Rmsend 后台接收',
        channelDescription: '后台接收文件时的常驻服务和传输进度',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
        onlyAlertOnce: true,
        enableVibration: false,
        playSound: false,
        showBadge: false,
        showWhen: false,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: false,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        // All networking stays in the main isolate; the service is a
        // priority/notification shell and must not wake this isolate.
        eventAction: ForegroundTaskEventAction.nothing(),
        autoRunOnBoot: false,
        autoRunOnMyPackageReplaced: false,
        allowWakeLock: true,
        allowWifiLock: true,
        allowAutoRestart: false,
      ),
    );
  }

  static List<NotificationButton> _visibleButtons() => _transferActive ? const [] : _standbyButtons;

  static String _visibleTitle() => _transferActive ? _transferTitle : _standbyTitle;
  static String _visibleText() => _transferActive ? _transferText : _standbyText;

  static String _buttonsSignature(List<NotificationButton> buttons) => buttons.map((b) => '${b.id}|${b.text}').join(',');

  static Future<void> _reconcile() async {
    if (!_supported) return;
    final wantRunning = _transferActive || _standbyRequested;
    var actual = await FlutterForegroundTask.isRunningService;

    if (!wantRunning) {
      if (actual) {
        final result = await FlutterForegroundTask.stopService();
        if (result is ServiceRequestFailure) {
          _logger.warning('Could not stop the foreground service', result.error);
        }
        actual = await FlutterForegroundTask.isRunningService;
      }
      _running = actual;
      _renderedTitle = null;
      _renderedText = null;
      _renderedButtons = null;
      return;
    }

    _initializePlugin();
    final title = _visibleTitle();
    final text = _visibleText();
    final buttons = _visibleButtons();
    final signature = _buttonsSignature(buttons);

    if (actual) {
      if (!_running) {
        // Adopt a service left running by a previous Dart engine (hot restart
        // or activity recreation) and force a refresh of its content.
        _renderedTitle = null;
        _renderedText = null;
        _renderedButtons = null;
      }
      if (_renderedTitle == title && _renderedText == text && _renderedButtons == signature) {
        _running = true;
        _lastFailure = null;
        return;
      }
      final result = await FlutterForegroundTask.updateService(
        notificationTitle: title,
        notificationText: text,
        notificationIcon: _foregroundServiceNotificationIcon,
        notificationButtons: buttons,
      );
      if (result is ServiceRequestSuccess) {
        _running = true;
        _renderedTitle = title;
        _renderedText = text;
        _renderedButtons = signature;
        _lastFailure = null;
        return;
      }
      final failure = result as ServiceRequestFailure;
      _logger.warning('Could not update the foreground service: ${failure.error}');
      _lastFailure = failure.error.toString();
      actual = await FlutterForegroundTask.isRunningService;
      if (!actual) {
        _running = false;
        // Fall through and try to start the service again.
      } else {
        _running = true;
        throw StateError('updateService failed: ${failure.error}');
      }
    }

    _lastFailure = null;
    final result = await FlutterForegroundTask.startService(
      serviceId: 1,
      serviceTypes: const [ForegroundServiceTypes.connectedDevice],
      notificationTitle: title,
      notificationText: text,
      notificationIcon: _foregroundServiceNotificationIcon,
      notificationButtons: buttons,
      callback: foregroundServiceEntryPoint,
    );
    if (result is ServiceRequestSuccess) {
      _running = true;
      _renderedTitle = title;
      _renderedText = text;
      _renderedButtons = signature;
      _lastFailure = null;
      return;
    }
    final failure = result as ServiceRequestFailure;
    _logger.warning('Could not start the foreground service: ${failure.error}');
    _running = false;
    _lastFailure = failure.error.toString();
    throw StateError(_lastFailure!);
  }
}
