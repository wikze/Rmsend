import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:localsend_app/config/theme.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/send_mode.dart';
import 'package:localsend_app/pages/device_details_page.dart';
import 'package:localsend_app/pages/home_page.dart';
import 'package:localsend_app/pages/home_page_controller.dart';
import 'package:localsend_app/pages/selected_files_page.dart';
import 'package:localsend_app/pages/server_setup_guide_page.dart';
import 'package:localsend_app/pages/tabs/send_tab_vm.dart';
import 'package:localsend_app/pages/troubleshoot_page.dart';
import 'package:localsend_app/provider/animation_provider.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/file_transfer_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/scan_facade.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/util/favorites.dart';
import 'package:localsend_app/util/native/file_picker.dart';
import 'package:localsend_app/util/native/platform_check.dart';
import 'package:localsend_app/widget/big_button.dart';
import 'package:localsend_app/widget/custom_icon_button.dart';
import 'package:localsend_app/widget/dialogs/add_file_dialog.dart';
import 'package:localsend_app/widget/dialogs/send_mode_help_dialog.dart';
import 'package:localsend_app/widget/file_thumbnail.dart';
import 'package:localsend_app/widget/list_tile/device_list_tile.dart';
import 'package:localsend_app/widget/list_tile/device_placeholder_list_tile.dart';
import 'package:localsend_app/widget/opacity_slideshow.dart';
import 'package:localsend_app/widget/responsive_builder.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_app/widget/responsive_wrap_view.dart';
import 'package:localsend_app/widget/rmsend_ui.dart';
import 'package:localsend_app/widget/rotating_widget.dart';
import 'package:localsend_app/widget/tv_focus_ring.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';

const _horizontalPadding = 15.0;
final pickerOptions = FilePickerOption.getOptionsForPlatform();

enum _SendNetworkScope {
  lan,
  public,
}

class SendTab extends StatefulWidget {
  const SendTab();

  @override
  State<SendTab> createState() => _SendTabState();
}

class _SendTabState extends State<SendTab> {
  _SendNetworkScope _scope = _SendNetworkScope.lan;
  bool _forceWan = false;
  String? _selectedChannelFilterId;

