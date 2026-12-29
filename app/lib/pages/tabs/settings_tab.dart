import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:localsend_app/config/theme.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/persistence/color_mode.dart';
import 'package:localsend_app/pages/about/about_page.dart';
import 'package:localsend_app/pages/changelog_page.dart';
import 'package:localsend_app/pages/home_page.dart';
import 'package:localsend_app/pages/home_page_controller.dart';
import 'package:localsend_app/pages/privacy_policy_page.dart';
import 'package:localsend_app/pages/server_profiles_page.dart';
import 'package:localsend_app/pages/server_setup_guide_page.dart';
import 'package:localsend_app/pages/settings/network_interfaces_page.dart';
import 'package:localsend_app/pages/tabs/settings_tab_controller.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/network/background_receive_provider.dart';
import 'package:localsend_app/provider/network/server/server_provider.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/provider/server_profiles_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/provider/tv_provider.dart';
import 'package:localsend_app/provider/version_provider.dart';
import 'package:localsend_app/util/alias_generator.dart';
import 'package:localsend_app/util/device_type_ext.dart';
import 'package:localsend_app/util/i18n.dart';
import 'package:localsend_app/util/native/device_info_helper.dart';
import 'package:localsend_app/util/native/macos_channel.dart';
import 'package:localsend_app/util/native/open_folder_action.dart';
import 'package:localsend_app/util/native/pick_directory_path.dart';
import 'package:localsend_app/util/native/platform_check.dart';
import 'package:localsend_app/util/update_checker.dart';
import 'package:localsend_app/widget/background_receive_settings_content.dart';
import 'package:localsend_app/widget/clipboard_sync_settings_content.dart';
import 'package:localsend_app/widget/dialogs/encryption_disabled_notice.dart';
import 'package:localsend_app/widget/dialogs/pin_dialog.dart';
import 'package:localsend_app/widget/dialogs/quick_save_from_favorites_notice.dart';
import 'package:localsend_app/widget/dialogs/quick_save_notice.dart';
import 'package:localsend_app/widget/dialogs/text_field_tv.dart';
import 'package:localsend_app/widget/local_send_logo.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_app/widget/rmsend_ui.dart';
import 'package:localsend_app/widget/tv_focus_ring.dart';
import 'package:localsend_isolates/constants.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/util/content_uri_helper.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';
import 'package:url_launcher/url_launcher.dart';

enum _SettingsGroup {
  general,
  transfer,
  clipboard,
  backgroundReceive,
  network,
  channels,
  about,
}

class SettingsTab extends StatefulWidget {
  const SettingsTab();

