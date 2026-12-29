import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/persistence/channel_text_message.dart';
import 'package:localsend_app/model/persistence/color_mode.dart';
import 'package:localsend_app/model/persistence/favorite_device.dart';
import 'package:localsend_app/model/persistence/server_profile.dart';
import 'package:localsend_app/model/persistence/trusted_lan_clipboard_device.dart';
import 'package:localsend_app/model/send_mode.dart';
import 'package:localsend_app/model/state/settings_state.dart';
import 'package:localsend_app/pages/tabs/settings_tab.dart';
import 'package:localsend_app/pages/tabs/settings_tab_controller.dart';
import 'package:localsend_app/pages/tabs/settings_tab_vm.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/favorites_provider.dart';
import 'package:localsend_app/provider/local_ip_provider.dart';
import 'package:localsend_app/provider/logging/discovery_logs_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/server/server_provider.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/server_profiles_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/provider/trusted_lan_clipboard_provider.dart';
import 'package:localsend_app/provider/tv_provider.dart';
import 'package:localsend_app/provider/version_provider.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/device_info_result.dart';
import 'package:localsend_isolates/model/stored_security_context.dart';
import 'package:refena_flutter/refena_flutter.dart';

class _FakePersistenceService extends Fake implements PersistenceService {
  bool autoSync = false;
  bool syncOnResume = true;
  bool autoCopyIncoming = true;
  bool advancedSettings = false;
  List<ChannelConfig> channels = const [];

  @override
  bool isBackgroundReceiveEnabled() => false;

  @override
  Future<void> setBackgroundReceiveEnabled(bool enabled) async {}

  @override
  bool getAdvancedSettingsEnabled() => advancedSettings;

  @override
  Future<void> setAdvancedSettingsEnabled(bool value) async {
    advancedSettings = value;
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
  List<ChannelConfig> getChannels() => channels;

  @override
  List<ChannelTextMessage> getChannelMessages() => const [];

  @override
  Future<void> setChannelMessages(List<ChannelTextMessage> messages) async {}

  @override
  List<TrustedLanClipboardDevice> getTrustedLanClipboardDevices() => const [];

  @override
  Future<void> setTrustedLanClipboardDevices(List<TrustedLanClipboardDevice> devices) async {}

  @override
  bool isClipboardQuickPushNotificationEnabled() => false;

  @override
  Future<void> setClipboardQuickPushNotificationEnabled(bool enabled) async {}

  @override
  bool isShizukuBackgroundClipboardEnabled() => false;

  @override
  Future<void> setShizukuBackgroundClipboardEnabled(bool enabled) async {}

  @override
  List<FavoriteDevice> getFavorites() => const [];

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

  @override
  StoredSecurityContext getSecurityContext() => const StoredSecurityContext(
    privateKey: 'test-key',
    publicKey: 'test-pub',
    certificate: 'test-cert',
    certificateHash: 'TEST-OWN-FP',
  );
}

class _FakeSettingsService extends SettingsService {
  _FakeSettingsService(super.persistenceService);

  @override
  SettingsState init() => _defaultSettings;
}

class _FakeServerService extends Fake implements ServerService {}

class _FakeIsolateController extends Fake implements IsolateController {}

class _FakeLocalIpService extends Fake implements LocalIpService {}

const _defaultSettings = SettingsState(
  showToken: 'token',
  alias: 'Test Device',
  theme: ThemeMode.light,
  colorMode: ColorMode.localsend,
  customColor: Colors.teal,
  locale: null,
  port: 53317,
  networkWhitelist: null,
  networkBlacklist: null,
  multicastGroup: '224.0.0.167',
  destination: null,
  saveToGallery: false,
  saveToHistory: true,
  quickSave: false,
  quickSaveFromFavorites: false,
  receivePin: null,
  autoFinish: false,
  minimizeToTray: false,
  https: true,
  sendMode: SendMode.single,
  saveWindowPlacement: true,
  alwaysOnTop: false,
  enableAnimations: true,
  deviceType: DeviceType.mobile,
  deviceModel: 'TestModel',
  shareViaLinkAutoAccept: false,
  receiveViaLinkAutoAccept: false,
  createChecksums: false,
  verifyChecksums: false,
  discoveryTimeout: 500,
  advancedSettings: false,
);

final _defaultDeviceInfo = DeviceInfoResult(
  deviceType: DeviceType.mobile,
  deviceModel: 'TestModel',
  androidSdkInt: 34,
);

class _TestSettingsTabController extends SettingsTabController {
  _TestSettingsTabController(PersistenceService persistence)
    : super(
        settingsService: _FakeSettingsService(persistence),
        serverNotifier: _FakeServerService(),
        isolateController: _FakeIsolateController(),
        localIpService: _FakeLocalIpService(),
        initialDeviceInfo: _defaultDeviceInfo,
        supportsDynamicColors: false,
      );