  @override
  Widget build(BuildContext context) {
    return ViewModelBuilder(
      provider: (ref) => sendTabVmProvider,
      init: (context) async => context.global.dispatchAsync(SendTabInitAction(context)), // ignore: discarded_futures
      builder: (context, vm) {
        final sizingInformation = SizingInformation(MediaQuery.sizeOf(context).width);
        final buttonWidth = sizingInformation.isDesktop ? BigButton.desktopWidth : BigButton.mobileWidth;
        final ref = context.ref;
        final channels = ref.watch(channelsProvider);
        final enabledChannels = channels.where((c) => c.enabled).toList();
        final signalingStatuses = ref.watch(signalingProvider.select((s) => s.statuses));
        final connectedCount = signalingStatuses.values.where((st) => st.phase == ChannelConnectionPhase.connected).length;

        final filteredPublicDevices = _selectedChannelFilterId == null
            ? vm.publicDevices
            : vm.publicDevices
                  .where((d) => d.channels.whereType<SignalingChannel>().any((c) => c.channelConfigId == _selectedChannelFilterId))
                  .toList();

        return ResponsiveListView(
          padding: EdgeInsets.zero,
          children: [
            const SizedBox(height: 16),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: _horizontalPadding),
              child: Center(
                child: RmsendSegmentedSwitch<_SendNetworkScope>(
                  items: [
                    RmsendSegmentItem(
                      value: _SendNetworkScope.lan,
                      icon: Icons.wifi,
                      label: '局域网',
                      count: vm.lanDevices.length,
                    ),
                    RmsendSegmentItem(
                      value: _SendNetworkScope.public,
                      icon: Icons.public,
                      label: '公网',
                      count: vm.publicDevices.length,
                    ),
                  ],
                  selected: _scope,
                  onChanged: (next) {
                    setState(() => _scope = next);
                  },
                ),
              ),
            ),
            const SizedBox(height: 14),
            if (vm.selectedFiles.isEmpty) ...[
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: _horizontalPadding),
                child: Text(
                  t.sendTab.selection.title,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              ResponsiveWrapView(
                outerHorizontalPadding: 15,
                outerVerticalPadding: 10,
                childPadding: 10,
                minChildWidth: buttonWidth,
                children: pickerOptions.map((option) {
                  return BigButton(
                    icon: option.icon,
                    label: option.label,
                    filled: false,
                    onTap: () async => ref.global.dispatchAsync(
                      PickFileAction(
                        option: option,
                        context: context,
                      ),
                    ),
                  );
                }).toList(),
              ),
            ] else ...[
              Card(
                margin: const EdgeInsets.only(bottom: 10, left: _horizontalPadding, right: _horizontalPadding),
                child: Padding(
                  padding: const EdgeInsetsDirectional.only(start: 15, top: 5, bottom: 15),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Text(
                            t.sendTab.selection.title,
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                          const Spacer(),
                          CustomIconButton(
                            onPressed: () => ref.redux(selectedSendingFilesProvider).dispatch(ClearSelectionAction()),
                            child: Icon(Icons.close, color: Theme.of(context).colorScheme.secondary),
                          ),
                          const SizedBox(width: 5),
                        ],
                      ),
                      const SizedBox(height: 5),
                      Text(t.sendTab.selection.files(files: vm.selectedFiles.length)),
                      Text(t.sendTab.selection.size(size: vm.selectedFiles.fold(0, (prev, curr) => prev + curr.size).asReadableFileSize)),
                      const SizedBox(height: 10),
                      SizedBox(
                        height: defaultThumbnailSize,
                        child: ListView.builder(
                          scrollDirection: Axis.horizontal,
                          itemCount: vm.selectedFiles.length,
                          itemBuilder: (context, index) {
                            final file = vm.selectedFiles[index];
                            return Padding(
                              padding: const EdgeInsets.only(right: 10),
                              child: SmartFileThumbnail.fromCrossFile(file),
                            );
                          },
                        ),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          TextButton(
                            style: TextButton.styleFrom(
                              foregroundColor: Theme.of(context).colorScheme.onSurface,
                            ),
                            onPressed: () async {
                              await context.push(() => const SelectedFilesPage());
                            },
                            child: Text(t.general.edit),
                          ),
                          const SizedBox(width: 15),
                          ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Theme.of(context).colorScheme.primary,
                              foregroundColor: Theme.of(context).colorScheme.onPrimary,
                            ),
                            onPressed: () async {
                              if (pickerOptions.length == 1) {
                                // open directly
                                await ref.global.dispatchAsync(
                                  PickFileAction(
                                    option: pickerOptions.first,
                                    context: context,
                                  ),
                                );
                                return;
                              }
                              await AddFileDialog.open(
                                context: context,
                                options: pickerOptions,
                              );
                            },
                            icon: const Icon(Icons.add),
                            label: Text(t.general.add),
                          ),
                          const SizedBox(width: 15),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
            if (_scope == _SendNetworkScope.lan) ...[
              Row(
                children: [
                  const SizedBox(width: _horizontalPadding),
                  Flexible(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Text('局域网设备', style: Theme.of(context).textTheme.titleMedium),
                    ),
                  ),
                  const SizedBox(width: 10),
                  _ScanButton(
                    ips: vm.localIps,
                  ),
                  Tooltip(
                    message: t.sendTab.manualSending,
                    child: CustomIconButton(
                      onPressed: () async => vm.onTapAddress(context),
                      child: const Icon(Icons.ads_click),
                    ),
                  ),
                  Tooltip(
                    message: t.dialogs.favoriteDialog.title,
                    child: CustomIconButton(
                      onPressed: () async => await vm.onTapFavorite(context),
                      child: const Icon(Icons.favorite),
                    ),
                  ),
                  const _MessagesButton(initialRoomId: lanChatChannelId),
                  _SendModeButton(
                    onSelect: (mode) async => vm.onTapSendMode(context, mode),
                  ),
                ],
              ),
              if (vm.lanDevices.isEmpty)
                const Padding(
                  padding: EdgeInsets.only(bottom: 10, left: _horizontalPadding, right: _horizontalPadding),
                  child: Opacity(
                    opacity: 0.3,
                    child: DevicePlaceholderListTile(),
                  ),
                ),
              ...vm.lanDevices.map((device) {
                final favoriteEntry = vm.favoriteDevices.findDevice(device);
                return Padding(
                  padding: const EdgeInsets.only(bottom: 10, left: _horizontalPadding, right: _horizontalPadding),
                  child: Hero(
                    tag: 'lan-device-${device.ip ?? device.fingerprint}',
                    child: vm.sendMode == SendMode.multiple
                        ? _MultiSendDeviceListTile(
                            device: device,
                            isFavorite: favoriteEntry != null,
                            nameOverride: favoriteEntry?.alias,
                            vm: vm,
                          )
                        : DeviceListTile(
                            device: device,
                            isFavorite: favoriteEntry != null,
                            nameOverride: favoriteEntry?.alias,
                            onMessageTap: () {
                              ref.notifier(chatSelectionProvider).selectRoom(lanChatChannelId, peerKey: 'lan:${device.fingerprint}');
                              ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.chat));
                            },
                            onDetailsTap: () async => await context.push(() => DeviceDetailsPage(device: device)),
                            onTap: () async => await vm.onTapDevice(context, device, forceWan: false),
                          ),
                  ),
                );
              }),
              const SizedBox(height: 10),
              Center(
                child: TextButton(
                  onPressed: () async {
                    await context.push(() => const TroubleshootPage());
                  },
                  child: Text(t.troubleshootPage.title),
                ),
              ),
            ] else ...[
              Row(
                children: [
                  const SizedBox(width: _horizontalPadding),
                  Flexible(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Text('公网设备', style: Theme.of(context).textTheme.titleMedium),
                    ),
                  ),
                  const SizedBox(width: 10),
                  const _MessagesButton(),
                  const _ChannelsButton(),
                ],
              ),
              Padding(
                padding: const EdgeInsets.only(left: _horizontalPadding, right: _horizontalPadding, bottom: 10),
                child: RmsendSectionCard(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          RmsendStatusPill(
                            label: '已连接 $connectedCount / ${channels.length} 个频道',
                            color: connectedCount > 0 ? Colors.green : Colors.grey,
                            showDot: true,
                          ),
                          Tooltip(
                            message: '默认情况下，同局域网在线的设备发送文件会优先走局域网直连以节省服务器流量；开启后将强制走公网 WebRTC/TURN。',
                            child: InkWell(
                              borderRadius: BorderRadius.circular(999),
                              onTap: () => setState(() => _forceWan = !_forceWan),
                              child: RmsendStatusPill(
                                label: _forceWan ? '强制走公网' : '省流量 · 局域网优先',
                                color: _forceWan ? Colors.orange : Colors.teal,
                                icon: _forceWan ? Icons.public : Icons.savings_outlined,
                              ),
                            ),
                          ),
                          TextButton.icon(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                            ),
                            onPressed: () => ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.channels)),
                            icon: const Icon(Icons.tune, size: 16),
                            label: const Text('管理频道'),
                          ),
                        ],
                      ),
                      if (enabledChannels.length > 1) ...[
                        const SizedBox(height: 8),
                        SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              Padding(
                                padding: const EdgeInsets.only(right: 8),
                                child: ChoiceChip(
                                  showCheckmark: false,
                                  visualDensity: VisualDensity.compact,
                                  label: const Text('全部频道'),
                                  selected: _selectedChannelFilterId == null,
                                  onSelected: (_) => setState(() => _selectedChannelFilterId = null),
                                ),
                              ),
                              ...enabledChannels.map(
                                (ch) => Padding(
                                  padding: const EdgeInsets.only(right: 8),
                                  child: ChoiceChip(
                                    showCheckmark: false,
                                    visualDensity: VisualDensity.compact,
                                    label: Text(ch.name),
                                    selected: _selectedChannelFilterId == ch.id,
                                    onSelected: (_) => setState(() => _selectedChannelFilterId = ch.id),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              if (channels.isEmpty || (connectedCount == 0 && filteredPublicDevices.isEmpty))
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: _horizontalPadding, vertical: 4),
                  child: RmsendSectionCard(
                    padding: const EdgeInsets.all(22),
                    child: Column(
                      children: [
                        Icon(
                          channels.isEmpty ? Icons.cloud_off_outlined : Icons.sync_outlined,
                          size: 40,
                          color: Colors.grey,
                        ),
                        const SizedBox(height: 10),
                        Text(
                          channels.isEmpty ? '尚未配置公网频道' : '当前没有已连接的公网频道',
                          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          channels.isEmpty ? '添加自己的信令服务器或扫码导入朋友的频道，即可在公网发现并互传文件。' : '请前往「频道」确认频道已开启且网络畅通。',
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: Colors.grey, fontSize: 13),
                        ),
                        const SizedBox(height: 14),
                        Wrap(
                          spacing: 10,
                          runSpacing: 8,
                          alignment: WrapAlignment.center,
                          children: [
                            FilledButton.icon(
                              onPressed: () => ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.channels)),
                              icon: const Icon(Icons.cloud_outlined, size: 18),
                              label: const Text('前往「频道」配置'),
                            ),
                            OutlinedButton.icon(
                              onPressed: () async => await context.push(() => const ServerSetupGuidePage()),
                              icon: const Icon(Icons.menu_book_outlined, size: 18),
                              label: const Text('部署教程'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                )
              else if (filteredPublicDevices.isEmpty)
                const Padding(
                  padding: EdgeInsets.only(bottom: 10, left: _horizontalPadding, right: _horizontalPadding),
                  child: RmsendSectionCard(
                    padding: EdgeInsets.all(22),
                    child: Column(
                      children: [
                        Icon(Icons.devices_other, size: 36, color: Colors.grey),
                        SizedBox(height: 8),
                        Text('频道已连接，等待其他设备上线', style: TextStyle(fontWeight: FontWeight.w500)),
                        SizedBox(height: 4),
                        Text(
                          '纯文本消息可随时在「聊天」页发送（支持离线暂存）。',
                          style: TextStyle(color: Colors.grey, fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                )
              else
                ...filteredPublicDevices.map((device) {
                  final favoriteEntry = vm.favoriteDevices.findDevice(device);
                  final firstSig = device.channels.whereType<SignalingChannel>().firstOrNull;
                  final isAlsoOnLan = device.ip != null;
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 10, left: _horizontalPadding, right: _horizontalPadding),
                    child: Hero(
                      tag: 'public-device-${device.signalingId ?? device.fingerprint}',
                      child: DeviceListTile(
                        device: device,
                        isFavorite: favoriteEntry != null,
                        nameOverride: favoriteEntry?.alias,
                        routeHint: isAlsoOnLan ? (_forceWan ? '强制公网' : '同局域网直连') : null,
                        routeHintHighlight: isAlsoOnLan && !_forceWan,
                        onMessageTap: (firstSig != null && device.signalingId != null)
                            ? () {
                                ref
                                    .notifier(chatSelectionProvider)
                                    .selectRoom(firstSig.channelConfigId, peerKey: 'peer:${firstSig.channelConfigId}:${device.signalingId}');
                                ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.chat));
                              }
                            : null,
                        onDetailsTap: () async => await context.push(() => DeviceDetailsPage(device: device)),
                        onTap: () async => await vm.onTapDevice(context, device, forceWan: _forceWan),
                      ),
                    ),
                  );
                }),
            ],
            const SizedBox(height: 20),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: _horizontalPadding),
              child: Consumer(
                builder: (context, ref) {
                  final animations = ref.watch(animationProvider);
                  return OpacitySlideshow(
                    durationMillis: 6000,
                    running: animations,
                    children: [
                      Text(
                        t.sendTab.help,
                        style: const TextStyle(color: Colors.grey),
                        textAlign: TextAlign.center,
                      ),
                      if (checkPlatformCanReceiveShareIntent())
                        Text(
                          t.sendTab.shareIntentInfo,
                          style: const TextStyle(color: Colors.grey),
                          textAlign: TextAlign.center,
                        ),
                    ],
                  );
                },
              ),
            ),
            const SizedBox(height: 50),
          ],
        );
      },
    );
  }
}