  @override
  State<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends State<SettingsTab> {
  final Set<_SettingsGroup> _expandedGroups = {};

  void _toggleGroup(_SettingsGroup group) {
    setState(() {
      if (!_expandedGroups.remove(group)) {
        _expandedGroups.add(group);
      }
    });
  }

  void _toggleAll() {
    setState(() {
      if (_expandedGroups.length == _SettingsGroup.values.length) {
        _expandedGroups.clear();
      } else {
        _expandedGroups.addAll(_SettingsGroup.values);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return ViewModelBuilder(
      provider: (ref) => settingsTabControllerProvider,
      builder: (context, vm) {
        final ref = context.ref;
        final theme = Theme.of(context);
        final colorScheme = theme.colorScheme;
        final isDark = theme.brightness == Brightness.dark;
        final msgState = ref.watch(channelMessagesProvider);
        final syncOnResume = ref.watch(syncClipboardOnResumeProvider);
        final channels = ref.watch(channelsProvider);
        final backgroundReceive = checkPlatform([TargetPlatform.android]) ? ref.watch(backgroundReceiveProvider) : null;
        final backgroundStatus = backgroundReceive?.status;
        final backgroundLabel = switch (backgroundStatus) {
          BackgroundReceiveStatus.checking => '检查中',
          BackgroundReceiveStatus.permissionRequired => '需要通知权限',
          BackgroundReceiveStatus.starting => '启动中',
          BackgroundReceiveStatus.running => '后台接收中',
          BackgroundReceiveStatus.degraded => '已降级',
          BackgroundReceiveStatus.error => '启动失败',
          _ => '未开启',
        };
        final backgroundBadgeColor = switch (backgroundStatus) {
          BackgroundReceiveStatus.running => Colors.teal,
          BackgroundReceiveStatus.permissionRequired || BackgroundReceiveStatus.degraded => Colors.orange,
          BackgroundReceiveStatus.error => colorScheme.error,
          _ => Colors.blueGrey,
        };
        final backgroundSummary = switch (backgroundStatus) {
          BackgroundReceiveStatus.running => '已连接 ${backgroundReceive!.connectedChannelCount} 个频道 · 通知已保留',
          BackgroundReceiveStatus.permissionRequired => '需要通知权限',
          BackgroundReceiveStatus.starting => '正在启动后台服务…',
          BackgroundReceiveStatus.degraded => backgroundReceive?.warningText ?? '已降级',
          BackgroundReceiveStatus.error => backgroundReceive?.errorMessage ?? '启动失败',
          BackgroundReceiveStatus.checking => '正在检查权限…',
          _ => '未开启',
        };
        final serverProfiles = ref.watch(serverProfilesProvider);
        final versionAsync = ref.watch(versionProvider);
        final allExpanded = _expandedGroups.length == _SettingsGroup.values.length;

        final needsRestart =
            vm.serverState != null &&
            (vm.serverState!.alias != vm.settings.alias || vm.serverState!.port != vm.settings.port || vm.serverState!.https != vm.settings.https);
        final clipboardActive = syncOnResume || msgState.autoClipboardSyncEnabled || msgState.autoCopyIncomingClipboard;
        final advancedNeedsRestart =
            vm.serverState != null && (vm.serverState!.port != vm.settings.port || vm.serverState!.https != vm.settings.https);
        final desktopAdvancedItems = checkPlatformIsDesktop()
            ? <Widget>[
                if (checkPlatformIsNotWaylandDesktop())
                  _SwitchSettingRow(
                    label: defaultTargetPlatform == TargetPlatform.windows
                        ? t.settingsTab.general.saveWindowPlacementWindows
                        : t.settingsTab.general.saveWindowPlacement,
                    value: vm.settings.saveWindowPlacement,
                    onChanged: (b) async {
                      await ref.notifier(settingsProvider).setSaveWindowPlacement(b);
                    },
                  ),
                if (checkPlatform([TargetPlatform.windows]))
                  _SwitchSettingRow(
                    label: t.settingsTab.general.showInContextMenu,
                    value: vm.showInContextMenu,
                    onChanged: (_) => vm.onToggleShowInContextMenu(context),
                  ),
                if (checkPlatform([TargetPlatform.linux]))
                  _SwitchSettingRow(
                    label: t.settingsTab.general.softwareRendering,
                    description: t.settingsTab.general.softwareRenderingDescription,
                    value: vm.softwareRendering,
                    onChanged: (_) => vm.onToggleSoftwareRendering(context),
                  ),
              ]
            : const <Widget>[];

        return LayoutBuilder(
          builder: (context, constraints) {
            final isCompact = constraints.maxWidth < 520;

            return ResponsiveListView(
              padding: isCompact ? const EdgeInsets.fromLTRB(12, 16, 12, 88) : const EdgeInsets.fromLTRB(15, 32, 15, 80),
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 0, 14),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          t.settingsTab.title,
                          style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold),
                        ),
                      ),
                      TextButton.icon(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        ),
                        onPressed: _toggleAll,
                        icon: Icon(allExpanded ? Icons.unfold_less : Icons.unfold_more, size: 18),
                        label: Text(allExpanded ? '全部收起' : '全部展开'),
                      ),
                    ],
                  ),
                ),
                _CollapsibleSettingsSection(
                  icon: Icons.palette_outlined,
                  title: '外观与通用',
                  summary:
                      '${vm.settings.theme.humanName} · ${vm.settings.colorMode.humanName} · ${vm.settings.locale?.getLocaleName() ?? t.settingsTab.general.languageOptions.system}',
                  expanded: _expandedGroups.contains(_SettingsGroup.general),
                  onToggle: () => _toggleGroup(_SettingsGroup.general),
                  children: _withDividers([
                    _SegmentedSettingRow<ThemeMode>(
                      label: t.settingsTab.general.brightness,
                      isCompact: isCompact,
                      selected: vm.settings.theme,
                      onChanged: (themeMode) => vm.onChangeTheme(context, themeMode),
                      items: vm.themeModes.map((themeMode) {
                        return RmsendSegmentItem<ThemeMode>(
                          value: themeMode,
                          label: themeMode.humanName,
                          icon: isCompact ? null : themeMode.icon,
                        );
                      }).toList(),
                    ),
                    _DropdownSettingRow<ColorMode>(
                      label: t.settingsTab.general.color,
                      isCompact: isCompact,
                      value: vm.settings.colorMode,
                      items: vm.colorModes.map((colorMode) {
                        final swatch = colorMode.swatchColor(colorScheme, vm.settings.customColor);
                        return DropdownMenuItem<ColorMode>(
                          value: colorMode,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 12,
                                height: 12,
                                decoration: BoxDecoration(
                                  color: swatch,
                                  shape: BoxShape.circle,
                                  border: Border.all(color: colorScheme.outlineVariant.withValues(alpha: 0.8)),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Flexible(child: Text(colorMode.humanName, overflow: TextOverflow.ellipsis)),
                            ],
                          ),
                        );
                      }).toList(),
                      onChanged: (colorMode) => vm.onChangeColorMode(context, colorMode),
                    ),
                    _NavigationSettingRow(
                      label: t.settingsTab.general.language,
                      valueText: vm.settings.locale?.getLocaleName() ?? t.settingsTab.general.languageOptions.system,
                      onTap: () => vm.onTapLanguage(context),
                    ),
                    if (checkPlatformIsDesktop()) ...[
                      _SwitchSettingRow(
                        label: t.settingsTab.general.alwaysOnTop,
                        value: checkPlatformIsNotWaylandDesktop() && vm.settings.alwaysOnTop,
                        description: checkPlatformIsNotWaylandDesktop() ? null : t.settingsTab.general.alwaysOnTopUnavailable,
                        onChanged: checkPlatformIsNotWaylandDesktop()
                            ? (b) async {
                                await ref.notifier(settingsProvider).setAlwaysOnTop(b);
                              }
                            : null,
                      ),
                      if (checkPlatformHasTray())
                        _SwitchSettingRow(
                          label: t.settingsTab.general.minimizeToTray,
                          value: vm.settings.minimizeToTray,
                          onChanged: (b) async {
                            await ref.notifier(settingsProvider).setMinimizeToTray(b);
                          },
                        ),
                      _SwitchSettingRow(
                        label: t.settingsTab.general.launchAtStartup,
                        value: vm.autoStart,
                        onChanged: (_) => vm.onToggleAutoStart(context),
                      ),
                      if (vm.autoStart)
                        _SwitchSettingRow(
                          label: t.settingsTab.general.launchMinimized,
                          value: vm.autoStartLaunchHidden,
                          onChanged: (_) => vm.onToggleAutoStartLaunchHidden(context),
                        ),
                    ],
                    _SwitchSettingRow(
                      label: t.settingsTab.general.animations,
                      value: vm.settings.enableAnimations,
                      onChanged: (b) async {
                        await ref.notifier(settingsProvider).setEnableAnimations(b);
                      },
                    ),
                  ]),
                ),
                _CollapsibleSettingsSection(
                  icon: Icons.folder_outlined,
                  title: '文件接收与发送',
                  summary:
                      '${_formatDestinationShort(vm.settings.destination)} · 快速保存${vm.settings.quickSave
                          ? "已开"
                          : vm.settings.quickSaveFromFavorites
                          ? "仅收藏"
                          : "已关"}',
                  expanded: _expandedGroups.contains(_SettingsGroup.transfer),
                  onToggle: () => _toggleGroup(_SettingsGroup.transfer),
                  children: _withDividers([
                    if (checkPlatformWithFileSystem())
                      _DestinationEntry(
                        label: t.settingsTab.receive.destination,
                        destination: vm.settings.destination,
                        isCompact: isCompact,
                        onPick: () async {
                          final directory = await pickDirectoryPath();
                          if (directory != null) {
                            if (defaultTargetPlatform == TargetPlatform.macOS) {
                              await persistDestinationFolderAccess(directory);
                            }
                            await ref.notifier(settingsProvider).setDestination(directory);
                          }
                        },
                        onReset: () async {
                          await ref.notifier(settingsProvider).setDestination(null);
                          if (defaultTargetPlatform == TargetPlatform.macOS) {
                            await removeExistingDestinationAccess();
                          }
                        },
                        onOpen: () => openDownloadFolderWithFeedback(context, destination: vm.settings.destination),
                      ),
                    _SwitchSettingRow(
                      label: t.settingsTab.receive.quickSave,
                      value: vm.settings.quickSave,
                      onChanged: (b) async {
                        final old = vm.settings.quickSave;
                        await ref.notifier(settingsProvider).setQuickSave(b);
                        if (b) {
                          await ref.notifier(settingsProvider).setQuickSaveFromFavorites(false);
                        }
                        if (!old && b && context.mounted) {
                          await QuickSaveNotice.open(context);
                        }
                      },
                    ),
                    _SwitchSettingRow(
                      label: t.settingsTab.receive.quickSaveFromFavorites,
                      value: vm.settings.quickSaveFromFavorites,
                      onChanged: (b) async {
                        final old = vm.settings.quickSaveFromFavorites;
                        await ref.notifier(settingsProvider).setQuickSaveFromFavorites(b);
                        if (b) {
                          await ref.notifier(settingsProvider).setQuickSave(false);
                        }
                        if (!old && b && context.mounted) {
                          await QuickSaveFromFavoritesNotice.open(context);
                        }
                      },
                    ),
                    _SwitchSettingRow(
                      label: t.settingsTab.receive.requirePin,
                      value: vm.settings.receivePin != null,
                      onChanged: (b) async {
                        final currentPIN = vm.settings.receivePin;
                        if (currentPIN != null) {
                          await ref.notifier(settingsProvider).setReceivePin(null);
                        } else {
                          final String? newPin = await showDialog<String>(
                            context: context,
                            builder: (_) => const PinDialog(
                              obscureText: false,
                              generateRandom: false,
                            ),
                          );

                          if (newPin != null && newPin.isNotEmpty) {
                            await ref.notifier(settingsProvider).setReceivePin(newPin);
                          }
                        }

                        // The pin is enforced by the Rust server, so it needs a restart.
                        if (ref.read(serverProvider) != null) {
                          await ref.notifier(serverProvider).restartServerFromSettings();
                        }
                      },
                    ),
                    if (checkPlatformWithGallery())
                      _SwitchSettingRow(
                        label: t.settingsTab.receive.saveToGallery,
                        value: vm.settings.saveToGallery,
                        onChanged: (b) async {
                          await ref.notifier(settingsProvider).setSaveToGallery(b);
                        },
                      ),
                    _SwitchSettingRow(
                      label: t.settingsTab.receive.autoFinish,
                      value: vm.settings.autoFinish,
                      onChanged: (b) async {
                        await ref.notifier(settingsProvider).setAutoFinish(b);
                      },
                    ),
                    _SwitchSettingRow(
                      label: t.settingsTab.receive.saveToHistory,
                      value: vm.settings.saveToHistory,
                      onChanged: (b) async {
                        await ref.notifier(settingsProvider).setSaveToHistory(b);
                      },
                    ),
                  ]),
                ),
                _CollapsibleSettingsSection(
                  icon: Icons.content_paste_go_outlined,
                  title: '剪贴板同步',
                  summary: '切回同步${syncOnResume ? "已开" : "已关"} · 定时监听${msgState.autoClipboardSyncEnabled ? "已开" : "已关"}',
                  badge: clipboardActive ? const RmsendStatusPill(label: '已开启', color: Colors.teal) : null,
                  expanded: _expandedGroups.contains(_SettingsGroup.clipboard),
                  onToggle: () => _toggleGroup(_SettingsGroup.clipboard),
                  children: const [
                    ClipboardSyncSettingsContent(
                      showTitle: false,
                      padding: EdgeInsets.fromLTRB(16, 12, 16, 14),
                    ),
                  ],
                ),
                if (backgroundReceive != null)
                  _CollapsibleSettingsSection(
                    icon: Icons.notifications_active_outlined,
                    title: '后台接收',
                    summary: backgroundSummary,
                    badge: backgroundStatus == BackgroundReceiveStatus.disabled
                        ? null
                        : RmsendStatusPill(
                            label: backgroundLabel,
                            color: backgroundBadgeColor,
                            showDot: backgroundStatus == BackgroundReceiveStatus.running,
                          ),
                    expanded: _expandedGroups.contains(_SettingsGroup.backgroundReceive),
                    onToggle: () => _toggleGroup(_SettingsGroup.backgroundReceive),
                    children: const [
                      BackgroundReceiveSettingsContent(padding: EdgeInsets.fromLTRB(16, 12, 16, 16)),
                    ],
                  ),
                _CollapsibleSettingsSection(
                  icon: Icons.wifi_tethering_outlined,
                  title: '网络与设备',
                  summary: '${vm.settings.alias} · ${vm.serverState == null ? t.general.offline : "在线 · 端口 ${vm.settings.port}"}',
                  badge: needsRestart
                      ? RmsendStatusPill(label: '需重启', color: colorScheme.warning)
                      : vm.serverState == null
                      ? RmsendStatusPill(label: t.general.offline, color: colorScheme.error)
                      : null,
                  expanded: _expandedGroups.contains(_SettingsGroup.network),
                  onToggle: () => _toggleGroup(_SettingsGroup.network),
                  children: _withDividers([
                    if (needsRestart)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                        color: colorScheme.warning.withValues(alpha: isDark ? 0.14 : 0.08),
                        child: Row(
                          children: [
                            Icon(Icons.info_outline_rounded, size: 18, color: colorScheme.warning),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                t.settingsTab.network.needRestart,
                                style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.warning),
                              ),
                            ),
                          ],
                        ),
                      ),
                    _ServerControlRow(
                      isRunning: vm.serverState != null,
                      port: vm.serverState?.port,
                      isCompact: isCompact,
                      onStart: () => vm.onTapStartServer(context),
                      onRestart: () => vm.onTapRestartServer(context),
                      onStop: vm.onTapStopServer,
                    ),
                    _AliasSettingRow(
                      label: t.settingsTab.network.alias,
                      controller: vm.aliasController,
                      onSubmitted: (confirmedAlias) async {
                        final alias = confirmedAlias.trim();
                        vm.aliasController.text = alias;
                        await ref.notifier(settingsProvider).setAlias(alias);
                      },
                    ),
                  ]),
                ),
                _CollapsibleSettingsSection(
                  icon: Icons.cloud_outlined,
                  title: '公网频道与服务',
                  summary: '已配置 ${channels.length} 个频道 · ${serverProfiles.length} 台服务器',
                  expanded: _expandedGroups.contains(_SettingsGroup.channels),
                  onToggle: () => _toggleGroup(_SettingsGroup.channels),
                  children: _withDividers([
                    _NavigationSettingRow(
                      label: '公网频道',
                      valueText: '${channels.length} 个频道',
                      onTap: () {
                        ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.channels));
                      },
                    ),
                    _NavigationSettingRow(
                      label: '服务器管理',
                      description: '管理自建信令服务器、测试连接与加密备份复原',
                      valueText: '${serverProfiles.length} 台服务器',
                      onTap: () async {
                        await context.push(() => const ServerProfilesPage());
                      },
                    ),
                    _NavigationSettingRow(
                      label: '自建服务器教程与 AI 提示词',
                      description: '手动部署步骤与 AI 一键配置提示词',
                      onTap: () async {
                        await context.push(() => const ServerSetupGuidePage());
                      },
                    ),
                  ]),
                ),
                _CollapsibleSettingsSection(
                  icon: Icons.info_outline,
                  title: '关于与更新',
                  summary: versionAsync.maybeWhen(
                    data: (v) => 'v${v.version} · 检查更新 · 隐私政策',
                    orElse: () => '检查更新 · 隐私政策',
                  ),
                  expanded: _expandedGroups.contains(_SettingsGroup.about),
                  onToggle: () => _toggleGroup(_SettingsGroup.about),
                  children: _withDividers([
                    _NavigationSettingRow(
                      label: '关于',
                      onTap: () async {
                        await context.push(() => const AboutPage());
                      },
                    ),
                    _NavigationSettingRow(
                      label: '检查更新',
                      valueText: versionAsync.maybeWhen(
                        data: (v) => '当前 v${v.version}',
                        orElse: () => null,
                      ),
                      onTap: () {
                        unawaited(showUpdateCheckDialog(context, ref));
                      },
                    ),
                    _NavigationSettingRow(
                      label: t.settingsTab.other.privacyPolicy,
                      onTap: () async {
                        await context.push(() => const PrivacyPolicyPage());
                      },
                    ),
                    _NavigationSettingRow(
                      label: t.changelogPage.title,
                      onTap: () async {
                        await context.push(() => const ChangelogPage());
                      },
                    ),
                    if (checkPlatform([TargetPlatform.iOS, TargetPlatform.macOS]))
                      _NavigationSettingRow(
                        label: t.settingsTab.other.termsOfUse,
                        onTap: () async {
                          await launchUrl(
                            Uri.parse('https://www.apple.com/legal/internet-services/itunes/dev/stdeula/'),
                            mode: LaunchMode.externalApplication,
                          );
                        },
                      ),
                  ]),
                ),
                _AdvancedSettingsSection(
                  expanded: vm.advanced,
                  needsRestart: advancedNeedsRestart,
                  onToggle: (b) async {
                    vm.onTapAdvanced(b);
                    await ref.notifier(settingsProvider).setAdvancedSettingsEnabled(b);
                  },
                  children: _withDividers([
                    if (advancedNeedsRestart)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                        color: colorScheme.warning.withValues(alpha: isDark ? 0.14 : 0.08),
                        child: Row(
                          children: [
                            Icon(Icons.info_outline_rounded, size: 18, color: colorScheme.warning),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                t.settingsTab.network.needRestart,
                                style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.warning),
                              ),
                            ),
                            const SizedBox(width: 8),
                            FilledButton.tonal(
                              style: FilledButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                              ),
                              onPressed: () => vm.onTapRestartServer(context),
                              child: Text(t.general.restart),
                            ),
                          ],
                        ),
                      ),
                    const _SubGroupHeader(label: '高级网络选项'),
                    _DropdownSettingRow<DeviceType>(
                      label: t.settingsTab.network.deviceType,
                      isCompact: isCompact,
                      value: vm.deviceInfo.deviceType,
                      items: DeviceType.values.map((type) {
                        return DropdownMenuItem<DeviceType>(
                          value: type,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(type.icon, size: 18),
                              const SizedBox(width: 8),
                              Text(type.name),
                            ],
                          ),
                        );
                      }).toList(),
                      onChanged: (type) async {
                        await ref.notifier(settingsProvider).setDeviceType(type);
                      },
                    ),
                    _TextInputSettingRow(
                      label: t.settingsTab.network.deviceModel,
                      controller: vm.deviceModelController,
                      isCompact: isCompact,
                      onChanged: (s) async {
                        await ref.notifier(settingsProvider).setDeviceModel(s);
                      },
                    ),
                    _TextInputSettingRow(
                      label: t.settingsTab.network.port,
                      controller: vm.portController,
                      isCompact: isCompact,
                      warningText: vm.settings.port != defaultPort ? t.settingsTab.network.portWarning(defaultPort: defaultPort) : null,
                      onChanged: (s) async {
                        final port = int.tryParse(s);
                        if (port != null) {
                          await ref.notifier(settingsProvider).setPort(port);
                        }
                      },
                    ),
                    _NavigationSettingRow(
                      label: t.settingsTab.network.network,
                      valueText: switch (vm.settings.networkWhitelist != null || vm.settings.networkBlacklist != null) {
                        true => t.settingsTab.network.networkOptions.filtered,
                        false => t.settingsTab.network.networkOptions.all,
                      },
                      onTap: () async {
                        await context.push(() => const NetworkInterfacesPage());
                      },
                    ),
                    _TextInputSettingRow(
                      label: t.settingsTab.network.discoveryTimeout,
                      controller: vm.timeoutController,
                      isCompact: isCompact,
                      onChanged: (s) async {
                        final timeout = int.tryParse(s);
                        if (timeout != null) {
                          await ref.notifier(settingsProvider).setDiscoveryTimeout(timeout);
                        }
                      },
                    ),
                    _SwitchSettingRow(
                      label: t.settingsTab.network.encryption,
                      value: vm.settings.https,
                      onChanged: (b) async {
                        final old = vm.settings.https;
                        await ref.notifier(settingsProvider).setHttps(b);
                        if (old && !b && context.mounted) {
                          await EncryptionDisabledNotice.open(context);
                        }
                      },
                    ),
                    _TextInputSettingRow(
                      label: t.settingsTab.network.multicastGroup,
                      controller: vm.multicastController,
                      isCompact: isCompact,
                      warningText: vm.settings.multicastGroup != defaultMulticastGroup
                          ? t.settingsTab.network.multicastGroupWarning(defaultMulticast: defaultMulticastGroup)
                          : null,
                      onChanged: (s) async {
                        await ref.notifier(settingsProvider).setMulticastGroup(s);
                      },
                    ),
                    const _SubGroupHeader(label: '高级传输选项'),
                    _SwitchSettingRow(
                      label: t.settingsTab.receive.verifyChecksums,
                      value: vm.settings.verifyChecksums,
                      onChanged: (b) async {
                        await ref.notifier(settingsProvider).setVerifyChecksums(b);

                        // The checksums are verified by the Rust server, so it needs a restart.
                        if (ref.read(serverProvider) != null) {
                          await ref.notifier(serverProvider).restartServerFromSettings();
                        }
                      },
                    ),
                    _SwitchSettingRow(
                      label: t.settingsTab.send.shareViaLinkAutoAccept,
                      value: vm.settings.shareViaLinkAutoAccept,
                      onChanged: (b) async {
                        await ref.notifier(settingsProvider).setShareViaLinkAutoAccept(b);
                      },
                    ),
                    _SwitchSettingRow(
                      label: t.settingsTab.send.createChecksums,
                      value: vm.settings.createChecksums,
                      onChanged: (b) async {
                        await ref.notifier(settingsProvider).setCreateChecksums(b);
                      },
                    ),
                    if (desktopAdvancedItems.isNotEmpty) ...[
                      const _SubGroupHeader(label: '高级系统选项'),
                      ...desktopAdvancedItems,
                    ],
                  ]),
                ),
                const SizedBox(height: 8),
                const LocalSendLogo(withText: true),
                const SizedBox(height: 5),
                versionAsync.maybeWhen(
                  data: (version) => Text(
                    'Version: ${version.combinedString}',
                    textAlign: TextAlign.center,
                  ),
                  orElse: () => const SizedBox.shrink(),
                ),
                Text(
                  'Rmsend · 基于 LocalSend (© ${DateTime.now().year} Tien Nam Do)',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                ),
                const SizedBox(height: 16),
              ],
            );
          },
        );
      },
    );
  }
}

