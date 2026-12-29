import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/pages/server_profiles_page.dart';
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_app/widget/rmsend_ui.dart';
import 'package:refena_flutter/refena_flutter.dart';

enum _GuideTab { manual, freeTurn, aiPrompt }

/// Self-hosting manual configuration guide and customizable AI deployment prompt generator.
/// Contains strictly generic placeholders — never personal hosts, IPs, tokens, or secrets.
class ServerSetupGuidePage extends StatefulWidget {
  const ServerSetupGuidePage({super.key});

  @override
  State<ServerSetupGuidePage> createState() => _ServerSetupGuidePageState();
}

class _ServerSetupGuidePageState extends State<ServerSetupGuidePage> {
  _GuideTab _tab = _GuideTab.manual;
  bool _includeAdvancedPrompt = true;
  final _domainController = TextEditingController();
  final _ipController = TextEditingController();

  @override
  void dispose() {
    _domainController.dispose();
    _ipController.dispose();
    super.dispose();
  }

  Future<void> _copy(String text, String tip) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) {
      context.showSnackBar(tip);
    }
  }

  String _buildAiPrompt() {
    final domainInput = _domainController.text.trim();
    final ipInput = _ipController.text.trim();
    final envPrefix = domainInput.isNotEmpty ? 'RMSEND_DOMAIN="$domainInput"' : 'RMSEND_PUBLIC_IP="${ipInput.isNotEmpty ? ipInput : '<你的服务器公网IP>'}"';
    final tlsSummary = domainInput.isNotEmpty
        ? "域名 `$domainInput`：Nginx 监听 TCP `3443`（可用 `RMSEND_TLS_PORT=443` 改为 443），Let's Encrypt `shortlived` 域名证书，反代到本机后端端口。"
        : "纯 IP `${ipInput.isNotEmpty ? ipInput : '<你的服务器公网IP>'}`：Nginx 监听 TCP `3443`，Let's Encrypt IP 地址证书（`shortlived` profile，SAN 为 IP），反代到本机后端端口。";

    final advancedSection = _includeAdvancedPrompt
        ? '''
- Cloudflare Tunnel（仅用户明确要求免备案域名入口时）：先把后端部署好（`RMSEND_SKIP_TLS=1` 仅用于本机调试或 Tunnel 回源），再在 Zero Trust 中将 `https://<域名>` 指向 `http://127.0.0.1:<后端端口>`；注意 Tunnel 不代理 UDP，且经 Tunnel 转发大流量较慢，不作为大文件直传主入口。
- Docker Compose（仅在用户明确要求容器化时）：参考仓库 `server/deploy/docker-compose.yml` 与 `.env.example`，镜像 `ghcr.io/wikze/rmsend-server:latest`；Docker 路径不自动获得新版认领/控制面部署输出，需手动配置 `RMSEND_DATA_DIR`、`RMSEND_MASTER_KEY` 卷挂载与 Nginx TLS。
- 手动 cargo 构建（仅无预编译二进制且允许本机编译时）：在仓库根目录执行 `cargo build --release -p server`（小内存机器加 `CARGO_BUILD_JOBS=1`），把 `target/release/server` 命名为 `rmsend-server` 后用 `RMSEND_BINARY=/path/rmsend-server sh install.sh install` 交给脚本托管，不要手写 systemd 配置替代脚本。'''
        : '- 除非我另行要求，否则不要改用 Cloudflare Tunnel、Docker 或手动 cargo 源码部署。';

    return '''
请帮我在一台 Linux 云服务器上部署 Rmsend 服务端（含设备认领与配置同步控制面），使用仓库官方一键脚本 `server/install.sh`，严格不影响服务器上已有的其他业务。

### 目标与默认推荐基线（与当前生产一致）
- 生产基线：**Nginx 终结 TLS（TCP `3443`）+ Let's Encrypt `shortlived` 证书 + 反代本机 `rmsend-server`**，不使用 Cloudflare Tunnel 作为主数据面，也不默认用 Docker。
- 本次证书与入口参数：$tlsSummary
- 脚本自动完成：挑选空闲后端端口（默认从 3000 起）、生成并沿用 `RMSEND_MASTER_KEY`（写入 `/opt/rmsend/.env`，权限 600）、配置 `systemd`（`MemoryMax=256M`、`StateDirectory=rmsend`）、用 acme.sh 签发/复用证书到 `/etc/rmsend/tls/`、写入独立的 `/etc/nginx/conf.d/rmsend-tls.conf`（不会覆盖其他 `.conf` 文件）、启动自检并打印一次性导入串。
- 仓库地址：https://github.com/wikze/Rmsend

### 步骤 1：预检（只读，不改其他业务）
1. 确认是 Linux + systemd（`ps -p 1 -o comm=` 输出 `systemd`）且架构为 `x86_64` 或 `aarch64`（`uname -m`）。
2. 确认 `nginx` 已安装或可通过 apt 安装；确认 `curl`、`openssl` 可用。
3. 确认云安全组/防火墙已放行入方向 TCP `80`（ACME HTTP-01 签发/续期验证）与 TCP `3443`（Rmsend 对外 TLS 入口）。不要关闭或覆盖其他端口的现有 Nginx 配置（例如已有的 443/8443 站点）。

### 步骤 2：准备 `rmsend-server` 二进制与 `install.sh`
在服务器上建一个独立目录（如 `/root/rmsend-deploy`），放入两个文件：
- `rmsend-server`：Linux 服务端二进制（注意：Cargo 编译产物原名是 `server`，必须重命名为 `rmsend-server`）。优先从 `https://github.com/wikze/Rmsend/releases/latest` 下载对应架构（x86_64 / aarch64）的 Linux 二进制并校验 SHA-256（有 `SHA256SUMS` 时用 `sha256sum -c` 或记录哈希后设置 `RMSEND_SHA256`）；若 Release 无对应架构产物，在可信构建机上交叉编译（如 `cargo build --release -p server --target x86_64-unknown-linux-gnu`）后上传 `target/<target>/release/server` 并改名为 `rmsend-server`。
- `install.sh`：仓库中的 `server/install.sh`（上传后执行 `chmod +x install.sh rmsend-server`）。
如果二进制就在本地电脑而服务器无法访问 GitHub，直接用 `scp` 把这两个文件上传到服务器 `/root/rmsend-deploy/` 即可，不要在服务器上临时改脚本。

### 步骤 3：以 root 执行安装
在服务器上执行（必须 root，可用 sudo）：
```bash
cd /root/rmsend-deploy
$envPrefix sh ./install.sh install
```
如需显式指定二进制路径或校验哈希，可加 `RMSEND_BINARY=/path/rmsend-server RMSEND_SHA256=<64位hex>`。
**之后升级**只需把新二进制放到同目录后运行：
`RMSEND_BINARY=./rmsend-server sh ./install.sh upgrade`（脚本会先备份二进制、`.env` 与数据库，自检失败自动回滚）。
如以后域名/证书入口迁移，可用 `sh ./install.sh set-entry-url https://新入口` 更新并同步给在线设备。

### 步骤 4：自检（你自己验证，不要把敏感文件内容贴出来）
1. 从 `/opt/rmsend/.env` 只读取 `SERVER_PORT` 这一项的值（例如 `grep '^SERVER_PORT=' /opt/rmsend/.env | cut -d= -f2`），然后执行 `curl -fsS http://127.0.0.1:<SERVER_PORT>/health`，预期输出 `ok`。**禁止**用 `cat` 把 `.env` 全文输出到对话里。
2. 执行 `curl -fsS https://<脚本输出的服务器地址主机与端口>/.well-known/rmsend`，确认返回 JSON 且包含 `serverId`、`apiVersion`、`claim` 字段，且响应中不包含任何频道列表、密码或密钥。
3. 如果终端状态是 `待认领`，提醒用户**立刻**在手机上完成首次认领，避免认领窗口长时间开放被他人抢注。

### 严格输出规范（给我看的最终回复只能包含这些内容）
安装成功时，**只复述**脚本最后输出的内容，不要添加任何密钥或配置转储：
1. 服务器地址（脚本输出的 `https://...`）
2. 状态（`待认领` 或 `已认领`）
3. 脚本输出的那一条完整的 `rmsend://server?d=...` 链接（原样复制，不要改写或截断）
4. 下一步一句话：「在手机 Rmsend 的添加服务器框里粘贴此链接，或只填服务器地址后完成认领。」（若已认领，则提示我粘贴链接或只填地址后由已有所有者设备批准。）

**绝对禁止**在聊天回复、摘要或代码块中输出：`RMSEND_MASTER_KEY`、master key 明文或 `\$RMSEND_DATA_DIR/master_key` 内容、任何频道密码、设备私钥（`device_sk` / Ed25519 私钥）、`SERVER_ACCESS_TOKEN` 的值。也不要让我把 `.env` 发给你。

### 失败处理规则
任何一步命令返回非零退出码或自检失败时：
- **不要**自行编造修复步骤、不要连续重试改配置、不要跳过 TLS 校验或改用 `RMSEND_SKIP_TLS=1` 掩盖问题。
- **原样贴出最后 30 行报错原文**给我：优先贴脚本终端输出的最后 30 行；如果是服务启动/自检问题，再附上 `journalctl -u rmsend-server -n 30 --no-pager` 的原始输出。
- 贴完日志后停下来等我决定下一步。

### 高级 / 其他方式（备选，不是本次默认）
$advancedSection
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
    final ip = _ipController.text.trim();
    final domain = _domainController.text.trim();
    final installEnv = domain.isNotEmpty ? 'RMSEND_DOMAIN="$domain"' : 'RMSEND_PUBLIC_IP="${ip.isNotEmpty ? ip : '你的服务器公网IP'}"';
    final installCmd = 'chmod +x install.sh rmsend-server\n$installEnv sh install.sh install';
    return [
      RmsendSectionCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.hub_outlined, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('一键脚本部署（推荐）', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              '• 默认基线与当前生产一致：Nginx 监听 TCP 3443 终结 TLS（Let\'s Encrypt IP 证书 shortlived 或域名证书）+ 反代本机 rmsend-server。\n'
              '• 脚本自动挑选空闲后端端口、生成并保护密钥、配置 systemd、签发证书并做公网自检，最后只输出服务器地址、状态和一条一次性导入串。\n'
              '• 首次打开认领窗口后，请在手机上尽快填地址完成认领；认领后新设备需由所有者设备批准。\n'
              '• 局域网优先：两端在同一 Wi-Fi 时仍优先直连传输，兼容原版 LocalSend。',
              style: TextStyle(height: 1.5, fontSize: 13),
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      _StepCard(
        number: '1',
        title: '准备 Linux 服务器并放行端口',
        subtitle: '推荐 Ubuntu 22.04 / 24.04 或 Debian 12（systemd 环境），1C1G 或 2C2G 即可运行。',
        child: Wrap(
          spacing: 8,
          runSpacing: 8,
          children: const [
            RmsendStatusPill(label: 'TCP 3443 (HTTPS/WSS 入口)', color: Colors.blue),
            RmsendStatusPill(label: 'TCP 80 (ACME 签发/续期)', color: Colors.orange),
          ],
        ),
      ),
      const SizedBox(height: 12),
      _StepCard(
        number: '2',
        title: '放置二进制与 install.sh',
        subtitle: '把 Linux 版 rmsend-server 与仓库的 server/install.sh 放在同一目录（如 /root/rmsend-deploy）。',
        child: RmsendCodeBlock(
          code:
              '# 目录内包含：install.sh、rmsend-server（Cargo 产物 server 需改名）\n'
              'curl -fsSLO https://raw.githubusercontent.com/wikze/Rmsend/main/server/install.sh\n'
              'ls -l install.sh rmsend-server',
          onCopy: () => _copy(
            'curl -fsSLO https://raw.githubusercontent.com/wikze/Rmsend/main/server/install.sh\nls -l install.sh rmsend-server',
            '已复制下载命令',
          ),
        ),
      ),
      const SizedBox(height: 12),
      _StepCard(
        number: '3',
        title: '以 root 运行 install.sh install',
        subtitle: '使用公网 IP 签 Let\'s Encrypt IP 证书；有域名也可改用 RMSEND_DOMAIN。',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            RmsendCodeBlock(
              code: installCmd,
              onCopy: () => _copy(installCmd, '已复制安装命令'),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _ipController,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                labelText: '公网 IP（可选，填入后上方命令自动替换）',
                contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _domainController,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                labelText: '域名（可选，填写后优先用域名证书）',
                contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      _StepCard(
        number: '4',
        title: '在手机单框粘贴或填地址完成认领',
        subtitle: '脚本终端最后 4 行只包含：服务器地址、状态、rmsend://server?d=... 导入串、下一步提示。',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '直接把脚本输出的服务器地址或 rmsend://server?d=... 链接粘贴到手机「添加服务器」单框即可。认领窗口打开期间请尽快认领，认领码不会打印在 systemd 日志里。',
              style: TextStyle(fontSize: 13, height: 1.45),
            ),
            const SizedBox(height: 10),
            FilledButton.tonalIcon(
              onPressed: () async {
                await showServerConfigImportDialog(context, context.ref);
              },
              icon: const Icon(Icons.link, size: 18),
              label: const Text('粘贴配置串导入服务器'),
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      RmsendSectionCard(
        child: ExpansionTile(
          tilePadding: EdgeInsets.zero,
          childrenPadding: const EdgeInsets.only(bottom: 8),
          title: const Text('高级 / 其他方式（Cloudflare Tunnel、Docker、手动源码）', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
          children: [
            Text(
              '• 升级：RMSEND_BINARY=./rmsend-server sh install.sh upgrade（先备份再替换，失败自动回滚）；回滚：sh install.sh rollback。\n'
              '• 常用子命令：status、show-config、reopen-claim（撤销全部设备重新认领，慎用）、set-entry-url <https://新地址>。\n'
              '• Cloudflare Tunnel（免备案域名，仅作回源补充）：先在 Zero Trust 中将 https://域名 指向 http://127.0.0.1:<后端端口>；Tunnel 不代理 UDP 且大流量较慢，不建议做主数据面。\n'
              '• Docker Compose（旧版部署模板）：见仓库 server/deploy/docker-compose.yml 与 server/README.md 高级章节；容器路径默认不带一键认领脚本输出。\n'
              '• 手动 cargo 构建：在仓库根目录执行 cargo build --release -p server，把 target/release/server 复制为 rmsend-server 后交给 install.sh 安装。\n'
              '• 详情见 server/README.md。信任模型：频道密码以 AES-256-GCM 密文托管在服务器（RMSEND_MASTER_KEY 权限 600），非零知识；离线设备收不到已失效旧入口地址的变更。',
              style: TextStyle(fontSize: 12.5, color: theme.colorScheme.onSurfaceVariant, height: 1.5),
            ),
          ],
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
              '默认使用与生产一致的 Nginx + Let\'s Encrypt 证书（TCP 3443）与 install.sh 一键脚本。复制给具备终端/SSH 能力的 AI 助手后，它只会把服务器地址和一次性导入链接复述给你。',
              style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant, fontSize: 13),
            ),
            const SizedBox(height: 10),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('提示词附带高级/其他方式说明', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500)),
              subtitle: const Text('在提示词末尾列出 Cloudflare Tunnel / Docker / 手动 cargo 作为备选说明', style: TextStyle(fontSize: 12)),
              value: _includeAdvancedPrompt,
              onChanged: (v) => setState(() => _includeAdvancedPrompt = v),
            ),
            TextField(
              controller: _domainController,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                labelText: '域名（可选；填写则优先用域名证书）',
                contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _ipController,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                labelText: '服务器公网 IP（可选；用于 IP 证书 RMSEND_PUBLIC_IP）',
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
