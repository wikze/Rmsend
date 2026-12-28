import 'package:flutter/material.dart';
import 'package:localsend_app/util/device_type_ext.dart';
import 'package:localsend_app/widget/custom_progress_bar.dart';
import 'package:localsend_app/widget/device_bage.dart';
import 'package:localsend_app/widget/list_tile/custom_list_tile.dart';
import 'package:localsend_isolates/model/device.dart';

class DeviceListTile extends StatelessWidget {
  final Device device;
  final bool isFavorite;

  /// If not null, this name is used instead of [Device.alias].
  /// This is the case when the device is marked as favorite.
  final String? nameOverride;

  final String? info;
  final double? progress;
  final VoidCallback? onTap;
  final VoidCallback? onDetailsTap;
  final VoidCallback? onMessageTap;
  final String? routeHint;
  final bool routeHintHighlight;

  const DeviceListTile({
    required this.device,
    this.isFavorite = false,
    this.nameOverride,
    this.info,
    this.progress,
    this.onTap,
    this.onDetailsTap,
    this.onMessageTap,
    this.routeHint,
    this.routeHintHighlight = false,
  });

  @override
  Widget build(BuildContext context) {
    final badgeColor = Color.lerp(Theme.of(context).colorScheme.secondaryContainer, Colors.white, 0.3)!;
    return CustomListTile(
      icon: Icon(device.deviceType.icon, size: 46),
      title: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(nameOverride ?? device.alias, style: const TextStyle(fontSize: 20)),
          if (isFavorite) ...[
            const SizedBox(width: 5),
            Icon(Icons.check_circle, size: 16),
          ],
        ],
      ),
      trailing: (onMessageTap != null || onDetailsTap != null)
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (onMessageTap != null)
                  IconButton(
                    tooltip: '发信息',
                    icon: const Icon(Icons.chat_bubble_outline),
                    onPressed: onMessageTap,
                  ),
                if (onDetailsTap != null)
                  IconButton(
                    icon: const Icon(Icons.info_outline),
                    onPressed: onDetailsTap,
                  ),
              ],
            )
          : null,
      subTitle: Wrap(
        runSpacing: 10,
        spacing: 10,
        children: [
          if (info != null)
            Text(info!, style: const TextStyle(color: Colors.grey))
          else if (progress != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: CustomProgressBar(progress: progress!),
            )
          else ...[
            if (device.ip != null)
              DeviceBadge(
                backgroundColor: badgeColor,
                foregroundColor: Theme.of(context).colorScheme.onSecondaryContainer,
                label: device.https ? 'HTTPS' : 'HTTP',
              ),
            for (final channel in device.channels.whereType<SignalingChannel>())
              DeviceBadge(
                backgroundColor: channel.isPersonal ? Colors.teal.withValues(alpha: 0.2) : badgeColor,
                foregroundColor: Theme.of(context).colorScheme.onSecondaryContainer,
                label: channel.channelName.isNotEmpty ? '${channel.isPersonal ? '私人' : '共享'}: ${channel.channelName}' : 'WebRTC',
              ),
            if (device.ip == null && device.channels.whereType<SignalingChannel>().isEmpty)
              DeviceBadge(
                backgroundColor: badgeColor,
                foregroundColor: Theme.of(context).colorScheme.onSecondaryContainer,
                label: 'WebRTC',
              ),
            if (routeHint != null)
              Builder(
                builder: (context) {
                  final isDark = Theme.of(context).brightness == Brightness.dark;
                  final accent = routeHintHighlight ? Colors.green : Colors.orange;
                  return DeviceBadge(
                    backgroundColor: accent.withValues(alpha: isDark ? 0.24 : 0.14),
                    foregroundColor: isDark ? Color.lerp(accent, Colors.white, 0.35)! : Color.lerp(accent, Colors.black, 0.22)!,
                    label: routeHint!,
                  );
                },
              ),
            if (device.deviceModel != null)
              DeviceBadge(
                backgroundColor: badgeColor,
                foregroundColor: Theme.of(context).colorScheme.onSecondaryContainer,
                label: device.deviceModel!,
              ),
          ],
        ],
      ),
      onTap: onTap,
    );
  }
}