Color _settingsCardColor(ColorScheme colorScheme) {
  if (colorScheme.brightness == Brightness.dark && colorScheme.surface == Colors.black) {
    return colorScheme.secondaryContainer.withValues(alpha: 0.28);
  }
  return colorScheme.surfaceContainerLow;
}

List<Widget> _withDividers(List<Widget> items) {
  final result = <Widget>[];
  for (var i = 0; i < items.length; i++) {
    final current = items[i];
    if (i > 0) {
      final previous = items[i - 1];
      if (previous is! _SubGroupHeader && current is! _SubGroupHeader) {
        result.add(const _RowDivider());
      }
    }
    result.add(current);
  }
  return result;
}

class _RowDivider extends StatelessWidget {
  const _RowDivider();

  @override
  Widget build(BuildContext context) {
    return Divider(
      height: 1,
      indent: 16,
      endIndent: 16,
      color: Theme.of(context).colorScheme.outlineVariant.withValues(alpha: 0.4),
    );
  }
}

class _CollapsibleSettingsSection extends StatelessWidget {
  final IconData icon;
  final String title;
  final String summary;
  final Widget? badge;
  final bool expanded;
  final VoidCallback onToggle;
  final List<Widget> children;

  const _CollapsibleSettingsSection({
    required this.icon,
    required this.title,
    required this.summary,
    required this.expanded,
    required this.onToggle,
    required this.children,
    this.badge,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    const borderRadius = BorderRadius.all(Radius.circular(16));
    final isTv = context.watch(tvProvider);
    final borderColor = expanded
        ? colorScheme.primary.withValues(alpha: isDark ? 0.45 : 0.35)
        : colorScheme.outlineVariant.withValues(alpha: isDark ? 0.35 : 0.6);

    Widget headerContent = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 64),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: colorScheme.primary.withValues(alpha: isDark ? 0.2 : 0.12),
                borderRadius: BorderRadius.circular(11),
              ),
              child: Icon(icon, color: colorScheme.primary, size: 20),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    summary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
            if (badge != null) ...[
              const SizedBox(width: 8),
              badge!,
            ],
            const SizedBox(width: 4),
            AnimatedRotation(
              turns: expanded ? 0.5 : 0.0,
              duration: const Duration(milliseconds: 180),
              child: Icon(Icons.keyboard_arrow_down_rounded, color: colorScheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );

    if (isTv) {
      headerContent = TvFocusRing(
        shape: const RoundedRectangleBorder(borderRadius: borderRadius),
        child: headerContent,
      );
    }

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      elevation: 0,
      color: _settingsCardColor(colorScheme),
      shape: RoundedRectangleBorder(
        borderRadius: borderRadius,
        side: BorderSide(color: borderColor),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: onToggle,
            borderRadius: borderRadius,
            child: headerContent,
          ),
          AnimatedCrossFade(
            crossFadeState: expanded ? CrossFadeState.showSecond : CrossFadeState.showFirst,
            duration: const Duration(milliseconds: 200),
            firstChild: const SizedBox.shrink(),
            secondChild: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Divider(height: 1, color: colorScheme.outlineVariant.withValues(alpha: 0.45)),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: children,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _AdvancedSettingsSection extends StatelessWidget {
  final bool expanded;
  final bool needsRestart;
  final ValueChanged<bool> onToggle;
  final List<Widget> children;

  const _AdvancedSettingsSection({
    required this.expanded,
    required this.needsRestart,
    required this.onToggle,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    const borderRadius = BorderRadius.all(Radius.circular(16));
    final isTv = context.watch(tvProvider);
    final borderColor = expanded
        ? colorScheme.primary.withValues(alpha: isDark ? 0.45 : 0.35)
        : colorScheme.outlineVariant.withValues(alpha: isDark ? 0.35 : 0.6);

    Widget headerContent = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 64),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: colorScheme.primary.withValues(alpha: isDark ? 0.2 : 0.12),
                borderRadius: BorderRadius.circular(11),
              ),
              child: Icon(Icons.tune_outlined, color: colorScheme.primary, size: 20),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    t.settingsTab.advancedSettings,
                    style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    expanded ? '已展开 · 网络、传输与系统高级项' : '开启后在下方展开网络、传输与系统高级项',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
            if (needsRestart) ...[
              const SizedBox(width: 8),
              RmsendStatusPill(label: '需重启', color: colorScheme.warning),
            ],
            const SizedBox(width: 8),
            ExcludeFocus(
              child: Switch(
                value: expanded,
                onChanged: onToggle,
              ),
            ),
          ],
        ),
      ),
    );

    if (isTv) {
      headerContent = TvFocusRing(
        shape: const RoundedRectangleBorder(borderRadius: borderRadius),
        child: headerContent,
      );
    }

    return Card(
      margin: const EdgeInsets.only(top: 4, bottom: 20),
      elevation: 0,
      color: _settingsCardColor(colorScheme),
      shape: RoundedRectangleBorder(
        borderRadius: borderRadius,
        side: BorderSide(color: borderColor),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: () => onToggle(!expanded),
            borderRadius: borderRadius,
            child: headerContent,
          ),
          AnimatedCrossFade(
            crossFadeState: expanded ? CrossFadeState.showSecond : CrossFadeState.showFirst,
            duration: const Duration(milliseconds: 200),
            firstChild: const SizedBox.shrink(),
            secondChild: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Divider(height: 1, color: colorScheme.outlineVariant.withValues(alpha: 0.45)),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: children,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SubGroupHeader extends StatelessWidget {
  final String label;

  const _SubGroupHeader({required this.label});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      color: colorScheme.surfaceContainerHighest.withValues(alpha: 0.35),
      child: Text(
        label,
        style: theme.textTheme.labelMedium?.copyWith(
          color: colorScheme.primary,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _SwitchSettingRow extends StatelessWidget {
  final String label;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final String? description;

  const _SwitchSettingRow({
    required this.label,
    required this.value,
    required this.onChanged,
    this.description,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isTv = context.watch(tvProvider);

    final row = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 36),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w500,
                      color: onChanged == null ? colorScheme.onSurface.withValues(alpha: 0.5) : colorScheme.onSurface,
                    ),
                  ),
                  if (description != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      description!,
                      style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant, height: 1.35),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 12),
            ExcludeFocus(
              child: Switch(
                value: value,
                onChanged: onChanged,
              ),
            ),
          ],
        ),
      ),
    );

    return InkWell(
      onTap: onChanged == null ? null : () => onChanged!(!value),
      child: isTv
          ? TvFocusRing(
              shape: const RoundedRectangleBorder(),
              child: row,
            )
          : row,
    );
  }
}