  @override
  SettingsTabVm init() {
    return SettingsTabVm(
      advanced: false,
      aliasController: TextEditingController(text: _defaultSettings.alias),
      deviceModelController: TextEditingController(text: _defaultDeviceInfo.deviceModel),
      portController: TextEditingController(text: _defaultSettings.port.toString()),
      timeoutController: TextEditingController(text: _defaultSettings.discoveryTimeout.toString()),
      multicastController: TextEditingController(text: _defaultSettings.multicastGroup),
      settings: _defaultSettings,
      serverState: null,
      deviceInfo: _defaultDeviceInfo,
      colorModes: ColorMode.values.where((e) => e != ColorMode.system).toList(),
      autoStart: false,
      autoStartLaunchHidden: false,
      showInContextMenu: false,
      softwareRendering: false,
      onChangeTheme: (_, _) {},
      onChangeColorMode: (_, _) {},
      onTapLanguage: (_) {},
      onToggleAutoStart: (_) {},
      onToggleAutoStartLaunchHidden: (_) {},
      onToggleShowInContextMenu: (_) {},
      onToggleSoftwareRendering: (_) {},
      onTapRestartServer: (_) {},
      onTapStartServer: (_) {},
      onTapStopServer: () {},
      onTapAdvanced: (advanced) => redux.dispatch(SetAdvancedAction(advanced)),
    );
  }

