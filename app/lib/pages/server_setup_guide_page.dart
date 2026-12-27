import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_app/widget/rmsend_ui.dart';

enum _GuideTab { manual, aiPrompt }

enum _ProxyMode { cloudflareTunnel, nginxTls }

enum _DeployMode { dockerCompose, systemdSource }

/// Self-hosting manual configuration guide and customizable AI deployment prompt generator.
/// Contains strictly generic placeholders — never personal hosts, IPs, tokens, or secrets.
class ServerSetupGuidePage extends StatefulWidget {
  const ServerSetupGuidePage({super.key});

  @override
  State<ServerSetupGuidePage> createState() => _ServerSetupGuidePageState();
}

class _ServerSetupGuidePageState extends State<ServerSetupGuidePage> {
  _GuideTab _tab = _GuideTab.manual;
  _ProxyMode _proxyMode = _ProxyMode.cloudflareTunnel;
  _DeployMode _deployMode = _DeployMode.dockerCompose;
  final _domainController = TextEditingController();
  final _ipController = TextEditingController();

  @override
  void dispose() {
    _domainController.dispose();
    _ipController.dispose();
    super.dispose();
  }

  String get _effectiveDomain {
    final text = _domainController.text.trim();
    return text.isEmpty ? 'rmsend.example.com' : text;
  }

  String get _effectiveIp {
    final text = _ipController.text.trim();
    return text.isEmpty ? '<你的服务器公网IP>' : text;
  }