class _NavigationSettingRow extends StatelessWidget {
  final String label;
  final String? description;
  final String? valueText;
  final VoidCallback onTap;

  const _NavigationSettingRow({
    required this.label,
    required this.onTap,
    this.description,
    this.valueText,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isTv = context.watch(tvProvider);

    final row = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 30),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    style: theme.textTheme.bodyMedium?.copyWith(fontSize: 14.5, fontWeight: FontWeight.w500),
                  ),
                  if (description != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      description!,
                      style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant, height: 1.35),
                    ),
                  ],
                ],
              ),
            ),
            if (valueText != null) ...[
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  valueText!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(color: colorScheme.onSurfaceVariant),
                ),
              ),
            ],
            const SizedBox(width: 6),
            Icon(Icons.chevron_right_rounded, size: 20, color: colorScheme.onSurfaceVariant),
          ],
        ),
      ),
    );

    return InkWell(
      onTap: onTap,
      child: isTv
          ? TvFocusRing(
              shape: const RoundedRectangleBorder(),
              child: row,
            )
          : row,
    );
  }
}

class _SegmentedSettingRow<T> extends StatelessWidget {
  final String label;
  final bool isCompact;
  final T selected;
  final List<RmsendSegmentItem<T>> items;
  final ValueChanged<T> onChanged;

