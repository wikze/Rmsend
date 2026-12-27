import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/pages/home_page.dart';
import 'package:localsend_app/pages/home_page_controller.dart';
import 'package:localsend_app/pages/server_setup_guide_page.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart';
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:localsend_app/widget/custom_icon_button.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_app/widget/rmsend_ui.dart';
import 'package:nanoid2/nanoid2.dart';
import 'package:pretty_qr_code/pretty_qr_code.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';
import 'package:uuid/uuid.dart';

const _uuid = Uuid();

enum _DuplicateImportChoice {
  overwrite,
  keepBoth,
}

/// Tab body for managing password-protected signaling channels (personal & shared).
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

  bool get _isAndroid => defaultTargetPlatform == TargetPlatform.android;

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

  Future<void> _importParsedChannel(ChannelConfig parsed, {required String sourceLabel}) async {
    final existing = ref.read(channelsProvider).firstWhereOrNull((c) => c.matchesEndpoint(parsed));
    if (existing == null) {
      await ref.redux(channelsProvider).dispatchAsync(AddChannelAction(parsed));
      if (mounted) {
        context.showSnackBar('已$sourceLabel导入频道：${parsed.name}');
      }
      return;
    }

    final choice = await showDialog<_DuplicateImportChoice>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('发现已有相同频道'),
        content: Text(
          '本地已存在相同服务器与频道 ID 的配置：\n'
          '• 现有名称：${existing.name}\n'
          '• 频道 ID：${existing.channelId}\n'
          '• 服务器：${existing.serverUrl}\n\n'
          '是否用新导入的配置覆盖更新（会保留原有聊天记录）？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(_DuplicateImportChoice.keepBoth),
            child: const Text('保留两份'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(_DuplicateImportChoice.overwrite),
            child: const Text('覆盖更新'),
          ),
        ],
      ),
    );
    if (!mounted || choice == null) {
      return;
    }

    if (choice == _DuplicateImportChoice.overwrite) {
      await ref
          .redux(channelsProvider)
          .dispatchAsync(
            UpdateChannelAction(parsed.copyWith(id: existing.id, enabled: existing.enabled)),
          );
      if (mounted) {
        context.showSnackBar('已更新频道：${parsed.name}');
      }
    } else {
      await ref.redux(channelsProvider).dispatchAsync(AddChannelAction(parsed));
      if (mounted) {
        context.showSnackBar('已新增频道：${parsed.name}');
      }
    }
  }

  Future<void> openScanQrImport() async {
    final raw = await scanQrCodeAndroid();
    if (raw == null || !mounted) return;
    final parsed = ChannelConfig.tryParseShareUri(raw);
    if (parsed == null) {
      context.showSnackBar('二维码不是有效的 Rmsend 频道分享链接');
      return;
    }
    await _importParsedChannel(parsed, sourceLabel: '扫码');
  }

  Future<void> openImportDialog() async {
    final controller = TextEditingController();
    final imported = await showDialog<ChannelConfig>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('导入频道分享链接'),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: controller,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: 'rmsend://channel?d=...',
                  contentPadding: EdgeInsets.all(12),
                ),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  TextButton.icon(
                    onPressed: () async {
                      final data = await Clipboard.getData(Clipboard.kTextPlain);
                      if (data?.text != null) {
                        controller.text = data!.text!.trim();
                      }
                    },
                    icon: const Icon(Icons.paste, size: 18),
                    label: const Text('粘贴剪贴板'),
                  ),
                  if (_isAndroid)
                    TextButton.icon(
                      onPressed: () async {
                        Navigator.of(dialogContext).pop();
                        await openScanQrImport();
                      },
                      icon: const Icon(Icons.qr_code_scanner, size: 18),
                      label: const Text('直接扫码'),
                    ),
                ],
              ),
            ],
          ),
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
      await _importParsedChannel(imported, sourceLabel: '');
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
            contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 12),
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
    final unreadCount = ref.watch(channelMessagesProvider.select((s) => s.chatUnreadCount));
    final connectedCount = statuses.values.where((st) => st.phase == ChannelConnectionPhase.connected).length;
    final theme = Theme.of(context);

    return ResponsiveListView(
      padding: EdgeInsets.symmetric(horizontal: 15, vertical: widget.showHeader ? 20 : 16),
      children: [
        if (widget.showHeader) ...[
          Row(
            children: [
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  '频道',
                  style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              Tooltip(
                message: '部署教程与 AI 提示词',
                child: CustomIconButton(
                  onPressed: () async => await context.push(() => const ServerSetupGuidePage()),
                  child: const Icon(Icons.menu_book_outlined),
                ),
              ),
              Tooltip(
                message: '聊天与剪贴板',
                child: CustomIconButton(
                  onPressed: () => ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.chat)),
                  child: Badge.count(
                    count: unreadCount,
                    isLabelVisible: unreadCount > 0,
                    child: const Icon(Icons.chat_bubble_outline),
                  ),
                ),
              ),
              if (_isAndroid)
                Tooltip(
                  message: '扫码添加频道',
                  child: CustomIconButton(
                    onPressed: openScanQrImport,
                    child: const Icon(Icons.qr_code_scanner),
                  ),
                ),
              Tooltip(
                message: '导入分享链接',
                child: CustomIconButton(
                  onPressed: openImportDialog,
                  child: const Icon(Icons.link),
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
          const SizedBox(height: 14),
        ],
        RmsendSectionCard(
          child: Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: (connectedCount > 0 ? Colors.green : theme.colorScheme.primary).withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  connectedCount > 0 ? Icons.cloud_done_outlined : Icons.cloud_outlined,
                  color: connectedCount > 0 ? Colors.green : theme.colorScheme.primary,
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '已连接 $connectedCount / ${channels.length} 个频道',
                      style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _warnMb > 0 ? '外网大文件提醒阈值：${_warnMb}MB' : '外网大文件提醒：已关闭',
                      style: theme.textTheme.bodySmall?.copyWith(color: Colors.grey),
                    ),
                  ],
                ),
              ),
              TextButton(
                onPressed: _editWarnThreshold,
                child: const Text('设置阈值'),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (_isAndroid)
              FilledButton.tonalIcon(
                onPressed: openScanQrImport,
                icon: const Icon(Icons.qr_code_scanner, size: 18),
                label: const Text('扫码添加'),
              ),
            FilledButton.tonalIcon(
              onPressed: () => openAddOrEditDialog(),
              icon: const Icon(Icons.add, size: 18),
              label: const Text('添加频道'),
            ),
            OutlinedButton.icon(
              onPressed: openImportDialog,
              icon: const Icon(Icons.link, size: 18),
              label: const Text('导入链接'),
            ),
            OutlinedButton.icon(
              onPressed: () async => await context.push(() => const ServerSetupGuidePage()),
              icon: const Icon(Icons.menu_book_outlined, size: 18),
              label: const Text('部署教程'),
            ),
          ],
        ),
        const SizedBox(height: 12),
        if (channels.isEmpty)
          RmsendSectionCard(
            padding: const EdgeInsets.symmetric(vertical: 36, horizontal: 20),
            child: Column(
              children: [
                Icon(Icons.hub_outlined, size: 52, color: theme.colorScheme.primary.withValues(alpha: 0.7)),
                const SizedBox(height: 14),
                const Text(
                  '尚未配置公网频道',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                const Text(
                  '添加自建信令服务器或扫码导入朋友分享的频道，即可跨网络传文件与消息。\n同局域网设备会自动优先直连，且 100% 兼容原版 LocalSend。',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.grey, fontSize: 13, height: 1.45),
                ),
                const SizedBox(height: 20),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: [
                    if (_isAndroid)
                      FilledButton.icon(
                        onPressed: openScanQrImport,
                        icon: const Icon(Icons.qr_code_scanner, size: 18),
                        label: const Text('扫码添加'),
                      ),
                    FilledButton.tonalIcon(
                      onPressed: () => openAddOrEditDialog(),
                      icon: const Icon(Icons.add, size: 18),
                      label: const Text('手动添加'),
                    ),
                    OutlinedButton.icon(
                      onPressed: openImportDialog,
                      icon: const Icon(Icons.link, size: 18),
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
            final (statusColor, statusText) = switch (status.phase) {
              ChannelConnectionPhase.connected => (Colors.green, '已连接 · ${status.peerCount} 台在线'),
              ChannelConnectionPhase.connecting => (Colors.orange, '连接中...'),
              ChannelConnectionPhase.authFailed => (Colors.red, '鉴权失败'),
              ChannelConnectionPhase.error => (Colors.redAccent, '连接异常'),
              ChannelConnectionPhase.disconnected => (Colors.grey, '已停用'),
            };
            return RmsendSectionCard(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.fromLTRB(14, 14, 14, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          color: (channel.isPersonal ? Colors.teal : theme.colorScheme.primary).withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(
                          channel.isPersonal ? Icons.shield_outlined : Icons.group_outlined,
                          size: 20,
                          color: channel.isPersonal ? Colors.teal : theme.colorScheme.primary,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              channel.name,
                              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '${channel.serverUrl}  ·  ID: ${channel.channelId}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 11.5, color: Colors.grey, fontFamily: 'monospace'),
                            ),
                          ],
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
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      RmsendStatusPill(label: statusText, color: statusColor, showDot: true),
                      RmsendStatusPill(
                        label: channel.isPersonal ? '私人频道' : '共享频道',
                        color: channel.isPersonal ? Colors.teal : Colors.orange,
                        icon: channel.isPersonal ? Icons.lock_outline : Icons.group_outlined,
                      ),
                      if (channel.turnUrl.trim().isNotEmpty) const RmsendStatusPill(label: 'TURN 中继', color: Colors.blueGrey),
                    ],
                  ),
                  if (status.errorMessage != null && status.phase != ChannelConnectionPhase.connected) ...[
                    const SizedBox(height: 8),
                    Text(
                      status.errorMessage!,
                      style: TextStyle(fontSize: 12, color: theme.colorScheme.error),
                    ),
                  ],
                  const SizedBox(height: 8),
                  Divider(height: 1, color: theme.colorScheme.outlineVariant.withValues(alpha: 0.45)),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      if (channel.enabled && (status.phase == ChannelConnectionPhase.authFailed || status.phase == ChannelConnectionPhase.error))
                        TextButton.icon(
                          style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                          onPressed: () {
                            ref.redux(signalingProvider).dispatch(ReconnectChannelAction(channel.id));
                          },
                          icon: const Icon(Icons.refresh, size: 17),
                          label: const Text('重试'),
                        ),
                      TextButton.icon(
                        style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                        onPressed: () {
                          ref.notifier(chatSelectionProvider).selectRoom(channel.id);
                          ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.chat));
                        },
                        icon: const Icon(Icons.chat_bubble_outline, size: 17),
                        label: const Text('聊天'),
                      ),
                      TextButton.icon(
                        style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                        onPressed: () => _openShareDialog(channel),
                        icon: const Icon(Icons.qr_code_2, size: 17),
                        label: const Text('分享'),
                      ),
                      TextButton.icon(
                        style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                        onPressed: () => openAddOrEditDialog(channel),
                        icon: const Icon(Icons.edit_outlined, size: 17),
                        label: const Text('编辑'),
                      ),
                      IconButton(
                        tooltip: '删除',
                        visualDensity: VisualDensity.compact,
                        onPressed: () => _confirmDelete(channel),
                        icon: const Icon(Icons.delete_outline, size: 19),
                      ),
                    ],
                  ),
                ],
              ),
            );
          }),
        const SizedBox(height: 12),
        RmsendSectionCard(
          onTap: () async => await context.push(() => const ServerSetupGuidePage()),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: theme.colorScheme.primary.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(Icons.auto_awesome_outlined, color: theme.colorScheme.primary, size: 20),
              ),
              const SizedBox(width: 12),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('自建服务器教程与 AI 自动化提示词', style: TextStyle(fontWeight: FontWeight.w600)),
                    SizedBox(height: 2),
                    Text('包含手动部署步骤及一键复制给 AI 自动配置的完整提示词', style: TextStyle(fontSize: 12, color: Colors.grey)),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right, color: Colors.grey),
            ],
          ),
        ),
        const SizedBox(height: 36),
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

  InputDecoration _fieldDecoration(String label, {String? hintText, String? helperText, Widget? suffixIcon}) {
    return InputDecoration(
      labelText: label,
      hintText: hintText,
      helperText: helperText,
      suffixIcon: suffixIcon,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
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
                decoration: _fieldDecoration('频道名称（如：我的私人频道）'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _serverController,
                decoration: _fieldDecoration('信令服务器 URL', hintText: 'wss://rmsend.example.com/v1/ws'),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _channelIdController,
                      decoration: _fieldDecoration('频道 ID'),
                    ),
                  ),
                  const SizedBox(width: 6),
                  IconButton.filledTonal(
                    tooltip: '随机生成',
                    onPressed: () {
                      _channelIdController.text = nanoid(length: 10);
                    },
                    icon: const Icon(Icons.casino_outlined, size: 20),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _passwordController,
                obscureText: _obscurePassword,
                decoration: _fieldDecoration(
                  '频道密码（用于端到端加密与鉴权）',
                  suffixIcon: IconButton(
                    onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
                    icon: Icon(_obscurePassword ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _serverTokenController,
                decoration: _fieldDecoration(
                  '服务器访问令牌（可选）',
                  helperText: '仅当服务端设置了 SERVER_ACCESS_TOKEN 时填写',
                ),
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('私人频道（个人设备专用）'),
                subtitle: const Text('仅私人频道允许剪贴板同步，共享频道绝不同步'),
                value: _isPersonal,
                onChanged: (v) => setState(() => _isPersonal = v),
              ),
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: const Text('STUN / TURN 高级设置'),
                children: [
                  const SizedBox(height: 4),
                  TextField(
                    controller: _stunController,
                    decoration: _fieldDecoration('STUN 服务器（逗号分隔）', hintText: 'stun:host:3478, stun:stun.miwifi.com:3478'),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _turnUrlController,
                    decoration: _fieldDecoration('TURN 地址（可选，用于中继兜底）', hintText: 'turn:host:3478'),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _turnUserController,
                    decoration: _fieldDecoration('TURN 用户名（可选）'),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _turnCredController,
                    decoration: _fieldDecoration('TURN 密码（可选）'),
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
  bool _includeTurn = false;

  @override
  Widget build(BuildContext context) {
    final hasTurn = widget.channel.turnUrl.trim().isNotEmpty;
    final shareUri = widget.channel.toShareUri(
      includePersonalFlag: _includePersonalFlag,
      includeTurn: hasTurn && _includeTurn,
    );
    return AlertDialog(
      title: Text('分享频道：${widget.channel.name}'),
      content: SizedBox(
        width: 320,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(14),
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
              if (hasTurn)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('包含 TURN 中继凭据'),
                  subtitle: const Text('默认关闭（仅 P2P 直连），避免中继流量被长期消耗；仅在无法直连或导入自己设备时开启'),
                  value: _includeTurn,
                  onChanged: (v) => setState(() => _includeTurn = v),
                ),
              SelectableText(
                shareUri,
                maxLines: 2,
                style: const TextStyle(fontSize: 11, color: Colors.grey),
              ),
            ],
          ),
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
