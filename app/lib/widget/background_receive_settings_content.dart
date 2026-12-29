import 'package:flutter/material.dart';
import 'package:localsend_app/provider/network/background_receive_provider.dart';
import 'package:localsend_app/util/native/background_receive_service.dart';
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:localsend_app/widget/rmsend_ui.dart';
import 'package:refena_flutter/refena_flutter.dart';

/// Android background-receive settings: switch, truthful status, and the
/// permission guide (notifications → battery exemption → HyperOS settings).
class BackgroundReceiveSettingsContent extends StatelessWidget {
  final bool showTitle;
  final EdgeInsetsGeometry padding;

  const BackgroundReceiveSettingsContent({
    super.key,
    this.showTitle = false,
    this.padding = EdgeInsets.zero,
  });

  @override
  Widget build(BuildContext context) {
    if (!isBackgroundReceiveSupported) {
      return Padding(
        padding: padding,
        child: const Text('后台接收仅支持 Android 手机。'),
      );
    }
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Consumer(
      builder: (context, ref) {
        final state = ref.watch(backgroundReceiveProvider);
        // Keep the provider initialized even when settings is the first screen
        // that touches it (postInit normally does this).
        final notifier = ref.notifier(backgroundReceiveProvider);
        final (statusLabel, statusColor) = _statusStyle(state, scheme);
        final warning = state.warningText;
        final subtitleStyle = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4);

        Future<void> showResult(Future<bool> future, String success, String failure) async {
          final ok = await future;
          if (context.mounted) context.showSnackBar(ok ? success : failure);
        }

        return Padding(
          padding: padding,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (showTitle)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text('后台接收', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
                ),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '退到后台或锁屏时保持 WAN 信令连接；电脑发来文件仍会弹出「收到文件」通知。',
                      style: subtitleStyle,
                    ),
                  ),
                  const SizedBox(width: 8),
                  RmsendStatusPill(label: statusLabel, color: statusColor, showDot: state.status == BackgroundReceiveStatus.running),
                ],
              ),
              const SizedBox(height: 4),
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: Text('允许后台接收文件', style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600)),
                subtitle: Text('开启后显示一条静音的常驻通知', style: subtitleStyle),
                value: state.enabled,
                onChanged: state.initialized ? (value) => notifier.setEnabled(value) : null,
              ),
              if (state.enabled && warning != null)
                Container(
                  padding: const EdgeInsets.all(10),
                  margin: const EdgeInsets.only(bottom: 8),
                  decoration: BoxDecoration(
                    color: statusColor.withValues(alpha: theme.brightness == Brightness.dark ? 0.18 : 0.1),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: statusColor.withValues(alpha: 0.4)),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.info_outline_rounded, size: 18, color: statusColor),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(warning, style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurface, height: 1.4)),
                      ),
                    ],
                  ),
                ),
              if (state.status == BackgroundReceiveStatus.running)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    '后台接收中 · 已连接 ${state.connectedChannelCount} 个频道，信令正常。',
                    style: subtitleStyle,
                  ),
                ),
              if (state.status == BackgroundReceiveStatus.error && state.errorMessage != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(state.errorMessage!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error, height: 1.4)),
                ),
              const Divider(height: 20),
              Text('权限与 HyperOS 设置', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
              const SizedBox(height: 2),
              Text('以下权限无法由 App 静默获得；未授权时会明确显示「已降级」或「需要通知权限」。', style: subtitleStyle),
              const SizedBox(height: 8),
              _ChecklistTile(
                ok: state.notificationGranted,
                title: '通知权限',
                subtitle: state.notificationGranted ? '已授权。常驻通知和「收到文件」通知需要此权限。' : '未授权。Android 13+ 需允许通知，否则后台接收不可用。',
                actions: state.notificationGranted
                    ? const []
                    : [
                        FilledButton.tonalIcon(
                          onPressed: () => showResult(
                            notifier.requestNotificationPermission(),
                            '通知权限已授予',
                            '仍未获得通知权限，请在系统设置中允许通知',
                          ),
                          icon: const Icon(Icons.notifications_active_outlined, size: 17),
                          label: const Text('授权通知'),
                        ),
                        OutlinedButton.icon(
                          onPressed: notifier.openNotificationSettings,
                          icon: const Icon(Icons.settings_outlined, size: 17),
                          label: const Text('通知设置'),
                        ),
                      ],
              ),
              _ChecklistTile(
                ok: state.ignoringBatteryOptimizations,
                title: '忽略电池优化',
                subtitle: state.ignoringBatteryOptimizations ? '已关闭电池优化限制。' : '未关闭电池优化，息屏后仍可能被系统冻结。',
                actions: state.ignoringBatteryOptimizations
                    ? const []
                    : [
                        OutlinedButton.icon(
                          onPressed: () async {
                            await notifier.requestIgnoreBatteryOptimization();
                            if (context.mounted) {
                              context.showSnackBar('完成系统弹窗后返回 Rmsend 会自动刷新状态');
                            }
                          },
                          icon: const Icon(Icons.battery_charging_full_outlined, size: 17),
                          label: const Text('忽略电池优化'),
                        ),
                      ],
              ),
              _ChecklistTile(
                ok: false,
                okIcon: Icons.phone_android_outlined,
                title: 'HyperOS 自启动',
                subtitle: '在安全中心／应用管理里允许 Rmsend 自启动。此权限只用于降低被清理概率；本 App 不会在开机后自行启动服务。',
                actions: [
                  OutlinedButton.icon(
                    onPressed: notifier.openAutoStartSettings,
                    icon: const Icon(Icons.open_in_new, size: 17),
                    label: const Text('打开自启动设置'),
                  ),
                ],
              ),
              _ChecklistTile(
                ok: false,
                okIcon: Icons.power_settings_new_outlined,
                title: 'HyperOS 省电策略',
                subtitle: '在应用详情／省电策略中选择「无限制」。若按钮跳到应用详情，请点「省电策略」再选「无限制」。',
                actions: [
                  OutlinedButton.icon(
                    onPressed: notifier.openBatterySettings,
                    icon: const Icon(Icons.open_in_new, size: 17),
                    label: const Text('打开省电设置'),
                  ),
                ],
              ),
              const _ChecklistTile(
                ok: false,
                okIcon: Icons.lock_outline,
                title: '最近任务锁定',
                subtitle: '在最近任务界面长按 Rmsend 卡片并选择加锁（不同 HyperOS 版本可能是下拉锁定）。系统设置没有统一 API，需要手动完成。',
                actions: [],
              ),
              const Divider(height: 20),
              Text(
                '边界：划掉最近任务卡片、系统「强行停止」或重启手机后，不保证还能收到文件。重新打开 Rmsend 后，若开关仍为开启且通知权限已授予，会自动恢复后台接收。',
                style: subtitleStyle,
              ),
            ],
          ),
        );
      },
    );
  }

  (String, Color) _statusStyle(BackgroundReceiveState state, ColorScheme scheme) {
    return switch (state.status) {
      BackgroundReceiveStatus.disabled => ('未开启', Colors.blueGrey),
      BackgroundReceiveStatus.checking => ('检查中', Colors.blueGrey),
      BackgroundReceiveStatus.permissionRequired => ('需要通知权限', Colors.orange),
      BackgroundReceiveStatus.starting => ('启动中', Colors.blue),
      BackgroundReceiveStatus.running => ('后台接收中', Colors.teal),
      BackgroundReceiveStatus.degraded => ('已降级', Colors.orange),
      BackgroundReceiveStatus.error => ('启动失败', scheme.error),
    };
  }
}

class _ChecklistTile extends StatelessWidget {
  final bool ok;
  final IconData? okIcon;
  final String title;
  final String subtitle;
  final List<Widget> actions;

  const _ChecklistTile({
    required this.ok,
    this.okIcon,
    required this.title,
    required this.subtitle,
    required this.actions,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = ok ? Colors.teal : theme.colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(ok ? Icons.check_circle : (okIcon ?? Icons.radio_button_unchecked), size: 19, color: color),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600)),
                const SizedBox(height: 2),
                Text(subtitle, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant, height: 1.4)),
                if (actions.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Wrap(spacing: 8, runSpacing: 6, children: actions),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