  const _SegmentedSettingRow({
    required this.label,
    required this.isCompact,
    required this.selected,
    required this.items,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final labelText = Text(
      label,
      style: Theme.of(context).textTheme.bodyMedium?.copyWith(fontSize: 14.5, fontWeight: FontWeight.w500),
    );
    final switcher = RmsendSegmentedSwitch<T>(
      items: items,
      selected: selected,
      onChanged: onChanged,
      expand: isCompact,
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: isCompact
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                labelText,
                const SizedBox(height: 10),
                switcher,
              ],
            )
          : Row(
              children: [
                Expanded(child: labelText),
                const SizedBox(width: 12),
                switcher,
              ],
            ),
    );
  }
}

class _DropdownSettingRow<T> extends StatelessWidget {
  final String label;
  final bool isCompact;
  final T value;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T> onChanged;

  const _DropdownSettingRow({
    required this.label,
    required this.isCompact,
    required this.value,
    required this.items,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    const pillRadius = BorderRadius.all(Radius.circular(12));

    final dropdown = TvFocusRing.around(
      shape: const RoundedRectangleBorder(borderRadius: pillRadius),
      child: Container(
        height: 40,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHighest.withValues(alpha: isDark ? 0.55 : 0.65),
          borderRadius: pillRadius,
          border: Border.all(color: colorScheme.outlineVariant.withValues(alpha: 0.5)),
        ),
        child: DropdownButtonHideUnderline(
          child: DropdownButton<T>(
            value: value,
            isExpanded: true,
            isDense: true,
            icon: Icon(Icons.keyboard_arrow_down_rounded, size: 20, color: colorScheme.onSurfaceVariant),
            borderRadius: pillRadius,
            style: theme.textTheme.bodyMedium?.copyWith(color: colorScheme.onSurface),
            items: items,
            onChanged: (next) {
              if (next != null) {
                onChanged(next);
              }
            },
          ),
        ),
      ),
    );

    final labelText = Text(
      label,
      style: theme.textTheme.bodyMedium?.copyWith(fontSize: 14.5, fontWeight: FontWeight.w500),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: isCompact
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                labelText,
                const SizedBox(height: 8),
                dropdown,
              ],
            )
          : Row(
              children: [
                Expanded(child: labelText),
                const SizedBox(width: 12),
                ConstrainedBox(
                  constraints: const BoxConstraints(minWidth: 150, maxWidth: 200),
                  child: dropdown,
                ),
              ],
            ),
    );
  }
}

