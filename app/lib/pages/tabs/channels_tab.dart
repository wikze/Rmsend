import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/pages/home_page.dart';
import 'package:localsend_app/pages/home_page_controller.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:localsend_app/widget/custom_icon_button.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:nanoid2/nanoid2.dart';
import 'package:pretty_qr_code/pretty_qr_code.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:uuid/uuid.dart';

const _uuid = Uuid();

/// Tab body for managing password-protected signaling channels (personal & shared).
///
/// When [showHeader] is true, renders a top title bar with message/import/add
/// actions (used directly inside `HomePage`). When false, the parent
/// `Scaffold`'s `AppBar` provides those controls.
class ChannelsTab extends StatefulWidget {
  final bool showHeader;

  const ChannelsTab({
    this.showHeader = true,
    super.key,
  });

  @override
  State<ChannelsTab> createState() => ChannelsTabState();
}

class ChannelsTabState extends State<ChannelsTab> with Refena {
  late int _warnMb;

  @override
  void initState() {
    super.initState();
    _warnMb = ref.read(persistenceProvider).getWanRelayWarnMb();
  }

  Future<void> openAddOrEditDialog([ChannelConfig? existing]) async {
    final saved = await showDialog<ChannelConfig>(
      context: context,
      builder: (dialogContext) => _ChannelEditDialog(existing: existing),
    );
    if (saved == null || !mounted) return;
    if (existing == null) {
      await ref.redux(channelsProvider).dispatchAsync(AddChannelAction(saved));
    } else {
      await ref.redux(channelsProvider).dispatchAsync(UpdateChannelAction(saved));
    }
  }