  Future<void> _copy(String text, String tip) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) {
      context.showSnackBar(tip);
    }
  }

  String _buildAiPrompt() {
    final domain = _effectiveDomain;
    final ip = _effectiveIp;
    final proxyDesc = _proxyMode == _ProxyMode.cloudflareTunnel
        ? 'Cloudflare Tunnel（免备案，推荐国内云服务器）：将 `https://$domain` 反向代理到 `http://127.0.0.1:3000`；注意 Cloudflare Tunnel 不代理 UDP，因此 coturn STUN/TURN 必须直连公网 IP `$ip:3478`。'
        : 'Nginx / Caddy（适用于有备案或海外服务器）：配置 `$domain` 的 HTTPS/WSS 证书并反向代理 WebSocket（带 `Upgrade`、`Connection` 头）到 `http://127.0.0.1:3000`。';
    final deployDesc = _deployMode == _DeployMode.dockerCompose
        ? '使用仓库 `server/deploy/docker-compose.yml`、`.env.example` 与 `turnserver.conf.example` 完成容器化部署（含内存限制与健康检查）。'
        : '在服务器上编译或部署 `rmsend-server` 二进制到 `/opt/rmsend/`，配置 systemd 服务（`MemoryMax=256M`，监听 `127.0.0.1:3000`），并安装配置系统 `coturn` 服务。';

    return '''
请帮我在一台 Linux 云服务器上自动部署 Rmsend 自建信令与中继服务，并尽量不影响服务器上已有服务。

### 基础参数（请按实际环境确认）
- 信令域名：$domain
- 服务器公网 IP：$ip
- 仓库地址：https://github.com/wikze/Rmsend
- HTTPS / WSS 方案：$proxyDesc
- 部署方式：$deployDesc

### 部署要求
1. 先检查服务器系统版本、可用内存、已占用端口和已有服务（nginx / docker / cloudflared / coturn），避免端口冲突或停掉已有服务。
2. 启动 `rmsend-server`：
   - 仅监听 `127.0.0.1:3000`（`SERVER_IP=127.0.0.1`，`SERVER_PORT=3000`）
   - 若需要限制建房权限，随机生成一个高强度 `SERVER_ACCESS_TOKEN`
   - 验证 `http://127.0.0.1:3000/health` 返回 `ok`
3. 安装并配置 `coturn`：
   - `listening-port=3478`、`min-port=49152`、`max-port=49352`
   - `lt-cred-mech`、`realm=turn.$domain`、`external-ip=$ip`
   - 随机生成强密码，用户名设为 `rmsend`
   - 添加私网/回环地址 `denied-peer-ip` 规则防止 SSRF 滥用
4. 配置反代与防火墙：
   - 按上述 HTTPS/WSS 方案接通 `https://$domain/health` → `ok` 与 `wss://$domain/v1/ws`
   - 提醒并协助在云厂商安全组放行入方向：`TCP 3478`、`UDP 3478`、`UDP 49152-49352`（直连反代时额外放行 `TCP 443`）
5. 安全约束：
   - 不要把 SSH 密码、TURN 密码、访问令牌写进任何 Git 仓库文件。
6. 完成后请输出一份清晰的 Rmsend 客户端填写清单：
   - 信令服务器 URL：`wss://$domain/v1/ws`
   - STUN：`stun:$ip:3478`
   - TURN：`turn:$ip:3478`（用户名 + 生成的密码）
   - 建议频道 ID 与随机强密码（端到端加密用）
   - 提醒手机端扫码导入或使用 `rmsend://channel?d=...` 导入
''';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('自建服务器教程与 AI 提示词')),
      body: ResponsiveListView(
        padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 16),
        children: [
          Center(
            child: RmsendSegmentedSwitch<_GuideTab>(
              items: const [
                RmsendSegmentItem(
                  value: _GuideTab.manual,
                  label: '手动配置教程',
                  icon: Icons.menu_book_outlined,
                ),
                RmsendSegmentItem(
                  value: _GuideTab.aiPrompt,
                  label: 'AI 自动化提示词',
                  icon: Icons.auto_awesome_outlined,
                ),
              ],
              selected: _tab,
              onChanged: (next) => setState(() => _tab = next),
            ),
          ),
          const SizedBox(height: 16),
          if (_tab == _GuideTab.manual) ..._buildManualGuide(context) else ..._buildAiPromptBuilder(context),
          const SizedBox(height: 36),
        ],
      ),
    );
  }

  List<Widget> _buildManualGuide(BuildContext context) {
    final theme = Theme.of(context);
    return [
      RmsendSectionCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.hub_outlined, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Text('部署架构一览', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              '• 信令服务（rmsend-server）：仅负责设备发现、WebRTC 握手与端到端加密短文本转发（几乎不占带宽）。\n'
              '• 中继服务（coturn）：仅在 P2P 打洞失败时兜底转发文件流量。\n'
              '• 局域网优先：两端在同一 Wi-Fi 时自动直连传输，零服务器流量消耗且兼容原版 LocalSend。',
              style: TextStyle(height: 1.5),
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      _StepCard(
        number: '1',
        title: '准备一台 Linux 云服务器',
        subtitle: '推荐 Ubuntu 22.04 / Debian 12 / Alibaba Cloud Linux 3，1C1G 或 2C2G 即可流畅运行。',
        child: const Text(
          '若想给朋友使用，可让朋友各自部署自己的服务器创建独立频道，也可以分享你的共享频道二维码（共享频道默认绝不同步剪贴板）。',
          style: TextStyle(color: Colors.grey, fontSize: 13),
        ),
      ),
      const SizedBox(height: 12),
      _StepCard(
        number: '2',
        title: '部署 rmsend-server 与 coturn',
        subtitle: '仓库 server/deploy/ 已提供开箱即用的 Docker Compose 模板。',
        child: RmsendCodeBlock(
          code:
              'git clone https://github.com/wikze/Rmsend.git\n'
              'cd Rmsend/server/deploy\n'
              'cp .env.example .env\n'
              'cp turnserver.conf.example turnserver.conf\n'
              '# 编辑 .env 和 turnserver.conf，填入公网 IP 与强密码\n'
              'docker compose up -d --build\n'
              'curl http://127.0.0.1:3000/health   # 预期输出 ok',
          onCopy: () => _copy(
            'git clone https://github.com/wikze/Rmsend.git\n'
                'cd Rmsend/server/deploy\n'
                'cp .env.example .env\n'
                'cp turnserver.conf.example turnserver.conf\n'
                'docker compose up -d --build\n'
                'curl http://127.0.0.1:3000/health',
            '已复制部署命令',
          ),
        ),
      ),
      const SizedBox(height: 12),
      _StepCard(
        number: '3',
        title: '配置域名与 HTTPS / WSS 反向代理',
        subtitle: '客户端使用 wss:// 加密连接信令服务，避免明文传输。',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const RmsendStatusPill(label: '方案 A：Cloudflare Tunnel（免备案推荐）', color: Colors.teal),
            const SizedBox(height: 6),
            const Text(
              '在 Cloudflare Zero Trust → Tunnels → Public Hostname 新增路由：\n'
              '• 域名：rmsend.example.com\n'
              '• 服务类型：HTTP，地址：127.0.0.1:3000\n'
              '注意：Cloudflare Tunnel 不代理 UDP，STUN/TURN 必须直连服务器公网 IP。',
              style: TextStyle(fontSize: 13, height: 1.45),
            ),
            const SizedBox(height: 12),
            const RmsendStatusPill(label: '方案 B：Nginx WebSocket 反代（有备案/海外）', color: Colors.blue),
            const SizedBox(height: 6),
            RmsendCodeBlock(
              code:
                  'location / {\n'
                  '  proxy_pass http://127.0.0.1:3000;\n'
                  '  proxy_http_version 1.1;\n'
                  '  proxy_set_header Upgrade \$http_upgrade;\n'
                  '  proxy_set_header Connection "upgrade";\n'
                  '  proxy_set_header Host \$host;\n'
                  '}',
              onCopy: () => _copy(
                'location / {\n'
                    '  proxy_pass http://127.0.0.1:3000;\n'
                    '  proxy_http_version 1.1;\n'
                    '  proxy_set_header Upgrade \$http_upgrade;\n'
                    '  proxy_set_header Connection "upgrade";\n'
                    '  proxy_set_header Host \$host;\n'
                    '}',
                '已复制 Nginx 配置',
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      _StepCard(
        number: '4',
        title: '放行云服务器安全组 / 防火墙端口',
        subtitle: '确保 STUN / TURN 打洞和中继端口可达（入方向允许）。',
        child: Wrap(
          spacing: 8,
          runSpacing: 8,
          children: const [
            RmsendStatusPill(label: 'TCP 3478 (STUN/TURN)', color: Colors.orange),
            RmsendStatusPill(label: 'UDP 3478 (STUN/TURN)', color: Colors.orange),
            RmsendStatusPill(label: 'UDP 49152-49352 (TURN 中继)', color: Colors.orange),
            RmsendStatusPill(label: 'TCP 443 (仅方案 B 需要)', color: Colors.blueGrey),
          ],
        ),
      ),
      const SizedBox(height: 12),
      _StepCard(
        number: '5',
        title: '在 Rmsend「频道」填入参数并扫码导入',
        subtitle: '建议在一端填写后点「分享」生成二维码，另一端手机直接「扫码添加」。',
        child: const Text(
          '• 信令服务器：wss://rmsend.example.com/v1/ws\n'
          '• STUN：stun:<你的服务器公网IP>:3478\n'
          '• TURN：turn:<你的服务器公网IP>:3478（填写 coturn 用户名和密码）\n'
          '• 频道密码：两端保持一致（用于端到端加密与鉴权）\n'
          '• 私人频道：仅勾选在你自己的设备之间；分享给朋友时不要开启。',
          style: TextStyle(fontSize: 13, height: 1.55),
        ),
      ),
    ];
  }

  List<Widget> _buildAiPromptBuilder(BuildContext context) {
    final prompt = _buildAiPrompt();
    return [
      RmsendSectionCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('生成专属 AI 部署提示词', style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            const Text(
              '选择部署方式后一键复制，发给具备终端/SSH 能力的 AI 助手即可自动化部署与校验。下方输入框留空则保留占位符。',
              style: TextStyle(color: Colors.grey, fontSize: 13),
            ),
            const SizedBox(height: 14),
            const Text('HTTPS / WSS 方案', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            RmsendSegmentedSwitch<_ProxyMode>(
              expand: true,
              items: const [
                RmsendSegmentItem(value: _ProxyMode.cloudflareTunnel, label: 'Cloudflare Tunnel'),
                RmsendSegmentItem(value: _ProxyMode.nginxTls, label: 'Nginx + HTTPS'),
              ],
              selected: _proxyMode,
              onChanged: (v) => setState(() => _proxyMode = v),
            ),
            const SizedBox(height: 12),
            const Text('部署方式', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            RmsendSegmentedSwitch<_DeployMode>(
              expand: true,
              items: const [
                RmsendSegmentItem(value: _DeployMode.dockerCompose, label: 'Docker Compose'),
                RmsendSegmentItem(value: _DeployMode.systemdSource, label: '源码编译 + systemd'),
              ],
              selected: _deployMode,
              onChanged: (v) => setState(() => _deployMode = v),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _domainController,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                labelText: '你的域名（可选，默认 rmsend.example.com）',
                contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _ipController,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                labelText: '服务器公网 IP（可选，用于 TURN 直连）',
                contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              ),
            ),
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: () => _copy(prompt, '已复制 AI 自动化部署提示词'),
                icon: const Icon(Icons.copy, size: 18),
                label: const Text('一键复制 AI 部署提示词'),
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      RmsendSectionCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('提示词预览', style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            RmsendCodeBlock(
              code: prompt,
              copyLabel: '复制全部',
              onCopy: () => _copy(prompt, '已复制 AI 自动化部署提示词'),
            ),
          ],
        ),
      ),
    ];
  }
}

class _StepCard extends StatelessWidget {
  final String number;
  final String title;
  final String subtitle;
  final Widget child;

  const _StepCard({
    required this.number,
    required this.title,
    required this.subtitle,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return RmsendSectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              CircleAvatar(
                radius: 13,
                backgroundColor: colorScheme.primary.withValues(alpha: 0.16),
                child: Text(
                  number,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                    color: colorScheme.primary,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  title,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(subtitle, style: const TextStyle(fontSize: 13, color: Colors.grey)),
          const SizedBox(height: 10),
          child,
        ],
      ),
    );
  }
}
