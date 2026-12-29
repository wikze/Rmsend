import 'package:dart_mappable/dart_mappable.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:logging/logging.dart';

part 'android_channel.mapper.dart';

const _methodChannel = MethodChannel('org.localsend.localsend_app/localsend');
final _logger = Logger('AndroidSaf');

/// From Android 10 and above, we need to use the Storage Access Framework (SAF) to access files due to the scoped storage.
/// SAF itself is available from Android 4.4 (API level 19).
/// We implemented our own algorithm to build encode and decode content URIs.
/// Older versions might also work but the encoded content URI is not guaranteed to work with our algorithm.
const contentUriMinSdk = 27;

Future<PickDirectoryResult?> pickDirectoryAndroid() async {
  final result = await _methodChannel.invokeMethod<Map>('pickDirectory');
  if (result == null) {
    return null;
  }

  return PickDirectoryResultMapper.fromJson({
    'directoryUri': result['directoryUri'],
    'files': (result['files'] as List).map((e) => FileInfoMapper.fromJson((e as Map).cast<String, dynamic>())).toList(),
  });
}

Future<String?> pickDirectoryPathAndroid() async {
  final result = await _methodChannel.invokeMethod<String>('pickDirectoryPath');
  return result;
}

Future<List<FileInfo>?> pickFilesAndroid() async {
  final result = await _methodChannel.invokeMethod<List>('pickFiles');
  if (result == null) {
    return null;
  }

  return result.map((e) => FileInfoMapper.fromJson((e as Map).cast<String, dynamic>())).toList();
}

/// Returns the global "Download" directory, e.g. /storage/emulated/0/Download.
Future<String?> getDownloadsDirectoryAndroid() async {
  try {
    return await _methodChannel.invokeMethod<String>('getDownloadsDirectory');
  } catch (e) {
    _logger.warning('Could not get downloads directory', e);
    return null;
  }
}

Future<bool> getSystemAnimationsStatusAndroid() async {
  return await _methodChannel.invokeMethod('isAnimationsEnabled') ?? true;
}

/// Requests the "Nearby devices" permission gating local network access on Android 17+.
/// Returns true when granted or when running on an older Android version.
Future<bool> requestLocalNetworkPermissionAndroid() async {
  try {
    return await _methodChannel.invokeMethod<bool>('requestLocalNetworkPermission') ?? false;
  } catch (e) {
    _logger.warning('Could not request local network permission', e);
    return false;
  }
}

/// Opens a content URI (or a directory path on platforms that support it).
///
/// Returns whether the native side reports that the URI was opened. The
/// result is nullable for compatibility with older native implementations
/// that returned `null` on success.
Future<bool> openContentUri({
  required String uri,
}) async {
  _logger.info('Opening content URI: $uri');
  final opened = await _methodChannel.invokeMethod<bool>('openContentUri', {
    'uri': uri,
  });
  return opened ?? true;
}

/// Tells MainActivity that the Dart side is now subscribed to the share_handler media stream,
/// so share intents that were held back during app start can be replayed.
Future<void> flushPendingShareIntentsAndroid() async {
  try {
    await _methodChannel.invokeMethod('shareIntentReady');
  } catch (e) {
    _logger.warning('Could not flush pending share intents', e);
  }
}

Future<void> openGallery() async {
  _logger.info('Opening gallery');
  await _methodChannel.invokeMethod('openGallery');
}

/// Requests POST_NOTIFICATIONS permission on Android 13+.
Future<bool> requestNotificationPermissionAndroid() async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return false;
  }
  try {
    return await _methodChannel.invokeMethod<bool>('requestNotificationPermission') ?? false;
  } catch (e) {
    _logger.warning('Could not request notification permission', e);
    return false;
  }
}

/// Opens the native offline CameraX + ZXing QR code scanner on Android.
/// Returns the decoded text, or `null` if canceled or unavailable.
Future<String?> scanQrCodeAndroid() async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return null;
  }
  try {
    return await _methodChannel.invokeMethod<String>('scanQrCode');
  } on PlatformException catch (e) {
    if (e.code == 'CANCELED') {
      return null;
    }
    _logger.warning('Could not scan QR code', e);
    return null;
  } catch (e) {
    _logger.warning('Could not scan QR code', e);
    return null;
  }
}

/// Launches the Android package installer for [path] using FileProvider.
/// Returns `'started'`, `'permission_required'`, or an error string.
Future<String> installApkAndroid(String path) async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return 'unsupported';
  }
  try {
    return await _methodChannel.invokeMethod<String>('installApk', {'path': path}) ?? 'error';
  } catch (e) {
    _logger.warning('Could not launch APK installer', e);
    return 'error';
  }
}