class _AliasSettingRow extends StatefulWidget {
  final String label;
  final TextEditingController controller;
  final ValueChanged<String> onSubmitted;

  const _AliasSettingRow({
    required this.label,
    required this.controller,
    required this.onSubmitted,
  });

  @override
  State<_AliasSettingRow> createState() => _AliasSettingRowState();
}

class _AliasSettingRowState extends State<_AliasSettingRow> {
  Future<void> _openEditDialog() async {
    final originalText = widget.controller.text;
    final confirmedText = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: Text(widget.label),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.start,
                children: [
                  Tooltip(
                    message: t.settingsTab.network.generateRandomAlias,
                    child: IconButton(
                      onPressed: () {
                        widget.controller.text = generateRandomAlias();
                      },
                      icon: const Icon(Icons.casino),
                    ),
                  ),
                  Tooltip(
                    message: t.settingsTab.network.useSystemName,
                    child: IconButton(
                      onPressed: () async {
                        final systemName = await getDeviceName();
                        if (systemName == null || !dialogContext.mounted) {
                          return;
                        }
                        if (!(ModalRoute.of(dialogContext)?.isCurrent ?? false)) {
                          return;
                        }
                        widget.controller.text = systemName;
                      },
                      icon: const Icon(Icons.desktop_windows_rounded),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: widget.controller,
                textAlign: TextAlign.center,
                autofocus: true,
                onFieldSubmitted: (text) {
                  if (text.trim().isNotEmpty) {
                    dialogContext.pop(text);
                  }
                },
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => dialogContext.pop(),
              child: Text(t.general.cancel),
            ),
            ValueListenableBuilder<TextEditingValue>(
              valueListenable: widget.controller,
              builder: (context, value, child) => FilledButton(
                onPressed: value.text.trim().isNotEmpty ? () => dialogContext.pop(widget.controller.text) : null,
                child: Text(t.general.confirm),
              ),
            ),
          ],
        );
      },
    );
    if (!mounted) {
      return;
    }
    setState(() {
      widget.controller.text = confirmedText ?? originalText;
    });
    if (confirmedText != null) {
      widget.onSubmitted(confirmedText);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isTv = context.watch(tvProvider);

    final row = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 30),
        child: Row(
          children: [
            Expanded(
              child: Text(
                widget.label,
                style: theme.textTheme.bodyMedium?.copyWith(fontSize: 14.5, fontWeight: FontWeight.w500),
              ),
            ),
            const SizedBox(width: 10),
            Flexible(
              child: Text(
                widget.controller.text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(color: colorScheme.onSurfaceVariant),
              ),
            ),
            const SizedBox(width: 8),
            Icon(Icons.edit_outlined, size: 18, color: colorScheme.primary),
          ],
        ),
      ),
    );

    return InkWell(
      onTap: _openEditDialog,
      child: isTv
          ? TvFocusRing(
              shape: const RoundedRectangleBorder(),
              child: row,
            )
          : row,
    );
  }
}

