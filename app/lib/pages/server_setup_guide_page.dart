import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/pages/server_profiles_page.dart';
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_app/widget/rmsend_ui.dart';
import 'package:refena_flutter/refena_flutter.dart';

enum _GuideTab { manual, freeTurn, aiPrompt }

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
  bool _includeCoturn = true;
  bool _strictAuth = true;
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
        ? 'Cloudflare Tunnel（免备案，推荐国内云服务器）：在 Zero Trust 中将 `https://$domain` 反向代理到 `http://127.0.0.1:<信令端口>`。'
              '客户端已内置 25 秒心跳适配 Tunnel 100 秒超时；${_includeCoturn ? '注意 Cloudflare Tunnel 不代理 UDP，因此 coturn STUN/TURN 必须直连公网 IP `$ip:3478`。' : '未启用 coturn 时无需放行 UDP 中继端口。'}'
        : 'Nginx / Caddy（适用于有备案或海外服务器）：配置 `$domain` 的 HTTPS/WSS 证书并反向代理 WebSocket 到 `http://127.0.0.1:<信令端口>`，'
              '必须包含 `proxy_http_version 1.1`、`Upgrade`、`Connection "upgrade"`、`X-Forwarded-For`、`proxy_read_timeout 360s`，'
              '并原样透传 `Authorization` 与 `X-Channel-Auth` 请求头。';

    final deployDesc = _deployMode == _DeployMode.dockerCompose
        ? '使用仓库 `server/deploy/docker-compose.yml`、`.env.example`${_includeCoturn ? ' 与 `turnserver.conf.example`' : ''} 完成容器化部署：'
              '默认直接拉取预构建镜像 `ghcr.io/wikze/rmsend-server:latest`（避免 1C1G 小内存服务器本地编译 Rust 导致 OOM）；'
              '仅当服务器为 ARM64/非 amd64 架构或拉取失败时，再取消 `build:` 注释从源码构建。'
              '${_includeCoturn ? '' : '（本次不部署 coturn，请只启动 `rmsend-server` 服务。）'}'
        : '优先从 `https://github.com/wikze/Rmsend/releases/latest` 下载预编译二进制 `rmsend-server-linux-x64` 与 `SHA256SUMS.txt`，'
              '校验 SHA-256 通过后再放入 `/opt/rmsend/rmsend-server` 并配置 `systemd` 服务（`MemoryMax=256M`、`Restart=always`、`EnvironmentFile=/opt/rmsend/.env`）。'
              '${_includeCoturn ? '同时安装并配置系统 `coturn` 服务。' : '本次无需安装 `coturn`。'}';

    final authSection = _strictAuth
        ? '- `REQUIRE_CHANNEL_PASSWORD=true`（强制所有命名频道设置密码）\n'
              '- `SERVER_ACCESS_TOKEN=<用 openssl rand -hex 16 生成 32 位随机令牌>`（防止陌生人占用你的信令服务）\n'
              '- 备注：新版客户端通过 `X-Channel-Auth` / `Authorization: Bearer` 请求头传鉴权令牌（不暴露在 URL 日志中），服务端仍兼容旧参数'
        : '- `REQUIRE_CHANNEL_PASSWORD=false`（允许朋友自由建无密码频道，如不需要请告知我改为 true）\n'
              '- `SERVER_ACCESS_TOKEN=`（留空；如需限制建房权限可改为随机 32 位令牌）';

    final coturnSection = _includeCoturn
        ? '''
安装并配置 `coturn`（P2P 打洞失败时兜底中继）
- `listening-port=3478`、`min-port=49152`、`max-port=49352`
- 若云服务器是 NAT 内网网卡架构（常见于阿里云/腾讯云/AWS），请设为 `external-ip=$ip/<服务器内网IP>`；否则设为 `external-ip=$ip`
- `lt-cred-mech`、`realm=turn.$domain`
- 用户名设为 `rmsend`，用 `openssl rand -base64 18` 生成高强度随机密码
- 添加完整防 SSRF 的 `denied-peer-ip` 规则（禁止转发到 `0.0.0.0/8`、`10.0.0.0/8`、`100.64.0.0/10`、`127.0.0.0/8`、`169.254.0.0/16`、`172.16.0.0/12`、`192.168.0.0/16`、`::1`、`fc00::/7`、`fe80::/10`）'''
        : '''
跳过 `coturn` 部署
- 本次仅部署轻量信令与端到端加密聊天服务，客户端将使用公共 STUN（如 `stun:stun.miwifi.com:3478`）尝试 P2P 直连，无需开放 UDP 3478 与 49152-49352。''';

    final firewallCheck = _includeCoturn
        ? 'TCP/UDP `3478` 与 UDP `49152-49352`${_proxyMode == _ProxyMode.nginxTls ? '，以及直连反代所需的 TCP `443`' : ''}'
        : (_proxyMode == _ProxyMode.nginxTls ? 'TCP `443`（无需开放 3000、3478、49152-49352）' : '无需额外放行入方向端口（Cloudflare Tunnel 为出站连接）');

    final coturnVerify = _includeCoturn
        ? '4. 确认 `3478` TCP/UDP 已在监听（`ss -tulnp | grep 3478`），并提醒我在云厂商安全组/防火墙放行入方向：$firewallCheck。'
        : '4. 确认无需开放额外入方向端口或仅放行 $firewallCheck。';

    final clientCoturnBlock = _includeCoturn
        ? '- STUN：`stun:$ip:3478`\n'
              '- TURN：`turn:$ip:3478`（用户名 `rmsend` + 刚生成的随机密码）\n'
        : '- STUN：保留客户端默认公共 STUN 即可（未部署 coturn，TURN 留空）\n';

    final updateCmd = _deployMode == _DeployMode.dockerCompose
        ? '`cd <deploy目录> && docker compose pull rmsend-server && docker compose up -d`'
        : '从最新 Release 下载 `rmsend-server-linux-x64` 校验 SHA-256 后替换并 `systemctl restart rmsend-server`';

    return '''
请帮我在一台 Linux 云服务器上部署 Rmsend 自建信令服务${_includeCoturn ? '与 coturn 中继' : ''}，并严格保证不影响服务器上已有业务。

### 基础参数（如与实际环境不同，请先向我确认）
- 信令域名：$domain
- 服务器公网 IP：$ip
- 仓库地址：https://github.com/wikze/Rmsend
- HTTPS / WSS 方案：$proxyDesc
- 部署方式：$deployDesc

### 步骤 1：环境预检（严禁破坏已有服务）
- 检查系统版本、CPU 架构（`uname -m`）、可用内存/磁盘、`docker` / `nginx` / `caddy` / `cloudflared` / `coturn` 运行状态。
- 检查端口占用（`3000`${_includeCoturn ? '、`3478`' : ''}${_proxyMode == _ProxyMode.nginxTls ? '、`443`' : ''}）。若 `3000` 已被占用，请自动改用空闲本地端口（如 `127.0.0.1:3001`）并同步修改反代地址。
- 不要停止、重启或覆盖任何与 Rmsend 无关的现有服务。

### 步骤 2：启动 `rmsend-server`
- 仅绑定本地回环（`SERVER_IP=127.0.0.1`、`SERVER_PORT=<信令端口>`，**禁止**直接暴露到公网）。
- `.env` 关键参数：
  - `TRUSTED_PROXIES=127.0.0.1,::1`（若反代在 Docker 网桥内请补上对应子网）
  - `MAX_REQUESTS_PER_IP_PER_HOUR=1000`（连接频率限制）
  - `MAX_MESSAGES_PER_IP_PER_HOUR=10000`（消息频率限制，避免同 Wi-Fi 多设备聊天/剪贴板误触发 429）
  - `MAX_OFFLINE_MESSAGES_PER_CHANNEL=30`
  $authSection

### 步骤 3：$coturnSection

### 步骤 4：反代与安全组
- 按上述 HTTPS/WSS 方案接通 `https://$domain/health` 与 `wss://$domain/v1/ws`。
- 防火墙/云厂商安全组需放行入方向：$firewallCheck。
- **安全红线**：不要把 SSH 密码、TURN 密码、服务器访问令牌或频道密码提交到任何 Git 仓库。

### 步骤 5：端到端验收（请逐条执行并回报实际输出）
1. `curl -fsS http://127.0.0.1:<信令端口>/health` 预期返回 `ok`
2. `curl -fsS https://$domain/health` 预期返回 `ok`
3. 确认信令端口仅监听 `127.0.0.1`；执行 `curl -s -o /dev/null -w "%{http_code}\\n" https://$domain/v1/ws` 预期返回 `400` 或 `403`（证明路由已直达 `rmsend-server`，而非 404/502）
$coturnVerify

### 完成后请按以下清单交付给我
- 信令服务器 URL：`wss://$domain/v1/ws`
${_strictAuth ? '- 服务器访问令牌（SERVER_ACCESS_TOKEN）：<实际生成值>\n' : ''}$clientCoturnBlock- 一条可直接导入 Rmsend「服务器管理」的配置串（`rmsend://server?d=<base64url无填充JSON>`，字段为 `name`、`serverUrl`、`serverToken`、`stunServers`、`turnUrl`、`turnUsername`、`turnCredential`），并提醒我导入后删除聊天记录，或在 App 内重新导出带安全密码加密的 `rmsend://server?e=...` 备份。
- 建议的私人频道 ID 与强随机密码（用于端到端加密，提醒我仅在自己设备间勾选「私人频道」；分享给朋友时保持「完整服务器令牌」「私人频道标记」「TURN 中继凭据」关闭）
- 后续一键升级命令：$updateCmd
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
                  label: '自建教程',
                  icon: Icons.dns_outlined,
                ),
                RmsendSegmentItem(
                  value: _GuideTab.freeTurn,
                  label: '免费 TURN',
                  icon: Icons.bolt_outlined,
                ),
                RmsendSegmentItem(
                  value: _GuideTab.aiPrompt,
                  label: 'AI 提示词',
                  icon: Icons.auto_awesome_outlined,
                ),
              ],
              selected: _tab,
              onChanged: (next) => setState(() => _tab = next),
            ),
          ),
          const SizedBox(height: 16),
          if (_tab == _GuideTab.manual)
            ..._buildManualGuide(context)
          else if (_tab == _GuideTab.freeTurn)
            ..._buildFreeTurnGuide(context)
          else
            ..._buildAiPromptBuilder(context),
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
        subtitle: '推荐 Ubuntu 22.04 / Debian 12 等主流 Linux，1C1G 或 2C2G 即可流畅运行。',
        child: Text(
          '若想给朋友使用，可让朋友各自部署自己的服务器创建独立频道，也可以分享你的共享频道二维码（共享频道默认绝不同步剪贴板）。',
          style: TextStyle(color: theme.colorScheme.onSurfaceVariant, fontSize: 13),
        ),
      ),
      const SizedBox(height: 12),
      _StepCard(
        number: '2',
        title: '部署 rmsend-server 与 coturn',
        subtitle: '默认拉取预构建镜像 ghcr.io/wikze/rmsend-server:latest，小内存服务器秒级启动（无需编译 Rust）。',
        child: RmsendCodeBlock(
          code:
              'git clone https://github.com/wikze/Rmsend.git\n'
              'cd Rmsend/server/deploy\n'
              'cp .env.example .env\n'
              'cp turnserver.conf.example turnserver.conf\n'
              '# 编辑 .env 和 turnserver.conf，填入公网 IP 与强密码\n'
              'docker compose up -d\n'
              '# 如需源码自编译，取消 docker-compose.yml 中 build: 注释后加 --build\n'
              'curl http://127.0.0.1:3000/health   # 预期输出 ok',
          onCopy: () => _copy(
            'git clone https://github.com/wikze/Rmsend.git\n'
                'cd Rmsend/server/deploy\n'
                'cp .env.example .env\n'
                'cp turnserver.conf.example turnserver.conf\n'
                'docker compose up -d\n'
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
                  '  proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;\n'
                  '  proxy_read_timeout 360s;\n'
                  '}',
              onCopy: () => _copy(
                'location / {\n'
                    '  proxy_pass http://127.0.0.1:3000;\n'
                    '  proxy_http_version 1.1;\n'
                    '  proxy_set_header Upgrade \$http_upgrade;\n'
                    '  proxy_set_header Connection "upgrade";\n'
                    '  proxy_set_header Host \$host;\n'
                    '  proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;\n'
                    '  proxy_read_timeout 360s;\n'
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
        title: '一键生成服务器配置串并导入 Rmsend',
        subtitle: '在服务器终端运行下面一行命令输出 rmsend://server?d=...，直接粘贴到下方按钮即可免手填 6 个参数。',
        child: Builder(
          builder: (context) {
            final domain = _effectiveDomain;
            final ip = _effectiveIp;
            final oneLiner =
                'python3 -c "import base64,json,os; '
                "env=dict(l.strip().split('=',1) for l in open('/opt/rmsend/.env') if '=' in l and not l.startswith('#')); "
                "d={'name':'$domain','serverUrl':'wss://$domain/v1/ws','serverToken':env.get('SERVER_ACCESS_TOKEN',''),"
                "'stunServers':['stun:$ip:3478','stun:stun.miwifi.com:3478'],'turnUrl':'turn:$ip:3478','turnUsername':'rmsend','turnCredential':'<填入TURN密码>'}; "
                "print('rmsend://server?d='+base64.urlsafe_b64encode(json.dumps(d).encode()).decode().rstrip('='))\"";
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                RmsendCodeBlock(
                  code: oneLiner,
                  copyLabel: '复制生成命令',
                  onCopy: () => _copy(oneLiner, '已复制配置串生成命令'),
                ),
                const SizedBox(height: 10),
                Text(
                  '提示：导入完成后建议在「服务器管理 → 导出/备份」生成带安全密码的 rmsend://server?e=... 加密备份；新建频道时会自动复用该服务器，分享给朋友默认仅生成受限单频道票据。',
                  style: TextStyle(fontSize: 12.5, color: Theme.of(context).colorScheme.onSurfaceVariant, height: 1.45),
                ),
                const SizedBox(height: 10),
                FilledButton.tonalIcon(
                  onPressed: () async {
                    await showServerConfigImportDialog(context, context.ref);
                  },
                  icon: const Icon(Icons.link, size: 18),
                  label: const Text('粘贴配置串一键导入服务器'),
                ),
              ],
            );
          },
        ),
      ),
    ];
  }

  List<Widget> _buildFreeTurnGuide(BuildContext context) {
    final theme = Theme.of(context);
    final subtle = theme.colorScheme.onSurfaceVariant;
    const expressTurnMulti = 'free.expressturn.com:3478, free.expressturn.com:3478?transport=tcp';
    return [
      RmsendSectionCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.bolt_outlined, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('免服务器 + 免费 TURN 跨网传大文件', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              '• 免服务器（公共 MQTT）负责加密握手与聊天，遇严格/对称型 NAT 打洞失败时，搭配免费 TURN 即可跨网传大文件（不再受 2MB 托底限制）。\n'
              '• 局域网零损耗：同一 Wi-Fi 下仍优先走原版 LocalSend 局域网直连，不消耗任何 TURN 流量。\n'
              '• 单端配置即够用：WebRTC 通常只需你自己一端填写 TURN，分享频道给朋友时无需暴露凭据也能协助穿透。',
              style: TextStyle(height: 1.5),
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      _StepCard(
        number: '1',
        title: '推荐首选：ExpressTURN（最简单・免绑卡）',
        subtitle: '静态地址 + 账号密码，无需绑定信用卡，几分钟即可在 Rmsend 免服务器或自建频道中开箱即用。',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                RmsendStatusPill(label: '推荐新手', color: Colors.green, icon: Icons.thumb_up_outlined),
                RmsendStatusPill(label: '免绑卡', color: Colors.teal),
                RmsendStatusPill(label: '开箱即用', color: Colors.blue),
              ],
            ),
            const SizedBox(height: 10),
            const Text(
              '1. 打开 https://www.expressturn.com/ 注册免费账号并登录控制台。\n'
              '2. 复制控制台显示的 TURN 服务器（free.expressturn.com:3478）、用户名（<你的用户名>）和密码（<你的密码>）。「密钥」为付费动态密钥功能，直接留空即可。\n'
              '3. 打开 Rmsend「公网频道 → 新建/编辑频道（或服务器管理）→ 展开 STUN / TURN 高级设置」，直接粘贴即可——Rmsend 会自动补全 turn: 前缀。',
              style: TextStyle(fontSize: 13, height: 1.5),
            ),
            const SizedBox(height: 10),
            RmsendCodeBlock(
              code:
                  'TURN 地址（UDP + TCP 双保险，可直接复制）：\n'
                  '$expressTurnMulti\n'
                  'TURN 用户名：<你的用户名>\n'
                  'TURN 密码：<你的密码>',
              copyLabel: '复制 TURN 地址',
              onCopy: () => _copy(expressTurnMulti, '已复制 ExpressTURN UDP+TCP 地址'),
            ),
            const SizedBox(height: 8),
            Text(
              '提示：如需只填一条，直接填 free.expressturn.com:3478 即可。',
              style: TextStyle(fontSize: 12, color: subtle),
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      _StepCard(
        number: '2',
        title: '其他可选：Cloudflare Realtime TURN（1 TB / 月，需绑卡）',
        subtitle: '仅作参考了解；因需绑定支付方式且采用临时动态凭据，新手仍推荐上面的 ExpressTURN。',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                RmsendStatusPill(label: '1 TB / 月免费', color: Colors.orange),
                RmsendStatusPill(label: '需绑卡', color: Colors.blueGrey),
                RmsendStatusPill(label: '动态临时凭据', color: Colors.purple),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              'Cloudflare Realtime（Calls）TURN 提供每月 1,000 GB 免费中继流量并支持 443 端口穿透，'
              '但开通需绑定支付方式，且不提供永久静态密码（需通过 API 定期换取 24~48 小时有效的临时凭据）。'
              '如果不想折腾绑卡和动态凭据，直接使用 ExpressTURN 或自建 coturn 更省心。',
              style: TextStyle(fontSize: 13, color: subtle, height: 1.5),
            ),
          ],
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
            Text(
              '选择部署方式后一键复制，发给具备终端/SSH 能力的 AI 助手即可自动化部署与校验。下方输入框留空则保留占位符。',
              style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant, fontSize: 13),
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
                RmsendSegmentItem(value: _DeployMode.dockerCompose, label: 'Docker（预构建镜像）'),
                RmsendSegmentItem(value: _DeployMode.systemdSource, label: '二进制 + systemd'),
              ],
              selected: _deployMode,
              onChanged: (v) => setState(() => _deployMode = v),
            ),
            const SizedBox(height: 10),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('同时部署 coturn 中继（P2P 失败兜底）', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500)),
              subtitle: const Text('关闭后仅部署信令服务，免开 UDP 3478 与中继端口', style: TextStyle(fontSize: 12)),
              value: _includeCoturn,
              onChanged: (v) => setState(() => _includeCoturn = v),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('强制频道密码与服务器令牌（推荐）', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500)),
              subtitle: const Text('自动生成 SERVER_ACCESS_TOKEN 并启用 REQUIRE_CHANNEL_PASSWORD=true', style: TextStyle(fontSize: 12)),
              value: _strictAuth,
              onChanged: (v) => setState(() => _strictAuth = v),
            ),
            const SizedBox(height: 6),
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
          Text(subtitle, style: TextStyle(fontSize: 13, color: colorScheme.onSurfaceVariant)),
          const SizedBox(height: 10),
          child,
        ],
      ),
    );
  }
}
