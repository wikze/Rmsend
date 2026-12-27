import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/provider/network/webrtc/clipboard_sync_service.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart' as android_channel;
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:localsend_app/widget/rmsend_ui.dart';
import 'package:refena_flutter/refena_flutter.dart';

/// Shared personal-channel clipboard sync controls used in both Settings and Chat.
class ClipboardSyncSettingsContent extends StatelessWidget {
  final bool showTitle;
  final EdgeInsetsGeometry padding;

  const ClipboardSyncSettingsContent({
    super.key,
    this.showTitle = false,
    this.padding = EdgeInsets.zero,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final dividerColor = colorScheme.outlineVariant.withValues(alpha: 0.45);
    final titleStyle = theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w500);
    final subtitleStyle = theme.textTheme.bodySmall?.copyWith(
      color: colorScheme.onSurfaceVariant,
      height: 1.35,
    );

    return Consumer(
      builder: (context, ref) {
        final msgState = ref.watch(channelMessagesProvider);
        final syncOnResume = ref.watch(syncClipboardOnResumeProvider);

        return Padding(
          padding: padding,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (showTitle) ...[
                Text('剪贴板同步设置', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                const SizedBox(height: 8),
              ],
              const RmsendStatusPill(
                label: '仅私人频道生效 · 共享频道与局域网绝不同步',
                color: Colors.teal,
                icon: Icons.shield_outlined,
              ),
              const SizedBox(height: 6),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('打开 / 切回应用时自动同步', style: titleStyle),
                subtitle: Text('推荐小米/安卓：零后台耗电，切回前台自动检查一次并推送', style: subtitleStyle),
                value: syncOnResume,
                onChanged: (v) async {
                  await ref.notifier(syncClipboardOnResumeProvider).setEnabled(v);
                },
              ),
              Divider(height: 1, color: dividerColor),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('持续定时监听剪贴板（每 1.2 秒）', style: titleStyle),
                subtitle: Text('默认关闭（关闭时不运行任何定时器）；仅在电脑需要实时推送时开启', style: subtitleStyle),
                value: msgState.autoClipboardSyncEnabled,
                onChanged: (v) async {
                  await ref.redux(channelMessagesProvider).dispatchAsync(SetAutoClipboardSyncAction(v));
                },
              ),
              Divider(height: 1, color: dividerColor),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('自动写入收到的私人剪贴板', style: titleStyle),
                subtitle: Text('实时收到私人频道剪贴板更新时自动写入系统剪贴板 / 输入法', style: subtitleStyle),
                value: msgState.autoCopyIncomingClipboard,
                onChanged: (v) async {
                  await ref.redux(channelMessagesProvider).dispatchAsync(SetAutoCopyIncomingClipboardAction(v));
                },
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: () async {
                      final data = await Clipboard.getData(Clipboard.kTextPlain);
                      final text = data?.text;
                      if (text == null || text.trim().isEmpty) {
                        if (context.mounted) {
                          context.showSnackBar('本机剪贴板为空');
                        }
                        return;
                      }
                      ref.read(clipboardSyncProvider).markLocalClipboardKnown(text);
                      final count = await pushClipboardToPersonalChannels(ref: ref, text: text);
                      if (context.mounted) {
                        context.showSnackBar(count > 0 ? '已推送到 $count 个私人频道' : '当前没有已连接的私人频道');
                      }
                    },
                    icon: const Icon(Icons.upload_outlined, size: 18),
                    label: const Text('立即推送本机剪贴板'),
                  ),
                  if (defaultTargetPlatform == TargetPlatform.android)
                    OutlinedButton.icon(
                      onPressed: () async {
                        final granted = await android_channel.requestNotificationPermissionAndroid();
                        if (context.mounted) {
                          context.showSnackBar(granted ? '已开启通知栏一键复制' : '未授予通知权限');
                        }
                      },
                      icon: const Icon(Icons.notifications_outlined, size: 18),
                      label: const Text('开启通知一键复制'),
                    ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}