/// Shows an Android notification with a one-tap "复制" broadcast action.
Future<bool> showMessageNotificationAndroid({
  required String title,
  required String body,
  required String copyText,
  required int notificationId,
}) async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return false;
  }
  try {
    return await _methodChannel.invokeMethod<bool>('showMessageNotification', {
          'title': title,
          'body': body,
          'copyText': copyText,
          'notificationId': notificationId,
        }) ??
        false;
  } catch (e) {
    _logger.warning('Could not show message notification', e);
    return false;
  }
}

/// Shows or updates an Android live notification (Android 16 Live Updates / HyperOS Super Island).
///
/// [phase] must be one of `'waiting'`, `'progress'`, `'finished'`, `'error'`.
Future<bool> showTransferLiveNotificationAndroid({
  required int notificationId,
  required String sessionId,
  required String phase,
  required String title,
  required String body,
  String? shortText,
  int? progress,
  bool showActions = false,
}) async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return false;
  }
  try {
    return await _methodChannel.invokeMethod<bool>('showTransferLiveNotification', {
          'notificationId': notificationId,
          'sessionId': sessionId,
          'phase': phase,
          'title': title,
          'body': body,
          'shortText': shortText,
          'progress': progress,
          'showActions': showActions,
        }) ??
        false;
  } catch (e) {
    _logger.warning('Could not show transfer live notification', e);
    return false;
  }
}

/// Cancels an Android transfer live notification by [notificationId].
Future<bool> cancelTransferLiveNotificationAndroid({
  required int notificationId,
}) async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return false;
  }
  try {
    return await _methodChannel.invokeMethod<bool>('cancelTransferLiveNotification', {
          'notificationId': notificationId,
        }) ??
        false;
  } catch (e) {
    _logger.warning('Could not cancel transfer live notification', e);
    return false;
  }
}

Future<void> Function(String text)? _quickPushClipboardHandler;
Future<void> Function(String text)? _backgroundClipboardHandler;
Future<void> Function(String sessionId, String action)? _incomingTransferActionHandler;
bool _methodCallHandlerAttached = false;

void _ensureMethodCallHandler() {
  if (_methodCallHandlerAttached) {
    return;
  }
  _methodCallHandlerAttached = true;
  _methodChannel.setMethodCallHandler((call) async {
    if (call.method == 'onIncomingTransferAction') {
      final args = call.arguments as Map?;
      final sessionId = args?['sessionId'] as String?;
      final action = args?['action'] as String?;
      if (sessionId != null && action != null) {
        await _incomingTransferActionHandler?.call(sessionId, action);
      }
      return;
    }
    final text = call.arguments as String?;
    if (text == null) {
      return;
    }
    if (call.method == 'onQuickPushClipboard') {
      await _quickPushClipboardHandler?.call(text);
    } else if (call.method == 'onBackgroundClipboardChanged') {
      await _backgroundClipboardHandler?.call(text);
    }
  });
}

/// Registers a callback invoked when the user taps Accept or Decline on an
/// incoming transfer live notification.
void setIncomingTransferActionHandler(Future<void> Function(String sessionId, String action)? handler) {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return;
  }
  _incomingTransferActionHandler = handler;
  _ensureMethodCallHandler();
}

/// Registers a callback invoked when Android's translucent quick-push Activity
/// captures clipboard text (from the Quick Settings Tile or persistent notification).
void setQuickPushClipboardHandler(Future<void> Function(String text)? handler) {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return;
  }
  _quickPushClipboardHandler = handler;
  _ensureMethodCallHandler();
}

/// Registers a callback invoked when the optional Shizuku background clipboard
/// monitor detects a new clipboard entry.
void setBackgroundClipboardHandler(Future<void> Function(String text)? handler) {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return;
  }
  _backgroundClipboardHandler = handler;
  _ensureMethodCallHandler();
}

enum ShizukuStatus {
  notInstalled,
  notRunning,
  permissionDenied,
  ready,
  unsupported,
}