  @override
  get initialAction => null;
}

Future<void> _pumpSettingsTab(WidgetTester tester, {required Size size}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final persistence = _FakePersistenceService();

  await tester.pumpWidget(
    RefenaScope(
      overrides: [
        persistenceProvider.overrideWithValue(persistence),
        favoritesProvider.overrideWithNotifier((ref) => FavoritesService(persistence)),
        nearbyDevicesProvider.overrideWithNotifier(
          (ref) => NearbyDevicesService(
            isolateController: _FakeIsolateController(),
            favoriteService: FavoritesService(persistence),
            discoveryLogs: DiscoveryLogger(),
          ),
        ),
        settingsProvider.overrideWithNotifier((ref) => _FakeSettingsService(persistence)),
        settingsTabControllerProvider.overrideWithNotifier((ref) => _TestSettingsTabController(persistence)),
        channelsProvider.overrideWithNotifier((ref) => ChannelsService(persistence, ref)),
        channelMessagesProvider.overrideWithNotifier((ref) => ChannelMessagesService(persistence)),
        syncClipboardOnResumeProvider.overrideWithNotifier((ref) => SyncClipboardOnResumeNotifier(persistence)),
        trustedLanClipboardProvider.overrideWithNotifier((ref) => TrustedLanClipboardNotifier(persistence)),
        clipboardQuickPushNotificationProvider.overrideWithNotifier((ref) => ClipboardQuickPushNotificationNotifier(persistence)),
        shizukuBackgroundClipboardProvider.overrideWithNotifier((ref) => ShizukuBackgroundClipboardNotifier(persistence)),
        serverProfilesProvider.overrideWithNotifier((ref) => ServerProfilesNotifier(persistence, ref)),
        tvProvider.overrideWithValue(false),
        versionProvider.overrideWithFuture((ref) async => VersionData(version: '1.20.0', buildNumber: '68')),
      ],
      child: TranslationProvider(
        child: const MaterialApp(
          home: Scaffold(body: SettingsTab()),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(() async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
  });

  testWidgets('mobile viewport shows collapsed groups and expands clipboard and transfer inline', (tester) async {
    await _pumpSettingsTab(tester, size: const Size(390, 844));

    expect(find.text('外观与通用'), findsOneWidget);
    expect(find.text('文件接收与发送'), findsOneWidget);
    expect(find.text('剪贴板同步'), findsOneWidget);
    expect(find.text('网络与设备'), findsOneWidget);
    expect(find.text('公网频道与服务'), findsOneWidget);
    expect(find.text('关于与更新'), findsOneWidget);
    expect(find.text('全部展开'), findsOneWidget);

    await tester.tap(find.text('外观与通用'));
    await tester.pumpAndSettle();

    expect(find.text('浅色'), findsOneWidget);
    expect(find.text('深色'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('剪贴板同步'));
    await tester.pumpAndSettle();

    expect(find.text('打开 / 切回应用时自动同步'), findsOneWidget);
    expect(find.text('自动写入收到的剪贴板'), findsOneWidget);
    expect(find.text('立即推送本机剪贴板'), findsOneWidget);
    expect(find.text('更多与后台同步方式（进阶）'), findsOneWidget);
    expect(find.text('持续定时监听剪贴板（每 1.2 秒）'), findsNothing);

    await tester.ensureVisible(find.text('更多与后台同步方式（进阶）'));
    await tester.tap(find.text('更多与后台同步方式（进阶）'));
    await tester.pumpAndSettle();

    expect(find.text('持续定时监听剪贴板（每 1.2 秒）'), findsOneWidget);

    await tester.ensureVisible(find.text('文件接收与发送'));
    await tester.tap(find.text('文件接收与发送'));
    await tester.pumpAndSettle();

    expect(find.text('更改目录'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('desktop viewport toggles all groups with expand all and collapse all', (tester) async {
    await _pumpSettingsTab(tester, size: const Size(1000, 800));

    expect(find.text('全部展开'), findsOneWidget);
    await tester.tap(find.text('全部展开'));
    await tester.pumpAndSettle();

    expect(find.text('全部收起'), findsOneWidget);
    expect(find.text('打开 / 切回应用时自动同步'), findsOneWidget);
    expect(find.text('更改目录'), findsOneWidget);
    expect(find.text('检查更新'), findsOneWidget);

    await tester.tap(find.text('全部收起'));
    await tester.pumpAndSettle();

    expect(find.text('全部展开'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('advanced settings switch expands and collapses items directly beneath it', (tester) async {
    await _pumpSettingsTab(tester, size: const Size(1000, 800));

    final advancedCrossFade = find.descendant(
      of: find.ancestor(
        of: find.text(t.settingsTab.advancedSettings),
        matching: find.byType(Card),
      ),
      matching: find.byType(AnimatedCrossFade),
    );

    expect(tester.widget<AnimatedCrossFade>(advancedCrossFade).crossFadeState, CrossFadeState.showFirst);

    final advancedTile = find.text(t.settingsTab.advancedSettings);
    await tester.ensureVisible(advancedTile);
    await tester.tap(advancedTile);
    await tester.pumpAndSettle();

    expect(tester.widget<AnimatedCrossFade>(advancedCrossFade).crossFadeState, CrossFadeState.showSecond);
    expect(find.text('高级网络选项'), findsOneWidget);
    expect(find.text('高级传输选项'), findsOneWidget);
    expect(find.text(t.settingsTab.network.port), findsOneWidget);
    expect(find.text(t.settingsTab.receive.verifyChecksums), findsOneWidget);

    await tester.ensureVisible(advancedTile);
    await tester.tap(advancedTile);
    await tester.pumpAndSettle();

    expect(tester.widget<AnimatedCrossFade>(advancedCrossFade).crossFadeState, CrossFadeState.showFirst);
    expect(tester.takeException(), isNull);
  });
}