class _ServerControlRow extends StatelessWidget {
  final bool isRunning;
  final int? port;
  final bool isCompact;
  final VoidCallback onStart;
  final VoidCallback onRestart;
  final VoidCallback onStop;

  const _ServerControlRow({
    required this.isRunning,
    required this.port,
    required this.isCompact,
    required this.onStart,
    required this.onRestart,
    required this.onStop,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final statusColor = isRunning ? Colors.teal : colorScheme.error;

    final info = Row(
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(
            color: statusColor,
            shape: BoxShape.circle,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                t.settingsTab.network.server,
                style: theme.textTheme.bodyMedium?.copyWith(fontSize: 14.5, fontWeight: FontWeight.w500),
              ),
              const SizedBox(height: 2),
              Text(
                isRunning ? '运行中 · 端口 ${port ?? ""}' : t.general.offline,
                style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ],
    );

    final controls = Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        if (!isRunning)
          FilledButton.tonalIcon(
            onPressed: onStart,
            icon: const Icon(Icons.play_arrow_rounded, size: 18),
            label: Text(t.general.start),
          )
        else ...[
          FilledButton.tonalIcon(
            onPressed: onRestart,
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: Text(t.general.restart),
          ),
          OutlinedButton.icon(
            onPressed: onStop,
            icon: const Icon(Icons.stop_rounded, size: 18),
            label: Text(t.general.stop),
          ),
        ],
      ],
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: isCompact
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                info,
                const SizedBox(height: 10),
                controls,
              ],
            )
          : Row(
              children: [
                Expanded(child: info),
                const SizedBox(width: 12),
                controls,
              ],
            ),
    );
  }
}