Future<ShizukuStatus> getShizukuStatusAndroid() async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return ShizukuStatus.unsupported;
  }
  try {
    final raw = await _methodChannel.invokeMethod<String>('getShizukuStatus');
    return switch (raw) {
      'ready' => ShizukuStatus.ready,
      'permission_denied' => ShizukuStatus.permissionDenied,
      'not_running' => ShizukuStatus.notRunning,
      'not_installed' => ShizukuStatus.notInstalled,
      _ => ShizukuStatus.unsupported,
    };
  } catch (e) {
    _logger.warning('Could not query Shizuku status', e);
    return ShizukuStatus.notInstalled;
  }
}

Future<bool> requestShizukuPermissionAndroid() async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return false;
  }
  try {
    return await _methodChannel.invokeMethod<bool>('requestShizukuPermission') ?? false;
  } catch (e) {
    _logger.warning('Could not request Shizuku permission', e);
    return false;
  }
}

Future<bool> setShizukuClipboardMonitorAndroid(bool enabled) async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return false;
  }
  try {
    return await _methodChannel.invokeMethod<bool>('setShizukuClipboardMonitor', {
          'enabled': enabled,
        }) ??
        false;
  } catch (e) {
    _logger.warning('Could not toggle Shizuku clipboard monitor', e);
    return false;
  }
}

Future<void> markNativeClipboardKnownAndroid(String text) async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return;
  }
  try {
    await _methodChannel.invokeMethod('markNativeClipboardKnown', {
      'text': text,
    });
  } catch (_) {}
}

Future<bool> openShizukuAppAndroid() async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return false;
  }
  try {
    return await _methodChannel.invokeMethod<bool>('openShizukuApp') ?? false;
  } catch (e) {
    _logger.warning('Could not open Shizuku app', e);
    return false;
  }
}

Future<bool> openBatteryOptimizationSettingsAndroid() async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return false;
  }
  try {
    return await _methodChannel.invokeMethod<bool>('openBatteryOptimizationSettings') ?? false;
  } catch (e) {
    _logger.warning('Could not open battery optimization settings', e);
    return false;
  }
}

/// Opens this app's Android notification settings when notification permission
/// was denied permanently (or the notification channel was disabled).
Future<bool> openNotificationSettingsAndroid() async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return false;
  }
  try {
    return await _methodChannel.invokeMethod<bool>('openNotificationSettings') ?? false;
  } catch (e) {
    _logger.warning('Could not open notification settings', e);
    return false;
  }
}

/// Opens HyperOS's app auto-start manager, with app-details fallback.
Future<bool> openAutoStartSettingsAndroid() async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return false;
  }
  try {
    return await _methodChannel.invokeMethod<bool>('openAutoStartSettings') ?? false;
  } catch (e) {
    _logger.warning('Could not open auto-start settings', e);
    return false;
  }
}

/// Opens HyperOS battery/power settings for this app, with app-details fallback.
Future<bool> openBatterySettingsAndroid() async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return false;
  }
  try {
    return await _methodChannel.invokeMethod<bool>('openBatterySettings') ?? false;
  } catch (e) {
    _logger.warning('Could not open power settings', e);
    return false;
  }
}

/// Consumes any clipboard text captured during a cold-start quick-push trigger.
Future<String?> consumePendingQuickPushClipboardAndroid() async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return null;
  }
  try {
    return await _methodChannel.invokeMethod<String>('consumePendingQuickPushClipboard');
  } catch (e) {
    _logger.warning('Could not consume pending quick push clipboard', e);
    return null;
  }
}

/// Enables or disables the silent persistent Android quick-push notification.
Future<bool> setQuickPushNotificationAndroid(bool enabled) async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return false;
  }
  try {
    return await _methodChannel.invokeMethod<bool>('setQuickPushNotification', {
          'enabled': enabled,
        }) ??
        false;
  } catch (e) {
    _logger.warning('Could not update quick push notification', e);
    return false;
  }
}

/// Shows a brief native Toast on Android (works even when the app is backgrounded).
Future<void> showToastAndroid(String message) async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return;
  }
  try {
    await _methodChannel.invokeMethod('showToast', {
      'message': message,
    });
  } catch (e) {
    _logger.warning('Could not show toast', e);
  }
}

@MappableClass()
class PickDirectoryResult with PickDirectoryResultMappable {
  final String directoryUri;
  final List<FileInfo> files;

  PickDirectoryResult({
    required this.directoryUri,
    required this.files,
  });
}

@MappableClass()
class FileInfo with FileInfoMappable {
  final String name;
  final int size;
  final String uri;

  /// RFC 3339 in UTC. Null when the document provider does not know it.
  final String? lastModified;

  FileInfo({
    required this.name,
    required this.size,
    required this.uri,
    required this.lastModified,
  });
}