class _MessagesButton extends StatelessWidget {
  final String? initialRoomId;

  const _MessagesButton({this.initialRoomId});

  @override
  Widget build(BuildContext context) {
    final unreadCount = context.ref.watch(
      channelMessagesProvider.select((s) => s.chatUnreadCount),
    );
    return Tooltip(
      message: '聊天与剪贴板',
      child: CustomIconButton(
        onPressed: () {
          if (initialRoomId != null) {
            context.ref.notifier(chatSelectionProvider).selectRoom(initialRoomId!);
          }
          context.ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.chat));
        },
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            const Icon(Icons.chat_bubble_outline),
            if (unreadCount > 0)
              Positioned(
                right: -2,
                top: -2,
                child: Container(
                  width: 9,
                  height: 9,
                  decoration: const BoxDecoration(
                    color: Colors.redAccent,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ChannelsButton extends StatelessWidget {
  const _ChannelsButton();

  @override
  Widget build(BuildContext context) {
    final anyConnected = context.ref.watch(
      signalingProvider.select((s) => s.statuses.values.any((st) => st.phase == ChannelConnectionPhase.connected)),
    );
    return Tooltip(
      message: '频道',
      child: CustomIconButton(
        onPressed: () => context.ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.channels)),
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            const Icon(Icons.cloud_outlined),
            if (anyConnected)
              Positioned(
                right: -1,
                top: -1,
                child: Container(
                  width: 8,
                  height: 8,
                  decoration: const BoxDecoration(
                    color: Colors.green,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// A button that opens a popup menu to select [T].
/// This is used for the scan button and the send mode button.
class _CircularPopupButton<T> extends StatelessWidget {
  final String tooltip;
  final PopupMenuItemBuilder<T> itemBuilder;
  final PopupMenuItemSelected<T>? onSelected;
  final Widget child;

  const _CircularPopupButton({
    required this.tooltip,
    required this.onSelected,
    required this.itemBuilder,
    required this.child,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    return TvFocusRing.around(
      shape: const StadiumBorder(),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(9999),
        child: Material(
          type: MaterialType.transparency,
          child: DividerTheme(
            data: DividerThemeData(
              color: Theme.of(context).brightness == Brightness.light ? Colors.teal.shade100 : Colors.grey.shade700,
            ),
            child: PopupMenuButton(
              offset: const Offset(0, 40),
              onSelected: onSelected,
              tooltip: tooltip,
              itemBuilder: itemBuilder,
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

/// The scan button that uses [_CircularPopupButton].
class _ScanButton extends StatelessWidget {
  final List<String> ips;

  const _ScanButton({
    required this.ips,
  });

  @override
  Widget build(BuildContext context) {
    final (scanningFavorites, scanningIps) = context.ref.watch(nearbyDevicesProvider.select((s) => (s.runningFavoriteScan, s.runningIps)));
    final animations = context.ref.watch(animationProvider);

    final spinning = (scanningFavorites || scanningIps.isNotEmpty) && animations;
    final iconColor = !animations && scanningIps.isNotEmpty ? Theme.of(context).colorScheme.warning : null;

    if (ips.length <= StartSmartScan.maxInterfaces) {
      return Tooltip(
        message: t.sendTab.scan,
        child: RotatingWidget(
          duration: const Duration(seconds: 2),
          spinning: spinning,
          reverse: true,
          child: CustomIconButton(
            onPressed: () async {
              context.redux(nearbyDevicesProvider).dispatch(ClearFoundDevicesAction());
              await context.global.dispatchAsync(StartSmartScan());
            },
            child: Icon(Icons.sync, color: iconColor),
          ),
        ),
      );
    }

    return _CircularPopupButton(
      tooltip: t.sendTab.scan,
      onSelected: (ip) async {
        context.redux(nearbyDevicesProvider).dispatch(ClearFoundDevicesAction());
        await context.global.dispatchAsync(StartLegacySubnetScan(subnets: [ip]));
      },
      itemBuilder: (_) {
        return [
          ...ips.map(
            (ip) => PopupMenuItem(
              value: ip,
              padding: const EdgeInsets.only(left: 12, right: 8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _RotatingSyncIcon(ip),
                  const SizedBox(width: 10),
                  Text(ip),
                ],
              ),
            ),
          ),
        ];
      },
      child: RotatingWidget(
        duration: const Duration(seconds: 2),
        spinning: spinning,
        reverse: true,
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Icon(Icons.sync, color: iconColor),
        ),
      ),
    );
  }
}

/// A separate widget, so it gets the latest data from provider.
class _RotatingSyncIcon extends StatelessWidget {
  final String ip;

  const _RotatingSyncIcon(this.ip);

  @override
  Widget build(BuildContext context) {
    final scanningIps = context.ref.watch(nearbyDevicesProvider.select((s) => s.runningIps));
    return RotatingWidget(
      duration: const Duration(seconds: 2),
      spinning: scanningIps.contains(ip),
      reverse: true,
      child: const Icon(Icons.sync),
    );
  }
}

class _SendModeButton extends StatelessWidget {
  final void Function(SendMode mode) onSelect;

  const _SendModeButton({required this.onSelect});

  @override
  Widget build(BuildContext context) {
    return _CircularPopupButton<int>(
      tooltip: t.sendTab.sendMode,
      onSelected: (mode) async {
        switch (mode) {
          case 0:
            onSelect(SendMode.single);
            break;
          case 1:
            onSelect(SendMode.multiple);
            break;
          case 2:
            onSelect(SendMode.link);
            break;
          case -1:
            await showDialog(context: context, builder: (_) => const SendModeHelpDialog());
            break;
        }
      },
      itemBuilder: (_) => [
        PopupMenuItem(
          value: 0,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Consumer(
                builder: (context, ref) {
                  final sendMode = ref.watch(settingsProvider.select((s) => s.sendMode));
                  return Visibility(
                    visible: sendMode == SendMode.single,
                    maintainSize: true,
                    maintainAnimation: true,
                    maintainState: true,
                    child: const Icon(Icons.check_circle),
                  );
                },
              ),
              const SizedBox(width: 10),
              Text(t.sendTab.sendModes.single),
            ],
          ),
        ),
        PopupMenuItem(
          value: 1,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Consumer(
                builder: (context, ref) {
                  final sendMode = ref.watch(settingsProvider.select((s) => s.sendMode));
                  return Visibility(
                    visible: sendMode == SendMode.multiple,
                    maintainSize: true,
                    maintainAnimation: true,
                    maintainState: true,
                    child: const Icon(Icons.check_circle),
                  );
                },
              ),
              const SizedBox(width: 10),
              Text(t.sendTab.sendModes.multiple),
            ],
          ),
        ),
        PopupMenuItem(
          value: 2,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Visibility(
                visible: false,
                maintainSize: true,
                maintainAnimation: true,
                maintainState: true,
                child: Icon(Icons.check_circle),
              ),
              const SizedBox(width: 10),
              Text(t.sendTab.sendModes.link),
            ],
          ),
        ),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: -1,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Directionality(
                textDirection: TextDirection.ltr,
                child: Icon(Icons.help),
              ),
              const SizedBox(width: 10),
              Text(t.sendTab.sendModeHelp),
            ],
          ),
        ),
      ],
      child: const Padding(
        padding: EdgeInsets.all(8),
        child: Icon(Icons.settings),
      ),
    );
  }
}

/// An advanced list tile which shows the progress of the file transfer.
class _MultiSendDeviceListTile extends StatelessWidget {
  final Device device;
  final bool isFavorite;
  final String? nameOverride;
  final SendTabVm vm;

  const _MultiSendDeviceListTile({
    required this.device,
    required this.isFavorite,
    required this.nameOverride,
    required this.vm,
  });

  @override
  Widget build(BuildContext context) {
    final ref = context.ref;
    final session = ref.watch(sendProvider).values.firstWhereOrNull((s) => s.target.ip == device.ip);
    final String? info;
    final double? progress;
    if (session != null) {
      final files = session.files.values.where((f) => f.token != null);
      final transferNotifier = ref.watch(fileTransferProvider);
      final currBytes = files.fold<int>(
        0,
        (prev, curr) => prev + ((transferNotifier.getProgress(sessionId: session.sessionId, fileId: curr.file.id) * curr.file.size).round()),
      );
      final totalBytes = files.fold<int>(0, (prev, curr) => prev + curr.file.size);
      progress = totalBytes == 0 ? 0 : currBytes / totalBytes;
      info = session.hashedFileCount < session.files.length
          ? t.sendPage.calculatingChecksum(curr: session.hashedFileCount, n: session.files.length)
          : session.status.humanString;
    } else {
      progress = null;
      info = null;
    }
    return DeviceListTile(
      device: device,
      info: info,
      progress: progress,
      isFavorite: isFavorite,
      nameOverride: nameOverride,
      onDetailsTap: () async => await context.push(() => DeviceDetailsPage(device: device)),
      onTap: () async => await vm.onTapDeviceMultiSend(context, device),
    );
  }
}

extension on SessionStatus {
  String? get humanString {
    switch (this) {
      case SessionStatus.waiting:
        return t.sendPage.waiting;
      case SessionStatus.recipientBusy:
        return t.sendPage.busy;
      case SessionStatus.declined:
        return t.sendPage.rejected;
      case SessionStatus.tooManyAttempts:
        return t.sendPage.tooManyAttempts;
      case SessionStatus.sending:
        return null;
      case SessionStatus.finished:
        return t.general.finished;
      case SessionStatus.finishedWithErrors:
        return t.progressPage.total.title.finishedError;
      case SessionStatus.canceledBySender:
        return t.progressPage.total.title.canceledSender;
      case SessionStatus.canceledByReceiver:
        return t.progressPage.total.title.canceledReceiver;
    }
  }
}