  Future<void> openImportDialog() async {
    final controller = TextEditingController();
    final imported = await showDialog<ChannelConfig>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('导入频道分享链接'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: controller,
              maxLines: 3,
              decoration: const InputDecoration(
                labelText: 'rmsend://channel?d=...',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () async {
                  final data = await Clipboard.getData(Clipboard.kTextPlain);
                  if (data?.text != null) {
                    controller.text = data!.text!.trim();
                  }
                },
                icon: const Icon(Icons.paste),
                label: const Text('粘贴剪贴板'),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              final parsed = ChannelConfig.tryParseShareUri(controller.text);
              if (parsed == null) {
                dialogContext.showSnackBar('分享链接格式无效');
                return;
              }
              Navigator.of(dialogContext).pop(parsed);
            },
            child: const Text('导入'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (imported != null && mounted) {
      await ref.redux(channelsProvider).dispatchAsync(AddChannelAction(imported));
      if (mounted) {
        context.showSnackBar('已导入频道：${imported.name}');
      }
    }
  }

  Future<void> _editWarnThreshold() async {
    final controller = TextEditingController(text: _warnMb.toString());
    final result = await showDialog<int>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('外网传输大小提醒阈值'),
        content: TextField(
          controller: controller,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(
            labelText: '阈值 (MB)',
            helperText: '超过此大小将弹窗提醒中继流量消耗；设为 0 表示不提醒。',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              final parsed = int.tryParse(controller.text.trim());
              if (parsed != null && parsed >= 0) {
                Navigator.of(dialogContext).pop(parsed);
              }
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (result != null) {
      await ref.read(persistenceProvider).setWanRelayWarnMb(result);
      if (mounted) {
        setState(() => _warnMb = result);
      }
    }
  }

  Future<void> _openShareDialog(ChannelConfig channel) async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => _ChannelShareDialog(channel: channel),
    );
  }

  Future<void> _confirmDelete(ChannelConfig channel) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除频道'),
        content: Text('确定删除频道「${channel.name}」吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await ref.redux(channelsProvider).dispatchAsync(RemoveChannelAction(channel.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final channels = ref.watch(channelsProvider);
    final statuses = ref.watch(signalingProvider.select((s) => s.statuses));
    final unreadCount = ref.watch(channelMessagesProvider.select((s) => s.unreadCount));
    final connectedCount = statuses.values.where((st) => st.phase == ChannelConnectionPhase.connected).length;

    return ResponsiveListView(
      padding: EdgeInsets.symmetric(horizontal: 15, vertical: widget.showHeader ? 24 : 16),
      children: [
        if (widget.showHeader) ...[
          Row(
            children: [
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  '频道',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              Tooltip(
                message: '聊天与剪贴板',
                child: CustomIconButton(
                  onPressed: () => ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.chat)),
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
              ),
              Tooltip(
                message: '导入分享链接',
                child: CustomIconButton(
                  onPressed: openImportDialog,
                  child: const Icon(Icons.qr_code_scanner),
                ),
              ),
              Tooltip(
                message: '添加频道',
                child: CustomIconButton(
                  onPressed: () => openAddOrEditDialog(),
                  child: const Icon(Icons.add),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
        ],
        Card(
          child: ListTile(
            leading: Icon(
              connectedCount > 0 ? Icons.cloud_done : Icons.cloud_outlined,
              color: connectedCount > 0 ? Colors.green : null,
            ),
            title: Text('已连接 $connectedCount / ${channels.length} 个频道'),
            subtitle: Text(_warnMb > 0 ? '外网大文件提醒阈值：${_warnMb}MB' : '外网大文件提醒：已关闭'),
            trailing: TextButton(
              onPressed: _editWarnThreshold,
              child: const Text('设置阈值'),
            ),
          ),
        ),
        const SizedBox(height: 12),
        if (channels.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 16),
            child: Column(
              children: [
                const Icon(Icons.hub_outlined, size: 56, color: Colors.grey),
                const SizedBox(height: 16),
                const Text(
                  '尚未配置公网频道',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                const Text(
                  '添加自己的阿里云信令服务器或导入朋友分享的频道链接，即可实现跨网络传输。\n同局域网设备仍会自动优先走本地直连，且可与原版 LocalSend 局域网互通。',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.grey),
                ),
                const SizedBox(height: 20),
                Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: [
                    FilledButton.icon(
                      onPressed: () => openAddOrEditDialog(),
                      icon: const Icon(Icons.add),
                      label: const Text('添加频道'),
                    ),
                    OutlinedButton.icon(
                      onPressed: openImportDialog,
                      icon: const Icon(Icons.link),
                      label: const Text('导入链接'),
                    ),
                  ],
                ),
              ],
            ),
          )
        else
          ...channels.map((channel) {
            final status = statuses[channel.id] ?? const ChannelConnectionStatus(phase: ChannelConnectionPhase.disconnected);
            return Card(
              margin: const EdgeInsets.only(bottom: 10),
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          channel.isPersonal ? Icons.shield_outlined : Icons.group_outlined,
                          color: channel.isPersonal ? Colors.teal : Theme.of(context).colorScheme.primary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            channel.name,
                            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        Switch(
                          value: channel.enabled,
                          onChanged: (enabled) async {
                            await ref
                                .redux(channelsProvider)
                                .dispatchAsync(
                                  ToggleChannelAction(channelConfigId: channel.id, enabled: enabled),
                                );
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${channel.serverUrl}  ·  频道 ID: ${channel.channelId}',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Colors.grey),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        _StatusBadge(status: status),
                        Chip(
                          visualDensity: VisualDensity.compact,
                          label: Text(channel.isPersonal ? '私人频道' : '共享频道'),
                        ),
                        if (channel.turnUrl.trim().isNotEmpty)
                          const Chip(
                            visualDensity: VisualDensity.compact,
                            label: Text('TURN'),
                          ),
                      ],
                    ),
                    if (status.errorMessage != null && status.phase != ChannelConnectionPhase.connected) ...[
                      const SizedBox(height: 6),
                      Text(
                        status.errorMessage!,
                        style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.error),
                      ),
                    ],
                    const SizedBox(height: 6),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        TextButton.icon(
                          onPressed: () {
                            ref.notifier(chatSelectionProvider).selectRoom(channel.id);
                            ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.chat));
                          },
                          icon: const Icon(Icons.chat_bubble_outline, size: 18),
                          label: const Text('聊天'),
                        ),
                        TextButton.icon(
                          onPressed: () => _openShareDialog(channel),
                          icon: const Icon(Icons.qr_code_2, size: 18),
                          label: const Text('分享'),
                        ),
                        TextButton.icon(
                          onPressed: () => openAddOrEditDialog(channel),
                          icon: const Icon(Icons.edit_outlined, size: 18),
                          label: const Text('编辑'),
                        ),
                        IconButton(
                          tooltip: '删除',
                          onPressed: () => _confirmDelete(channel),
                          icon: const Icon(Icons.delete_outline),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          }),
      ],
    );
  }
}

class _StatusBadge extends StatelessWidget {
  final ChannelConnectionStatus status;

  const _StatusBadge({required this.status});

  @override
  Widget build(BuildContext context) {
    final (color, text) = switch (status.phase) {
      ChannelConnectionPhase.connected => (Colors.green, '已连接 (${status.peerCount}台设备)'),
      ChannelConnectionPhase.connecting => (Colors.orange, '连接中...'),
      ChannelConnectionPhase.authFailed => (Colors.red, '鉴权失败'),
      ChannelConnectionPhase.error => (Colors.redAccent, '连接异常'),
      ChannelConnectionPhase.disconnected => (Colors.grey, '已停用'),
    };
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 6),
        Text(
          text,
          style: TextStyle(fontSize: 12, color: color, fontWeight: FontWeight.w500),
        ),
      ],
    );
  }
}