class _DestinationEntry extends StatelessWidget {
  final String label;
  final String? destination;
  final bool isCompact;
  final VoidCallback onPick;
  final VoidCallback onReset;
  final VoidCallback onOpen;

  const _DestinationEntry({
    required this.label,
    required this.destination,
    required this.isCompact,
    required this.onPick,
    required this.onReset,
    required this.onOpen,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;

    final pathBox = Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest.withValues(alpha: isDark ? 0.45 : 0.55),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colorScheme.outlineVariant.withValues(alpha: 0.45)),
      ),
      child: Row(
        children: [
          Icon(Icons.folder_outlined, size: 18, color: colorScheme.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _formatDestinationLabel(destination),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant, height: 1.35),
            ),
          ),
        ],
      ),
    );

    final pickButton = FilledButton.tonalIcon(
      onPressed: onPick,
      icon: const Icon(Icons.folder_open_outlined, size: 18),
      label: const Text('更改目录'),
    );

    final resetButton = destination == null
        ? null
        : OutlinedButton(
            onPressed: onReset,
            child: const Text('恢复默认'),
          );

    final openButton = OutlinedButton.icon(
      onPressed: onOpen,
      icon: const Icon(Icons.folder_open, size: 18),
      label: const Text('打开下载文件夹'),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            label,
            style: theme.textTheme.bodyMedium?.copyWith(fontSize: 14.5, fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 8),
          if (isCompact) ...[
            pathBox,
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(child: pickButton),
                if (resetButton != null) ...[
                  const SizedBox(width: 8),
                  resetButton,
                ],
              ],
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: openButton,
            ),
          ] else
            Row(
              children: [
                Expanded(child: pathBox),
                const SizedBox(width: 10),
                pickButton,
                if (resetButton != null) ...[
                  const SizedBox(width: 8),
                  resetButton,
                ],
                const SizedBox(width: 8),
                openButton,
              ],
            ),
        ],
      ),
    );
  }
}

class _TextInputSettingRow extends StatelessWidget {
  final String label;
  final TextEditingController controller;
  final bool isCompact;
  final ValueChanged<String> onChanged;
  final String? warningText;

  const _TextInputSettingRow({
    required this.label,
    required this.controller,
    required this.isCompact,
    required this.onChanged,
    this.warningText,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    const inputRadius = BorderRadius.all(Radius.circular(10));

    final softInputTheme = theme.inputDecorationTheme.copyWith(
      filled: true,
      fillColor: colorScheme.surfaceContainerHighest.withValues(alpha: isDark ? 0.45 : 0.55),
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      border: OutlineInputBorder(
        borderRadius: inputRadius,
        borderSide: BorderSide(color: colorScheme.outlineVariant.withValues(alpha: 0.5)),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: inputRadius,
        borderSide: BorderSide(color: colorScheme.outlineVariant.withValues(alpha: 0.5)),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: inputRadius,
        borderSide: BorderSide(color: colorScheme.primary, width: 1.5),
      ),
    );

    final field = Theme(
      data: theme.copyWith(inputDecorationTheme: softInputTheme),
      child: TextFieldTv(
        name: label,
        controller: controller,
        onChanged: onChanged,
      ),
    );

    final labelText = Text(
      label,
      style: theme.textTheme.bodyMedium?.copyWith(fontSize: 14.5, fontWeight: FontWeight.w500),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (isCompact) ...[
            labelText,
            const SizedBox(height: 8),
            field,
          ] else
            Row(
              children: [
                Expanded(child: labelText),
                const SizedBox(width: 12),
                SizedBox(
                  width: 180,
                  child: field,
                ),
              ],
            ),
          if (warningText != null) ...[
            const SizedBox(height: 6),
            Text(
              warningText!,
              style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
            ),
          ],
        ],
      ),
    );
  }
}

extension on ThemeMode {
  String get humanName {
    switch (this) {
      case ThemeMode.system:
        return t.settingsTab.general.brightnessOptions.system;
      case ThemeMode.light:
        return t.settingsTab.general.brightnessOptions.light;
      case ThemeMode.dark:
        return t.settingsTab.general.brightnessOptions.dark;
    }
  }

  IconData get icon {
    switch (this) {
      case ThemeMode.system:
        return Icons.brightness_auto_outlined;
      case ThemeMode.light:
        return Icons.light_mode_outlined;
      case ThemeMode.dark:
        return Icons.dark_mode_outlined;
    }
  }
}

extension on ColorMode {
  String get humanName {
    return switch (this) {
      ColorMode.system => t.settingsTab.general.colorOptions.system,
      ColorMode.localsend => 'Rmsend',
      ColorMode.oled => t.settingsTab.general.colorOptions.oled,
      ColorMode.yaru => 'Yaru',
      ColorMode.custom => t.settingsTab.general.colorOptions.custom,
    };
  }

  Color swatchColor(ColorScheme colorScheme, Color customColor) {
    return switch (this) {
      ColorMode.system => colorScheme.primary,
      ColorMode.localsend => Colors.teal,
      ColorMode.oled => Colors.black,
      ColorMode.yaru => Colors.deepOrange,
      ColorMode.custom => customColor,
    };
  }
}

String _formatDestinationLabel(String? destination) {
  if (destination == null || destination.isEmpty) {
    return '默认下载目录（Downloads）';
  }
  if (destination.startsWith('content://')) {
    final treePath = ContentUriHelper.getPathFromTreeUri(destination);
    if (treePath != null && treePath.isNotEmpty) {
      return treePath.replaceFirst('primary:', '内部存储/');
    }
  }
  return destination;
}

String _formatDestinationShort(String? destination) {
  if (destination == null || destination.isEmpty) {
    return '默认下载目录';
  }
  final formatted = _formatDestinationLabel(destination);
  final parts = formatted.replaceAll('\\', '/').split('/').where((p) => p.isNotEmpty).toList();
  return parts.isEmpty ? formatted : parts.last;
}
