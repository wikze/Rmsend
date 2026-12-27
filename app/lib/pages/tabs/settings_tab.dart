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
import 'package:localsend_app/pages/server_setup_guide_page.dart';
import 'package:localsend_app/pages/settings/network_interfaces_page.dart';
import 'package:localsend_app/pages/tabs/settings_tab_controller.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/network/server/server_provider.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/provider/tv_provider.dart';
import 'package:localsend_app/provider/version_provider.dart';
import 'package:localsend_app/util/alias_generator.dart';
import 'package:localsend_app/util/device_type_ext.dart';
import 'package:localsend_app/util/i18n.dart';
import 'package:localsend_app/util/native/device_info_helper.dart';
import 'package:localsend_app/util/native/macos_channel.dart';
import 'package:localsend_app/util/native/pick_directory_path.dart';
import 'package:localsend_app/util/native/platform_check.dart';
import 'package:localsend_app/util/update_checker.dart';
import 'package:localsend_app/widget/clipboard_sync_settings_content.dart';
import 'package:localsend_app/widget/custom_dropdown_button.dart';
import 'package:localsend_app/widget/dialogs/encryption_disabled_notice.dart';
import 'package:localsend_app/widget/dialogs/pin_dialog.dart';
import 'package:localsend_app/widget/dialogs/quick_save_from_favorites_notice.dart';
import 'package:localsend_app/widget/dialogs/quick_save_notice.dart';
import 'package:localsend_app/widget/dialogs/text_field_tv.dart';
import 'package:localsend_app/widget/dialogs/text_field_with_actions.dart';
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
        final msgState = ref.watch(channelMessagesProvider);
        final syncOnResume = ref.watch(syncClipboardOnResumeProvider);
        final channels = ref.watch(channelsProvider);
        final versionAsync = ref.watch(versionProvider);
        final allExpanded = _expandedGroups.length == _SettingsGroup.values.length;

        final needsRestart =
            vm.serverState != null &&
            (vm.serverState!.alias != vm.settings.alias || vm.serverState!.port != vm.settings.port || vm.serverState!.https != vm.settings.https);
        final clipboardActive = syncOnResume || msgState.autoClipboardSyncEnabled || msgState.autoCopyIncomingClipboard;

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
                  children: [
                    _SettingsEntry(
                      label: t.settingsTab.general.brightness,
                      isCompact: isCompact,
                      stackOnCompact: true,
                      child: CustomDropdownButton<ThemeMode>(
                        value: vm.settings.theme,
                        items: vm.themeModes.map((themeMode) {
                          return DropdownMenuItem(
                            value: themeMode,
                            alignment: Alignment.center,
                            child: Text(themeMode.humanName),
                          );
                        }).toList(),
                        onChanged: (themeMode) => vm.onChangeTheme(context, themeMode),
                      ),
                    ),
                    _SettingsEntry(
                      label: t.settingsTab.general.color,
                      isCompact: isCompact,
                      stackOnCompact: true,
                      child: CustomDropdownButton<ColorMode>(
                        value: vm.settings.colorMode,
                        items: vm.colorModes.map((colorMode) {
                          return DropdownMenuItem(
                            value: colorMode,
                            alignment: Alignment.center,
                            child: Text(colorMode.humanName, overflow: TextOverflow.ellipsis),
                          );
                        }).toList(),
                        onChanged: (colorMode) => vm.onChangeColorMode(context, colorMode),
                      ),
                    ),
                    _ButtonEntry(
                      label: t.settingsTab.general.language,
                      buttonLabel: vm.settings.locale?.getLocaleName() ?? t.settingsTab.general.languageOptions.system,
                      isCompact: isCompact,
                      onTap: () => vm.onTapLanguage(context),
                    ),
                    if (checkPlatformIsDesktop()) ...[
                      _BooleanEntry(
                        label: t.settingsTab.general.alwaysOnTop,
                        value: checkPlatformIsNotWaylandDesktop() && vm.settings.alwaysOnTop,
                        description: checkPlatformIsNotWaylandDesktop() ? null : t.settingsTab.general.alwaysOnTopUnavailable,
                        isCompact: isCompact,
                        onChanged: checkPlatformIsNotWaylandDesktop()
                            ? (b) async {
                                await ref.notifier(settingsProvider).setAlwaysOnTop(b);
                              }
                            : null,
                      ),
                      if (vm.advanced && checkPlatformIsNotWaylandDesktop())
                        _BooleanEntry(
                          label: defaultTargetPlatform == TargetPlatform.windows
                              ? t.settingsTab.general.saveWindowPlacementWindows
                              : t.settingsTab.general.saveWindowPlacement,
                          value: vm.settings.saveWindowPlacement,
                          isCompact: isCompact,
                          onChanged: (b) async {
                            await ref.notifier(settingsProvider).setSaveWindowPlacement(b);
                          },
                        ),
                      if (checkPlatformHasTray())
                        _BooleanEntry(
                          label: t.settingsTab.general.minimizeToTray,
                          value: vm.settings.minimizeToTray,
                          isCompact: isCompact,
                          onChanged: (b) async {
                            await ref.notifier(settingsProvider).setMinimizeToTray(b);
                          },
                        ),
                      _BooleanEntry(
                        label: t.settingsTab.general.launchAtStartup,
                        value: vm.autoStart,
                        isCompact: isCompact,
                        onChanged: (_) => vm.onToggleAutoStart(context),
                      ),
                      Visibility(
                        visible: vm.autoStart,
                        maintainAnimation: true,
                        maintainState: true,
                        child: AnimatedOpacity(
                          opacity: vm.autoStart ? 1.0 : 0.0,
                          duration: const Duration(milliseconds: 500),
                          child: _BooleanEntry(
                            label: t.settingsTab.general.launchMinimized,
                            value: vm.autoStartLaunchHidden,
                            isCompact: isCompact,
                            onChanged: (_) => vm.onToggleAutoStartLaunchHidden(context),
                          ),
                        ),
                      ),
                      if (vm.advanced && checkPlatform([TargetPlatform.windows]))
                        _BooleanEntry(
                          label: t.settingsTab.general.showInContextMenu,
                          value: vm.showInContextMenu,
                          isCompact: isCompact,
                          onChanged: (_) => vm.onToggleShowInContextMenu(context),
                        ),
                      if (vm.advanced && checkPlatform([TargetPlatform.linux]))
                        _BooleanEntry(
                          label: t.settingsTab.general.softwareRendering,
                          description: t.settingsTab.general.softwareRenderingDescription,
                          value: vm.softwareRendering,
                          isCompact: isCompact,
                          onChanged: (_) => vm.onToggleSoftwareRendering(context),
                        ),
                    ],
                    _BooleanEntry(
                      label: t.settingsTab.general.animations,
                      value: vm.settings.enableAnimations,
                      isCompact: isCompact,
                      onChanged: (b) async {
                        await ref.notifier(settingsProvider).setEnableAnimations(b);
                      },
                    ),
                  ],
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
                  children: [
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
                      ),
                    _BooleanEntry(
                      label: t.settingsTab.receive.quickSave,
                      value: vm.settings.quickSave,
                      isCompact: isCompact,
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
                    _BooleanEntry(
                      label: t.settingsTab.receive.quickSaveFromFavorites,
                      value: vm.settings.quickSaveFromFavorites,
                      isCompact: isCompact,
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
                    _BooleanEntry(
                      label: t.settingsTab.receive.requirePin,
                      value: vm.settings.receivePin != null,
                      isCompact: isCompact,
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
                      _BooleanEntry(
                        label: t.settingsTab.receive.saveToGallery,
                        value: vm.settings.saveToGallery,
                        isCompact: isCompact,
                        onChanged: (b) async {
                          await ref.notifier(settingsProvider).setSaveToGallery(b);
                        },
                      ),
                    _BooleanEntry(
                      label: t.settingsTab.receive.autoFinish,
                      value: vm.settings.autoFinish,
                      isCompact: isCompact,
                      onChanged: (b) async {
                        await ref.notifier(settingsProvider).setAutoFinish(b);
                      },
                    ),
                    _BooleanEntry(
                      label: t.settingsTab.receive.saveToHistory,
                      value: vm.settings.saveToHistory,
                      isCompact: isCompact,
                      onChanged: (b) async {
                        await ref.notifier(settingsProvider).setSaveToHistory(b);
                      },
                    ),
                    if (vm.advanced) ...[
                      const _SubGroupHeader(label: '高级传输选项'),
                      _BooleanEntry(
                        label: t.settingsTab.receive.verifyChecksums,
                        value: vm.settings.verifyChecksums,
                        isCompact: isCompact,
                        onChanged: (b) async {
                          await ref.notifier(settingsProvider).setVerifyChecksums(b);

                          // The checksums are verified by the Rust server, so it needs a restart.
                          if (ref.read(serverProvider) != null) {
                            await ref.notifier(serverProvider).restartServerFromSettings();
                          }
                        },
                      ),
                      _BooleanEntry(
                        label: t.settingsTab.send.shareViaLinkAutoAccept,
                        value: vm.settings.shareViaLinkAutoAccept,
                        isCompact: isCompact,
                        onChanged: (b) async {
                          await ref.notifier(settingsProvider).setShareViaLinkAutoAccept(b);
                        },
                      ),
                      _BooleanEntry(
                        label: t.settingsTab.send.createChecksums,
                        value: vm.settings.createChecksums,
                        isCompact: isCompact,
                        onChanged: (b) async {
                          await ref.notifier(settingsProvider).setCreateChecksums(b);
                        },
                      ),
                    ],
                  ],
                ),
                _CollapsibleSettingsSection(
                  icon: Icons.content_paste_go_outlined,
                  title: '剪贴板同步',
                  summary: '切回同步${syncOnResume ? "已开" : "已关"} · 定时监听${msgState.autoClipboardSyncEnabled ? "已开" : "已关"}',
                  badge: clipboardActive ? const RmsendStatusPill(label: '已开启', color: Colors.teal) : null,
                  expanded: _expandedGroups.contains(_SettingsGroup.clipboard),
                  onToggle: () => _toggleGroup(_SettingsGroup.clipboard),
                  children: const [
                    Padding(
                      padding: EdgeInsets.only(bottom: 8),
                      child: ClipboardSyncSettingsContent(showTitle: false),
                    ),
                  ],
                ),
                _CollapsibleSettingsSection(
                  icon: Icons.wifi_tethering_outlined,
                  title: '网络与设备',
                  summary: '${vm.settings.alias} · ${vm.serverState == null ? t.general.offline : "在线 · 端口 ${vm.settings.port}"}',
                  badge: needsRestart
                      ? RmsendStatusPill(label: '需重启', color: theme.colorScheme.warning)
                      : vm.serverState == null
                      ? RmsendStatusPill(label: t.general.offline, color: theme.colorScheme.error)
                      : null,
                  expanded: _expandedGroups.contains(_SettingsGroup.network),
                  onToggle: () => _toggleGroup(_SettingsGroup.network),
                  children: [
                    AnimatedCrossFade(
                      crossFadeState: needsRestart ? CrossFadeState.showSecond : CrossFadeState.showFirst,
                      duration: const Duration(milliseconds: 200),
                      alignment: Alignment.topLeft,
                      firstChild: const SizedBox.shrink(),
                      secondChild: Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Text(t.settingsTab.network.needRestart, style: TextStyle(color: theme.colorScheme.warning)),
                      ),
                    ),
                    _SettingsEntry(
                      label: '${t.settingsTab.network.server}${vm.serverState == null ? ' (${t.general.offline})' : ''}',
                      isCompact: isCompact,
                      stackOnCompact: true,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: theme.inputDecorationTheme.fillColor,
                          borderRadius: theme.inputDecorationTheme.borderRadius,
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                          children: [
                            if (vm.serverState == null)
                              Tooltip(
                                message: t.general.start,
                                child: TextButton(
                                  style: TextButton.styleFrom(foregroundColor: theme.colorScheme.onSurface, iconSize: 24),
                                  onPressed: () => vm.onTapStartServer(context),
                                  child: const Icon(Icons.play_arrow),
                                ),
                              )
                            else
                              Tooltip(
                                message: t.general.restart,
                                child: TextButton(
                                  style: TextButton.styleFrom(foregroundColor: theme.colorScheme.onSurface, iconSize: 24),
                                  onPressed: () => vm.onTapRestartServer(context),
                                  child: const Icon(Icons.refresh),
                                ),
                              ),
                            Tooltip(
                              message: t.general.stop,
                              child: TextButton(
                                style: TextButton.styleFrom(foregroundColor: theme.colorScheme.onSurface, iconSize: 24),
                                onPressed: vm.serverState == null ? null : vm.onTapStopServer,
                                child: const Icon(Icons.stop),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    _SettingsEntry(
                      label: t.settingsTab.network.alias,
                      isCompact: isCompact,
                      stackOnCompact: true,
                      child: TextFieldWithActions(
                        name: t.settingsTab.network.alias,
                        controller: vm.aliasController,
                        allowEmpty: false,
                        onSubmitted: (confirmedAlias) async {
                          final alias = confirmedAlias.trim();
                          vm.aliasController.text = alias;
                          await ref.notifier(settingsProvider).setAlias(alias);
                        },
                        actions: [
                          Tooltip(
                            message: t.settingsTab.network.generateRandomAlias,
                            child: IconButton(
                              onPressed: () {
                                final randomAlias = generateRandomAlias();
                                vm.aliasController.text = randomAlias;
                              },
                              icon: const Icon(Icons.casino),
                            ),
                          ),
                          Builder(
                            builder: (dialogContext) => Tooltip(
                              message: t.settingsTab.network.useSystemName,
                              child: IconButton(
                                onPressed: () async {
                                  final systemName = await getDeviceName();
                                  if (systemName == null || !dialogContext.mounted) {
                                    return;
                                  }

                                  final isDialogOpen = ModalRoute.of(dialogContext)?.isCurrent ?? false;
                                  if (!isDialogOpen) {
                                    return;
                                  }

                                  vm.aliasController.text = systemName;
                                },
                                icon: const Icon(Icons.desktop_windows_rounded),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (vm.advanced) ...[
                      const _SubGroupHeader(label: '高级网络选项'),
                      _SettingsEntry(
                        label: t.settingsTab.network.deviceType,
                        isCompact: isCompact,
                        stackOnCompact: true,
                        child: CustomDropdownButton<DeviceType>(
                          value: vm.deviceInfo.deviceType,
                          items: DeviceType.values.map((type) {
                            return DropdownMenuItem(
                              value: type,
                              alignment: Alignment.center,
                              child: Icon(type.icon),
                            );
                          }).toList(),
                          onChanged: (type) async {
                            await ref.notifier(settingsProvider).setDeviceType(type);
                          },
                        ),
                      ),
                      _SettingsEntry(
                        label: t.settingsTab.network.deviceModel,
                        isCompact: isCompact,
                        stackOnCompact: true,
                        child: TextFieldTv(
                          name: t.settingsTab.network.deviceModel,
                          controller: vm.deviceModelController,
                          onChanged: (s) async {
                            await ref.notifier(settingsProvider).setDeviceModel(s);
                          },
                        ),
                      ),
                      _SettingsEntry(
                        label: t.settingsTab.network.port,
                        isCompact: isCompact,
                        stackOnCompact: true,
                        child: TextFieldTv(
                          name: t.settingsTab.network.port,
                          controller: vm.portController,
                          onChanged: (s) async {
                            final port = int.tryParse(s);
                            if (port != null) {
                              await ref.notifier(settingsProvider).setPort(port);
                            }
                          },
                        ),
                      ),
                      AnimatedCrossFade(
                        crossFadeState: vm.settings.port != defaultPort ? CrossFadeState.showSecond : CrossFadeState.showFirst,
                        duration: const Duration(milliseconds: 200),
                        alignment: Alignment.topLeft,
                        firstChild: const SizedBox.shrink(),
                        secondChild: Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: Text(
                            t.settingsTab.network.portWarning(defaultPort: defaultPort),
                            style: const TextStyle(color: Colors.grey),
                          ),
                        ),
                      ),
                      _ButtonEntry(
                        label: t.settingsTab.network.network,
                        buttonLabel: switch (vm.settings.networkWhitelist != null || vm.settings.networkBlacklist != null) {
                          true => t.settingsTab.network.networkOptions.filtered,
                          false => t.settingsTab.network.networkOptions.all,
                        },
                        isCompact: isCompact,
                        onTap: () async {
                          await context.push(() => const NetworkInterfacesPage());
                        },
                      ),
                      _SettingsEntry(
                        label: t.settingsTab.network.discoveryTimeout,
                        isCompact: isCompact,
                        stackOnCompact: true,
                        child: TextFieldTv(
                          name: t.settingsTab.network.discoveryTimeout,
                          controller: vm.timeoutController,
                          onChanged: (s) async {
                            final timeout = int.tryParse(s);
                            if (timeout != null) {
                              await ref.notifier(settingsProvider).setDiscoveryTimeout(timeout);
                            }
                          },
                        ),
                      ),
                      _BooleanEntry(
                        label: t.settingsTab.network.encryption,
                        value: vm.settings.https,
                        isCompact: isCompact,
                        onChanged: (b) async {
                          final old = vm.settings.https;
                          await ref.notifier(settingsProvider).setHttps(b);
                          if (old && !b && context.mounted) {
                            await EncryptionDisabledNotice.open(context);
                          }
                        },
                      ),
                      _SettingsEntry(
                        label: t.settingsTab.network.multicastGroup,
                        isCompact: isCompact,
                        stackOnCompact: true,
                        child: TextFieldTv(
                          name: t.settingsTab.network.multicastGroup,
                          controller: vm.multicastController,
                          onChanged: (s) async {
                            await ref.notifier(settingsProvider).setMulticastGroup(s);
                          },
                        ),
                      ),
                      AnimatedCrossFade(
                        crossFadeState: vm.settings.multicastGroup != defaultMulticastGroup ? CrossFadeState.showSecond : CrossFadeState.showFirst,
                        duration: const Duration(milliseconds: 200),
                        alignment: Alignment.topLeft,
                        firstChild: const SizedBox.shrink(),
                        secondChild: Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: Text(
                            t.settingsTab.network.multicastGroupWarning(defaultMulticast: defaultMulticastGroup),
                            style: const TextStyle(color: Colors.grey),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                _CollapsibleSettingsSection(
                  icon: Icons.cloud_outlined,
                  title: '公网频道与服务',
                  summary: '已配置 ${channels.length} 个公网频道 · 自建部署指南',
                  expanded: _expandedGroups.contains(_SettingsGroup.channels),
                  onToggle: () => _toggleGroup(_SettingsGroup.channels),
                  children: [
                    _ButtonEntry(
                      label: '公网频道',
                      buttonLabel: '管理 (${channels.length})',
                      isCompact: isCompact,
                      onTap: () {
                        ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.channels));
                      },
                    ),
                    _ButtonEntry(
                      label: '自建服务器教程与 AI 提示词',
                      buttonLabel: '查看',
                      isCompact: isCompact,
                      onTap: () async {
                        await context.push(() => const ServerSetupGuidePage());
                      },
                    ),
                  ],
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
                  children: [
                    _ButtonEntry(
                      label: '关于',
                      buttonLabel: t.general.open,
                      isCompact: isCompact,
                      onTap: () async {
                        await context.push(() => const AboutPage());
                      },
                    ),
                    _ButtonEntry(
                      label: '检查更新',
                      buttonLabel: '检查',
                      isCompact: isCompact,
                      onTap: () {
                        unawaited(showUpdateCheckDialog(context, ref));
                      },
                    ),
                    _ButtonEntry(
                      label: t.settingsTab.other.privacyPolicy,
                      buttonLabel: t.general.open,
                      isCompact: isCompact,
                      onTap: () async {
                        await context.push(() => const PrivacyPolicyPage());
                      },
                    ),
                    _ButtonEntry(
                      label: t.changelogPage.title,
                      buttonLabel: t.general.open,
                      isCompact: isCompact,
                      onTap: () async {
                        await context.push(() => const ChangelogPage());
                      },
                    ),
                    if (checkPlatform([TargetPlatform.iOS, TargetPlatform.macOS]))
                      _ButtonEntry(
                        label: t.settingsTab.other.termsOfUse,
                        buttonLabel: t.general.open,
                        isCompact: isCompact,
                        onTap: () async {
                          await launchUrl(
                            Uri.parse('https://www.apple.com/legal/internet-services/itunes/dev/stdeula/'),
                            mode: LaunchMode.externalApplication,
                          );
                        },
                      ),
                  ],
                ),
                Card(
                  margin: const EdgeInsets.only(top: 4, bottom: 20),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  clipBehavior: Clip.antiAlias,
                  child: SwitchListTile(
                    title: Text(t.settingsTab.advancedSettings),
                    subtitle: Text(
                      '开启后在「外观与通用」「文件接收与发送」「网络与设备」中显示更多高级项',
                      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                    ),
                    value: vm.advanced,
                    onChanged: (b) async {
                      vm.onTapAdvanced(b);
                      await ref.notifier(settingsProvider).setAdvancedSettingsEnabled(b);
                    },
                  ),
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
                  style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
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
    const borderRadius = BorderRadius.all(Radius.circular(12));
    final isTv = context.watch(tvProvider);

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
                borderRadius: BorderRadius.circular(10),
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
              child: Icon(Icons.keyboard_arrow_down, color: colorScheme.onSurfaceVariant),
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
      shape: const RoundedRectangleBorder(borderRadius: borderRadius),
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
                const Divider(height: 1),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: children,
                  ),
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
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 10),
      child: Row(
        children: [
          Text(
            label,
            style: theme.textTheme.labelMedium?.copyWith(
              color: theme.colorScheme.primary,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(width: 8),
          const Expanded(child: Divider(height: 1)),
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

  const _DestinationEntry({
    required this.label,
    required this.destination,
    required this.isCompact,
    required this.onPick,
    required this.onReset,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final pathBox = Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: theme.inputDecorationTheme.fillColor,
        borderRadius: theme.inputDecorationTheme.borderRadius,
      ),
      child: Text(
        _formatDestinationLabel(destination),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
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

    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(label),
          const SizedBox(height: 6),
          if (isCompact) ...[
            pathBox,
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(child: pickButton),
                if (resetButton != null) ...[
                  const SizedBox(width: 8),
                  resetButton,
                ],
              ],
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
              ],
            ),
        ],
      ),
    );
  }
}

class _SettingsEntry extends StatelessWidget {
  final String label;
  final Widget child;
  final String? description;
  final bool isCompact;
  final bool stackOnCompact;

  const _SettingsEntry({
    required this.label,
    required this.child,
    this.description,
    this.isCompact = false,
    this.stackOnCompact = false,
  });

  @override
  Widget build(BuildContext context) {
    final labelColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label),
        if (description != null)
          Text(
            description!,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
      ],
    );

    if (isCompact && stackOnCompact) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            labelColumn,
            const SizedBox(height: 8),
            child,
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        children: [
          Expanded(child: labelColumn),
          const SizedBox(width: 10),
          if (isCompact)
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 88, maxWidth: 140),
              child: child,
            )
          else
            SizedBox(
              width: 170,
              child: child,
            ),
        ],
      ),
    );
  }
}

/// A specialized version of [_SettingsEntry].
class _BooleanEntry extends StatelessWidget {
  final String label;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final String? description;
  final bool isCompact;

  const _BooleanEntry({
    required this.label,
    required this.value,
    required this.onChanged,
    this.description,
    this.isCompact = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final borderRadius = theme.inputDecorationTheme.borderRadius;
    final toggle = Switch(
      value: value,
      onChanged: onChanged,
      activeTrackColor: theme.colorScheme.primary,
      activeThumbColor: theme.colorScheme.onPrimary,
      inactiveThumbColor: theme.colorScheme.outline,
      inactiveTrackColor: theme.colorScheme.surface,
    );

    if (!context.watch(tvProvider)) {
      if (isCompact) {
        return Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: InkWell(
            onTap: onChanged == null ? null : () => onChanged!(!value),
            borderRadius: BorderRadius.circular(10),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(label),
                          if (description != null)
                            Text(
                              description!,
                              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    ExcludeFocus(child: toggle),
                  ],
                ),
              ),
            ),
          ),
        );
      }

      return _SettingsEntry(
        label: label,
        description: description,
        child: Stack(
          children: [
            Container(
              width: double.infinity,
              height: 50,
              decoration: BoxDecoration(
                color: theme.inputDecorationTheme.fillColor,
                borderRadius: borderRadius,
              ),
            ),
            Positioned.fill(
              child: Center(child: toggle),
            ),
          ],
        ),
      );
    }

    // On TV the whole box takes focus and OK toggles it, not the narrow switch:
    // directional focus measures from the focused control, and from the switch, buttons beside the box
    // (such as the Server row's Stop) counted as being to its right or closer than the side menu.
    return _SettingsEntry(
      label: label,
      description: description,
      child: InkWell(
        onTap: onChanged == null ? null : () => onChanged!(!value),
        borderRadius: borderRadius,
        child: TvFocusRing(
          shape: RoundedRectangleBorder(borderRadius: borderRadius),
          child: Ink(
            height: 50,
            decoration: BoxDecoration(
              color: theme.inputDecorationTheme.fillColor,
              borderRadius: borderRadius,
            ),
            child: Center(child: ExcludeFocus(child: toggle)),
          ),
        ),
      ),
    );
  }
}

/// A specialized version of [_SettingsEntry].
class _ButtonEntry extends StatelessWidget {
  final String label;
  final String buttonLabel;
  final void Function() onTap;
  final bool isCompact;

  const _ButtonEntry({
    required this.label,
    required this.buttonLabel,
    required this.onTap,
    this.isCompact = false,
  });

  @override
  Widget build(BuildContext context) {
    return _SettingsEntry(
      label: label,
      isCompact: isCompact,
      child: TextButton(
        style: TextButton.styleFrom(
          backgroundColor: Theme.of(context).inputDecorationTheme.fillColor,
          shape: RoundedRectangleBorder(borderRadius: Theme.of(context).inputDecorationTheme.borderRadius),
          foregroundColor: Theme.of(context).colorScheme.onSurface,
        ),
        onPressed: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Text(
            buttonLabel,
            style: Theme.of(context).textTheme.titleMedium,
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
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