class _ChannelEditDialog extends StatefulWidget {
  final ChannelConfig? existing;

  const _ChannelEditDialog({this.existing});

  @override
  State<_ChannelEditDialog> createState() => _ChannelEditDialogState();
}

class _ChannelEditDialogState extends State<_ChannelEditDialog> {
  late final TextEditingController _nameController;
  late final TextEditingController _serverController;
  late final TextEditingController _channelIdController;
  late final TextEditingController _passwordController;
  late final TextEditingController _serverTokenController;
  late final TextEditingController _stunController;
  late final TextEditingController _turnUrlController;
  late final TextEditingController _turnUserController;
  late final TextEditingController _turnCredController;
  late bool _isPersonal;
  bool _obscurePassword = true;
  String? _validationError;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _nameController = TextEditingController(text: e?.name ?? '');
    _serverController = TextEditingController(text: e?.serverUrl ?? 'wss://');
    _channelIdController = TextEditingController(text: e?.channelId ?? nanoid(length: 10));
    _passwordController = TextEditingController(text: e?.password ?? '');
    _serverTokenController = TextEditingController(text: e?.serverToken ?? '');
    _stunController = TextEditingController(text: (e?.stunServers ?? defaultStunServers).join(', '));
    _turnUrlController = TextEditingController(text: e?.turnUrl ?? '');
    _turnUserController = TextEditingController(text: e?.turnUsername ?? '');
    _turnCredController = TextEditingController(text: e?.turnCredential ?? '');
    _isPersonal = e?.isPersonal ?? true;
  }

  @override
  void dispose() {
    _nameController.dispose();
    _serverController.dispose();
    _channelIdController.dispose();
    _passwordController.dispose();
    _serverTokenController.dispose();
    _stunController.dispose();
    _turnUrlController.dispose();
    _turnUserController.dispose();
    _turnCredController.dispose();
    super.dispose();
  }

  void _save() {
    final serverUrl = _serverController.text.trim();
    final channelId = _channelIdController.text.trim();
    if (!ChannelConfig.isValidServerUrl(serverUrl)) {
      setState(() => _validationError = '服务器地址需以 ws:// 或 wss:// 开头');
      return;
    }
    if (!ChannelConfig.isValidChannelId(channelId)) {
      setState(() => _validationError = '频道 ID 仅支持 1-64 位字母、数字、- 和 _');
      return;
    }

    final name = _nameController.text.trim().isEmpty ? channelId : _nameController.text.trim();
    final stuns = _stunController.text.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();

    Navigator.of(context).pop(
      ChannelConfig(
        id: widget.existing?.id ?? _uuid.v4(),
        name: name,
        serverUrl: serverUrl,
        channelId: channelId,
        password: _passwordController.text,
        serverToken: _serverTokenController.text.trim(),
        isPersonal: _isPersonal,
        enabled: widget.existing?.enabled ?? true,
        stunServers: stuns.isNotEmpty ? stuns : List<String>.from(defaultStunServers),
        turnUrl: _turnUrlController.text.trim(),
        turnUsername: _turnUserController.text.trim(),
        turnCredential: _turnCredController.text,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.existing == null ? '添加公网频道' : '编辑公网频道'),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: _nameController,
                decoration: const InputDecoration(labelText: '频道名称（如：我的私人频道）'),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _serverController,
                decoration: const InputDecoration(
                  labelText: '信令服务器 URL',
                  hintText: 'wss://rmsend.example.com/v1/ws',
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _channelIdController,
                      decoration: const InputDecoration(labelText: '频道 ID'),
                    ),
                  ),
                  IconButton(
                    tooltip: '随机生成',
                    onPressed: () {
                      _channelIdController.text = nanoid(length: 10);
                    },
                    icon: const Icon(Icons.casino_outlined),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _passwordController,
                obscureText: _obscurePassword,
                decoration: InputDecoration(
                  labelText: '频道密码（用于端到端加密与鉴权）',
                  suffixIcon: IconButton(
                    onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
                    icon: Icon(_obscurePassword ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _serverTokenController,
                decoration: const InputDecoration(
                  labelText: '服务器访问令牌（可选）',
                  helperText: '仅当服务端设置了 SERVER_ACCESS_TOKEN 时填写',
                ),
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('私人频道（个人设备专用）'),
                subtitle: const Text('仅私人频道允许自动剪贴板同步，共享频道绝不同步剪贴板'),
                value: _isPersonal,
                onChanged: (v) => setState(() => _isPersonal = v),
              ),
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: const Text('STUN / TURN 高级设置'),
                children: [
                  TextField(
                    controller: _stunController,
                    decoration: const InputDecoration(
                      labelText: 'STUN 服务器（逗号分隔）',
                      hintText: 'stun:host:3478, stun:stun.miwifi.com:3478',
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _turnUrlController,
                    decoration: const InputDecoration(
                      labelText: 'TURN 地址（可选，用于中继兜底）',
                      hintText: 'turn:host:3478',
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _turnUserController,
                    decoration: const InputDecoration(labelText: 'TURN 用户名（可选）'),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _turnCredController,
                    decoration: const InputDecoration(labelText: 'TURN 密码（可选）'),
                  ),
                  const SizedBox(height: 8),
                ],
              ),
              if (_validationError != null) ...[
                const SizedBox(height: 8),
                Text(
                  _validationError!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error, fontSize: 12),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _save,
          child: const Text('保存'),
        ),
      ],
    );
  }
}

class _ChannelShareDialog extends StatefulWidget {
  final ChannelConfig channel;

  const _ChannelShareDialog({required this.channel});

  @override
  State<_ChannelShareDialog> createState() => _ChannelShareDialogState();
}

class _ChannelShareDialogState extends State<_ChannelShareDialog> {
  bool _includePersonalFlag = false;

  @override
  Widget build(BuildContext context) {
    final shareUri = widget.channel.toShareUri(includePersonalFlag: _includePersonalFlag);
    return AlertDialog(
      title: Text('分享频道：${widget.channel.name}'),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(12),
              ),
              child: SizedBox(
                width: 200,
                height: 200,
                child: PrettyQrView.data(data: shareUri),
              ),
            ),
            const SizedBox(height: 12),
            if (widget.channel.isPersonal)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('包含私人频道标记'),
                subtitle: const Text('默认关闭，分享给朋友时更安全；仅在导入自己的设备时开启'),
                value: _includePersonalFlag,
                onChanged: (v) => setState(() => _includePersonalFlag = v),
              ),
            SelectableText(
              shareUri,
              maxLines: 2,
              style: const TextStyle(fontSize: 11, color: Colors.grey),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
        FilledButton.icon(
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: shareUri));
            if (context.mounted) {
              context.showSnackBar('已复制频道分享链接');
            }
          },
          icon: const Icon(Icons.copy, size: 18),
          label: const Text('复制链接'),
        ),
      ],
    );
  }
}
