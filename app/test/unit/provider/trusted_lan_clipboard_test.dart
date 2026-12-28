import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/persistence/channel_text_message.dart';
import 'package:localsend_app/model/persistence/server_profile.dart';
import 'package:localsend_app/model/persistence/trusted_lan_clipboard_device.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/provider/network/webrtc/clipboard_sync_service.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/trusted_lan_clipboard_provider.dart';
import 'package:refena_flutter/refena_flutter.dart';

class _FakePersistenceService extends Fake implements PersistenceService {
  List<TrustedLanClipboardDevice> trustedDevices = [];
  bool autoSync = false;
  bool syncOnResume = true;
  bool autoCopyIncoming = true;
  bool quickPushNotif = false;

  @override
  List<TrustedLanClipboardDevice> getTrustedLanClipboardDevices() => List<TrustedLanClipboardDevice>.from(trustedDevices);

  @override
  Future<void> setTrustedLanClipboardDevices(List<TrustedLanClipboardDevice> devices) async {
    trustedDevices = List<TrustedLanClipboardDevice>.from(devices);
  }

  @override
  bool isAutoClipboardSyncEnabled() => autoSync;

  @override
  Future<void> setAutoClipboardSyncEnabled(bool value) async {
    autoSync = value;
  }

  @override
  bool isSyncClipboardOnResume() => syncOnResume;

  @override
  Future<void> setSyncClipboardOnResume(bool value) async {
    syncOnResume = value;
  }

  @override
  bool isAutoCopyIncomingClipboard() => autoCopyIncoming;

  @override
  Future<void> setAutoCopyIncomingClipboard(bool value) async {
    autoCopyIncoming = value;
  }

  @override
  bool isClipboardQuickPushNotificationEnabled() => quickPushNotif;

  @override
  Future<void> setClipboardQuickPushNotificationEnabled(bool enabled) async {
    quickPushNotif = enabled;
  }

  @override
  bool isShizukuBackgroundClipboardEnabled() => false;

  @override
  Future<void> setShizukuBackgroundClipboardEnabled(bool enabled) async {}

  @override
  List<ChannelTextMessage> getChannelMessages() => const [];

  @override
  Future<void> setChannelMessages(List<ChannelTextMessage> messages) async {}

  @override
  List<ServerProfile> getServerProfiles() => const [];

  @override
  Future<void> setServerProfiles(List<ServerProfile> profiles) async {}

  @override
  bool isServerProfilesMigrated() => true;

  @override
  Future<void> setServerProfilesMigrated(bool value) async {}

  @override
  String? getLastServerProfileId() => null;

  @override
  Future<void> setLastServerProfileId(String? id) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('TrustedLanClipboardNotifier', () {
    test('trust, case-insensitive lookup, updateDeviceInfo, untrust, and persistence round-trip', () async {
      final persistence = _FakePersistenceService();
      final container = RefenaContainer(
        overrides: [
          persistenceProvider.overrideWithValue(persistence),
        ],
      );

      final notifier = container.notifier(trustedLanClipboardProvider);
      expect(notifier.isTrusted('aabbcc'), isFalse);

      await notifier.trustDevice(
        fingerprint: 'aa:bb:cc',
        alias: 'My PC',
        ip: '192.168.1.10',
        port: 53317,
      );

      expect(notifier.isTrusted('AA:BB:CC'), isTrue);
      expect(notifier.isTrusted('aa:bb:cc'), isTrue);
      expect(persistence.trustedDevices.length, 1);
      expect(persistence.trustedDevices.first.fingerprint, 'AA:BB:CC');
      expect(persistence.trustedDevices.first.alias, 'My PC');

      // updateDeviceInfo ignores untrusted devices.
      notifier.updateDeviceInfo(fingerprint: 'UNKNOWN', alias: 'Ghost', ip: '1.2.3.4', port: 1234);
      expect(container.read(trustedLanClipboardProvider).length, 1);

      // updateDeviceInfo updates existing trusted device.
      notifier.updateDeviceInfo(fingerprint: 'aa:bb:cc', alias: 'Office PC', ip: '192.168.1.20', port: 53318);
      final updated = container.read(trustedLanClipboardProvider).single;
      expect(updated.alias, 'Office PC');
      expect(updated.lastIp, '192.168.1.20');
      expect(updated.lastPort, 53318);

      // Round-trip JSON serialization.
      final json = updated.toJson();
      final restored = TrustedLanClipboardDevice.fromJson(json);
      expect(restored.fingerprint, updated.fingerprint);
      expect(restored.alias, updated.alias);
      expect(restored.lastIp, updated.lastIp);
      expect(restored.lastPort, updated.lastPort);

      await notifier.untrustDevice('AA:BB:CC');
      expect(container.read(trustedLanClipboardProvider), isEmpty);
      expect(persistence.trustedDevices, isEmpty);
    });
  });

  group('ClipboardSyncService.handleIncomingClipboard', () {
    test('deduplicates messageId across LAN and channel delivery and respects autoCopyIncomingClipboard', () async {
      final copied = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            final args = call.arguments as Map<dynamic, dynamic>;
            copied.add(args['text'] as String);
          }
          return null;
        },
      );
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
      });

      final persistence = _FakePersistenceService();
      final container = RefenaContainer(
        overrides: [
          persistenceProvider.overrideWithValue(persistence),
        ],
      );

      final service = container.read(clipboardSyncProvider);
      final first = await service.handleIncomingClipboard(
        messageId: 'shared-id-1',
        senderAlias: 'PC',
        text: 'hello dual path',
        sourceTag: '局域网',
      );
      final duplicate = await service.handleIncomingClipboard(
        messageId: 'shared-id-1',
        senderAlias: 'PC',
        text: 'hello dual path',
      );

      expect(first, isTrue);
      expect(duplicate, isFalse);
      expect(copied, ['hello dual path']);

      // When autoCopyIncomingClipboard is disabled, do not write to system clipboard.
      await container.redux(channelMessagesProvider).dispatchAsync(SetAutoCopyIncomingClipboardAction(false));
      final second = await service.handleIncomingClipboard(
        messageId: 'shared-id-2',
        senderAlias: 'PC',
        text: 'no auto copy',
      );
      expect(second, isTrue);
      expect(copied, ['hello dual path']);

      // FIFO eviction: insert 200 new IDs so shared-id-1 is evicted.
      for (var i = 0; i < 200; i++) {
        await service.handleIncomingClipboard(
          messageId: 'fill-$i',
          senderAlias: 'PC',
          text: 't-$i',
        );
      }
      final replayedAfterEviction = await service.handleIncomingClipboard(
        messageId: 'shared-id-1',
        senderAlias: 'PC',
        text: 'hello dual path',
      );
      expect(replayedAfterEviction, isTrue);
    });
  });
}
