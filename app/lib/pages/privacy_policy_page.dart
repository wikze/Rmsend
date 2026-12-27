import 'package:flutter/material.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_app/widget/rmsend_ui.dart';
import 'package:url_launcher/url_launcher.dart';

class PrivacyPolicyPage extends StatelessWidget {
  const PrivacyPolicyPage({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: const Text('隐私政策'),
      ),
      body: ResponsiveListView(
        padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 20),
        children: [
          RmsendSectionCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.privacy_tip_outlined, color: colorScheme.primary, size: 22),
                    const SizedBox(width: 8),
                    Text(
                      'Rmsend 隐私政策',
                      style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  'Rmsend 是基于 LocalSend 二次开发的开源跨平台传输工具（Apache-2.0）。我们遵循本地优先、最小权限与零数据收集原则。',
                  style: theme.textTheme.bodyMedium?.copyWith(color: colorScheme.onSurfaceVariant, height: 1.5),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          const _PolicyItemCard(
            icon: Icons.visibility_off_outlined,
            title: '零数据收集与遥测',
            body: 'Rmsend 不包含广告、埋点统计、崩溃上报或账号体系，也不会向开发者或任何第三方上传你的文件、聊天记录、剪贴板内容或设备信息。所有偏好设置均仅保存在你的本地设备中。',
          ),
          const SizedBox(height: 12),
          const _PolicyItemCard(
            icon: Icons.wifi_outlined,
            title: '局域网直连传输',
            body: '在局域网模式下，设备发现与文件/文本传输完全在你所在的本地网络中直接完成，默认使用 mTLS（HTTPS 双向证书校验）加密，不经过任何外部服务器。',
          ),
          const SizedBox(height: 12),
          const _PolicyItemCard(
            icon: Icons.cloud_outlined,
            title: '自建公网频道与端到端加密',
            body:
                '当你主动配置并加入公网频道时，客户端仅连接你所指定的自建信令/中继服务器。文本与剪贴板消息在发送端使用频道口令派生的密钥进行端到端加密（PBKDF2-HMAC-SHA256 + HKDF-SHA256 + ChaCha20-Poly1305）；服务器仅转发密文并在内存中短时暂存离线消息，不落盘存储明文或文件。文件通过 WebRTC 点对点或你自建的 TURN 服务器中继传输。',
          ),
          const SizedBox(height: 12),
          const _PolicyItemCard(
            icon: Icons.content_paste_outlined,
            title: '剪贴板与相机权限边界',
            body: '剪贴板同步默认关闭定时轮询，且仅在你手动开启的「私人频道」中可用，共享频道默认禁止同步以防误泄隐私。相机权限仅在扫码添加频道时用于本地离线二维码识别，不会上传图片或视频数据。',
          ),
          const SizedBox(height: 12),
          const _PolicyItemCard(
            icon: Icons.system_update_outlined,
            title: '检查更新说明',
            body: '仅当你主动点击「检查更新」时，应用才会向 GitHub 官方 API (api.github.com) 请求 Rmsend 的最新 Release 版本信息；应用不会在后台静默检查更新或上报设备标识。',
          ),
          const SizedBox(height: 12),
          RmsendSectionCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.code_outlined, color: colorScheme.primary, size: 20),
                    const SizedBox(width: 8),
                    Text(
                      '开源透明与联系',
                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  '你可以随时在 GitHub 仓库审查 Rmsend 的全部客户端与服务端源代码，或自行编译与部署。',
                  style: theme.textTheme.bodyMedium?.copyWith(color: colorScheme.onSurfaceVariant, height: 1.5),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    TextButton.icon(
                      onPressed: () async {
                        await launchUrl(Uri.parse('https://github.com/wikze/Rmsend'), mode: LaunchMode.externalApplication);
                      },
                      icon: const Icon(Icons.open_in_new, size: 16),
                      label: const Text('Rmsend GitHub'),
                    ),
                    TextButton.icon(
                      onPressed: () async {
                        await launchUrl(Uri.parse('https://www.apache.org/licenses/LICENSE-2.0'), mode: LaunchMode.externalApplication);
                      },
                      icon: const Icon(Icons.description_outlined, size: 16),
                      label: const Text('Apache License 2.0'),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 40),
        ],
      ),
    );
  }
}

class _PolicyItemCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String body;

  const _PolicyItemCard({
    required this.icon,
    required this.title,
    required this.body,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return RmsendSectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: colorScheme.primary, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            body,
            style: theme.textTheme.bodyMedium?.copyWith(color: colorScheme.onSurfaceVariant, height: 1.5),
          ),
        ],
      ),
    );
  }
}
