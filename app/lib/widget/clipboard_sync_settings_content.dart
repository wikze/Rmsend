import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/provider/favorites_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/provider/network/webrtc/clipboard_sync_service.dart';
import 'package:localsend_app/provider/security_provider.dart';
import 'package:localsend_app/provider/trusted_lan_clipboard_provider.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart' as android_channel;
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:localsend_app/widget/rmsend_ui.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

class _LanClipboardCandidate {
  final String fingerprint;
  final String alias;
  final String? ip;
  final int? port;
  final bool online;
  final bool https;
  final bool trusted;

  const _LanClipboardCandidate({
    required this.fingerprint,
    required this.alias,
    this.ip,
    this.port,
    required this.online,
    required this.https,
    required this.trusted,
  });
}

/// Shared personal-channel and trusted-LAN clipboard sync controls used in both Settings and Chat.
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
        final trustedDevices = ref.watch(trustedLanClipboardProvider);
        final nearbyDevices = ref.watch(nearbyDevicesProvider).devices.values;
        final favorites = ref.watch(favoritesProvider);
        final quickPushNotif = ref.watch(clipboardQuickPushNotificationProvider);
        final ownFingerprint = ref.watch(securityProvider).certificateHash.toUpperCase();

        final candidatesByFp = <String, _LanClipboardCandidate>{};
        final trustedMap = {for (final d in trustedDevices) d.fingerprint: d};

        for (final d in nearbyDevices) {
          if (d.ip == null) {
            continue;
          }
          final fp = d.fingerprint.toUpperCase();
          if (fp == ownFingerprint) {
            continue;
          }
          candidatesByFp[fp] = _LanClipboardCandidate(
            fingerprint: fp,
            alias: d.alias,
            ip: d.ip,
            port: d.port,
            online: true,
            https: d.https,
            trusted: trustedMap.containsKey(fp),
          );
        }

        for (final fav in favorites) {
          final fp = fav.fingerprint.toUpperCase();
          if (fp == ownFingerprint || candidatesByFp.containsKey(fp)) {
            continue;
          }
          candidatesByFp[fp] = _LanClipboardCandidate(
            fingerprint: fp,
            alias: fav.alias,
            ip: fav.ip,
            port: fav.port,
            online: false,
            https: true,
            trusted: trustedMap.containsKey(fp),
          );
        }

        for (final trusted in trustedDevices) {
          if (trusted.fingerprint == ownFingerprint || candidatesByFp.containsKey(trusted.fingerprint)) {
            continue;
          }
          candidatesByFp[trusted.fingerprint] = _LanClipboardCandidate(
            fingerprint: trusted.fingerprint,
            alias: trusted.alias,
            ip: trusted.lastIp,
            port: trusted.lastPort,
            online: false,
            https: true,
            trusted: true,
          );
        }

        final candidates = candidatesByFp.values.toList()
          ..sort((a, b) {
            if (a.trusted != b.trusted) {
              return a.trusted ? -1 : 1;
            }
            if (a.online != b.online) {
              return a.online ? -1 : 1;
            }
            return a.alias.compareTo(b.alias);
          });

        final isMobile = defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS;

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
                label: '仅私人频道与信任局域网 · 共享频道禁用',
                color: Colors.teal,
                icon: Icons.shield_outlined,
              ),
              const SizedBox(height: 6),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('自动写入收到的剪贴板', style: titleStyle),
                subtitle: Text('收到私人频道或已信任设备的剪贴板时自动写入本机', style: subtitleStyle),
                value: msgState.autoCopyIncomingClipboard,
                onChanged: (v) async {
                  await ref.redux(channelMessagesProvider).dispatchAsync(SetAutoCopyIncomingClipboardAction(v));
                },
              ),
              Divider(height: 1, color: dividerColor),
              if (isMobile)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('打开 / 切回应用时自动同步', style: titleStyle),
                  subtitle: Text('推荐手机端：零后台耗电，切回前台自动推送', style: subtitleStyle),
                  value: syncOnResume,
                  onChanged: (v) async {
                    await ref.notifier(syncClipboardOnResumeProvider).setEnabled(v);
                  },
                )
              else
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('实时监听本机剪贴板（每 1.2 秒）', style: titleStyle),
                  subtitle: Text('推荐电脑端：复制后自动推送至私人频道与信任设备', style: subtitleStyle),
                  value: msgState.autoClipboardSyncEnabled,
                  onChanged: (v) async {
                    await ref.redux(channelMessagesProvider).dispatchAsync(SetAutoClipboardSyncAction(v));
                  },
                ),
              const SizedBox(height: 14),
              Text(
                '局域网信任设备（免频道同步）',
                style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 4),
              Text(
                '勾选后免频道局域网直传剪贴板（强制 mTLS 加密）。',
                style: subtitleStyle,
              ),
              const SizedBox(height: 6),
              if (candidates.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Text(
                    '暂未发现局域网设备，打开电脑端 Rmsend 后会自动显示在这里',
                    style: subtitleStyle,
                  ),
                )
              else
                for (int i = 0; i < candidates.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: dividerColor),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: Text(candidates[i].alias, style: titleStyle),
                    subtitle: Text(
                      candidates[i].online
                          ? (candidates[i].https ? '在线 · HTTPS 可同步 · ${candidates[i].ip}' : '在线 · 需双方开启 HTTPS 加密后才可同步')
                          : (candidates[i].trusted ? '离线 · 已信任' : '离线 · 收藏设备'),
                      style: subtitleStyle,
                    ),
                    value: candidates[i].trusted,
                    onChanged: (candidates[i].online && !candidates[i].https && !candidates[i].trusted)
                        ? null
                        : (v) async {
                            final notifier = ref.notifier(trustedLanClipboardProvider);
                            final c = candidates[i];
                            if (v) {
                              await notifier.trustDevice(
                                fingerprint: c.fingerprint,
                                alias: c.alias,
                                ip: c.ip,
                                port: c.port,
                              );
                            } else {
                              await notifier.untrustDevice(c.fingerprint);
                            }
                          },
                  ),
                ],
              const SizedBox(height: 12),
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
                  final result = await pushClipboardToTargets(ref: ref, text: text);
                  if (context.mounted) {
                    context.showSnackBar(result.toSummary());
                  }
                },
                icon: const Icon(Icons.upload_outlined, size: 18),
                label: const Text('立即推送本机剪贴板'),
              ),
              const SizedBox(height: 12),
              RmsendSectionCard(
                padding: EdgeInsets.zero,
                child: Theme(
                  data: theme.copyWith(dividerColor: Colors.transparent),
                  child: ExpansionTile(
                    initiallyExpanded: false,
                    tilePadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
                    childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                    title: Text('更多与后台同步方式（进阶）', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
                    subtitle: Text(
                      isMobile ? '定时监听、通知栏快捷推送、Shizuku 后台同步' : '切回窗口时自动同步等省电选项',
                      style: subtitleStyle,
                    ),
                    children: [
                      if (isMobile) ...[
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text('持续定时监听剪贴板（每 1.2 秒）', style: titleStyle),
                          subtitle: Text('默认关闭；开启后前台运行期间持续监测', style: subtitleStyle),
                          value: msgState.autoClipboardSyncEnabled,
                          onChanged: (v) async {
                            await ref.redux(channelMessagesProvider).dispatchAsync(SetAutoClipboardSyncAction(v));
                          },
                        ),
                        if (defaultTargetPlatform == TargetPlatform.android) ...[
                          Divider(height: 1, color: dividerColor),
                          SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text('通知栏常驻快捷推送', style: titleStyle),
                            subtitle: Text('下拉通知栏点一下即可推送，也可在控制中心添加「推送剪贴板」磁贴', style: subtitleStyle),
                            value: quickPushNotif,
                            onChanged: (v) async {
                              final ok = await ref.notifier(clipboardQuickPushNotificationProvider).setEnabled(v);
                              if (!ok && context.mounted) {
                                context.showSnackBar('请先授予通知权限后再开启常驻快捷推送');
                              }
                            },
                          ),
                          const SizedBox(height: 6),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: OutlinedButton.icon(
                              onPressed: () async {
                                final granted = await android_channel.requestNotificationPermissionAndroid();
                                if (context.mounted) {
                                  context.showSnackBar(granted ? '已开启通知栏一键复制' : '未授予通知权限');
                                }
                              },
                              icon: const Icon(Icons.notifications_outlined, size: 18),
                              label: const Text('开启通知一键复制'),
                            ),
                          ),
                          const SizedBox(height: 12),
                          const _AndroidShizukuCard(),
                        ],
                      ] else
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text('打开 / 切回应用时自动同步', style: titleStyle),
                          subtitle: Text('切回窗口时自动检查一次本机剪贴板', style: subtitleStyle),
                          value: syncOnResume,
                          onChanged: (v) async {
                            await ref.notifier(syncClipboardOnResumeProvider).setEnabled(v);
                          },
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _AndroidShizukuCard extends StatefulWidget {
  const _AndroidShizukuCard();

  @override
  State<_AndroidShizukuCard> createState() => _AndroidShizukuCardState();
}

class _AndroidShizukuCardState extends State<_AndroidShizukuCard> with Refena {
  android_channel.ShizukuStatus _status = android_channel.ShizukuStatus.notInstalled;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    unawaited(_refreshStatus());
  }

  Future<void> _refreshStatus() async {
    setState(() => _loading = true);
    final status = await android_channel.getShizukuStatusAndroid();
    if (!mounted) return;
    setState(() {
      _status = status;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final enabled = ref.watch(shizukuBackgroundClipboardProvider);

    final (pillLabel, pillColor) = switch (_status) {
      android_channel.ShizukuStatus.ready => ('Shizuku 已就绪', Colors.teal),
      android_channel.ShizukuStatus.permissionDenied => ('待授权', Colors.orange),
      android_channel.ShizukuStatus.notRunning => ('未启动', Colors.orange),
      android_channel.ShizukuStatus.notInstalled => ('未安装', Colors.blueGrey),
      android_channel.ShizukuStatus.unsupported => ('不可用', Colors.blueGrey),
    };

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colorScheme.outlineVariant.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('后台自动同步（Shizuku 进阶）', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
                    RmsendStatusPill(label: _loading ? '检测中...' : pillLabel, color: pillColor),
                  ],
                ),
              ),
              IconButton(
                tooltip: '刷新 Shizuku 状态',
                visualDensity: VisualDensity.compact,
                onPressed: _refreshStatus,
                icon: const Icon(Icons.refresh, size: 18),
              ),
            ],
          ),
          const SizedBox(height: 6),
          if (_status == android_channel.ShizukuStatus.ready)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('后台自动监听剪贴板', style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w500)),
              subtitle: Text(
                '无需切回前台：在任意 App 复制文字后自动推送至私人频道与信任设备',
                style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant, height: 1.35),
              ),
              value: enabled,
              onChanged: (v) async {
                final ok = await ref.notifier(shizukuBackgroundClipboardProvider).setEnabled(v);
                if (!ok && context.mounted) {
                  context.showSnackBar('无法启动 Shizuku 监听，请确认 Shizuku 正在运行且已授权');
                }
                await _refreshStatus();
              },
            )
          else ...[
            Text(
              switch (_status) {
                android_channel.ShizukuStatus.notInstalled => '安装并启动 Shizuku 后，Rmsend 无需切回前台即可在后台自动同步复制的文字（不强制要求）。',
                android_channel.ShizukuStatus.notRunning => '已检测到 Shizuku，请先打开 Shizuku 并通过「无线调试」启动服务，再点击右上角刷新。',
                android_channel.ShizukuStatus.permissionDenied => 'Shizuku 服务已运行，授权后即可开启后台自动同步剪贴板。',
                _ => '当前设备不支持 Shizuku 后台监听，可使用上方快捷磁贴或通知栏一键推送。',
              },
              style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant, height: 1.4),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                if (_status == android_channel.ShizukuStatus.notInstalled)
                  OutlinedButton.icon(
                    onPressed: () async {
                      await launchUrl(Uri.parse('https://shizuku.rikka.app/'), mode: LaunchMode.externalApplication);
                    },
                    icon: const Icon(Icons.open_in_new, size: 17),
                    label: const Text('前往了解/下载 Shizuku'),
                  ),
                if (_status == android_channel.ShizukuStatus.notRunning)
                  OutlinedButton.icon(
                    onPressed: () async {
                      await android_channel.openShizukuAppAndroid();
                    },
                    icon: const Icon(Icons.launch, size: 17),
                    label: const Text('打开 Shizuku'),
                  ),
                if (_status == android_channel.ShizukuStatus.permissionDenied)
                  FilledButton.tonalIcon(
                    onPressed: () async {
                      final granted = await android_channel.requestShizukuPermissionAndroid();
                      if (context.mounted) {
                        context.showSnackBar(granted ? 'Shizuku 授权成功，可以开启后台自动同步' : '未授予 Shizuku 权限');
                      }
                      await _refreshStatus();
                    },
                    icon: const Icon(Icons.verified_user_outlined, size: 17),
                    label: const Text('一键授权 Shizuku'),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 4),
          TextButton.icon(
            style: TextButton.styleFrom(visualDensity: VisualDensity.compact, padding: EdgeInsets.zero),
            onPressed: () async {
              await android_channel.openBatteryOptimizationSettingsAndroid();
            },
            icon: const Icon(Icons.battery_saver_outlined, size: 16),
            label: const Text('电池与后台保活设置（可选）', style: TextStyle(fontSize: 12.5)),
          ),
        ],
      ),
    );
  }
}
