import 'dart:async';

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/model/persistence/channel_text_message.dart';
import 'package:localsend_app/pages/channels_page.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/provider/network/webrtc/clipboard_sync_service.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart';
import 'package:localsend_app/util/system_date_time_formatter.dart';
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';

/// Opens a compact dialog to send a quick copyable text message to a channel peer.
Future<void> showQuickSendTextDialog({
  required BuildContext context,
  required Ref ref,
  required Device target,
}) async {
  final sigChannel = target.channels.whereType<SignalingChannel>().firstOrNull;
  if (sigChannel == null || target.signalingId == null) {
    context.showSnackBar('该设备未连接公网频道');
    return;
  }

  final controller = TextEditingController();
  final text = await showDialog<String>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text('发信息给 ${target.alias}'),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '频道：${sigChannel.channelName}（端到端加密，支持离线暂存）',
              style: Theme.of(dialogContext).textTheme.bodySmall?.copyWith(color: Colors.grey),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: controller,
              autofocus: true,
              maxLines: 5,
              minLines: 2,
              decoration: const InputDecoration(
                hintText: '输入或粘贴要发送到对方一键复制的文字...',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton.icon(
          onPressed: () async {
            final data = await Clipboard.getData(Clipboard.kTextPlain);
            if (data?.text != null && data!.text!.isNotEmpty && dialogContext.mounted) {
              Navigator.of(dialogContext).pop(data.text!);
            }
          },
          icon: const Icon(Icons.paste, size: 18),
          label: const Text('粘贴并发送'),
        ),
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(controller.text),
          child: const Text('发送'),
        ),
      ],
    ),
  );
  controller.dispose();

  if (text == null || text.trim().isEmpty || !context.mounted) {
    return;
  }

  final error = await sendChannelTextMessage(
    ref: ref,
    channelConfigId: sigChannel.channelConfigId,
    text: text,
    kind: ChannelMessageKind.text,
    targetSignalingId: target.signalingId,
    targetFingerprint: target.fingerprint,
    storeOffline: true,
  );
  if (!context.mounted) return;
  context.showSnackBar(error ?? '已发送给 ${target.alias}');
}

class _ComposeTarget {
  final String key;
  final String label;
  final String channelConfigId;
  final String? targetSignalingId;
  final String? targetFingerprint;

  const _ComposeTarget({
    required this.key,
    required this.label,
    required this.channelConfigId,
    this.targetSignalingId,
    this.targetFingerprint,
  });
}

/// Inbox and composer for channel text messages and personal-channel clipboard sync.
class ChannelMessagesPage extends StatefulWidget {
  const ChannelMessagesPage({super.key});

  @override
  State<ChannelMessagesPage> createState() => _ChannelMessagesPageState();
}

class _ChannelMessagesPageState extends State<ChannelMessagesPage> with Refena {
  final _inputController = TextEditingController();
  String? _selectedTargetKey;
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    ensureRef((ref) {
      ref.redux(channelMessagesProvider).dispatch(MarkAllChannelMessagesReadAction());
    });
  }

  @override
  void dispose() {
    _inputController.dispose();
    super.dispose();
  }

  List<_ComposeTarget> _buildTargets() {
    final channels = ref.watch(channelsProvider);
    final connections = ref.watch(signalingProvider.select((s) => s.connections));
    final devices = ref.watch(nearbyDevicesProvider).allDevices.values;

    final targets = <_ComposeTarget>[];
    for (final ch in channels) {
      if (ch.enabled && connections.containsKey(ch.id)) {
        targets.add(
          _ComposeTarget(
            key: 'ch:${ch.id}',
            label: '频道全体：${ch.name}（含离线暂存）',
            channelConfigId: ch.id,
          ),
        );
      }
    }
    for (final device in devices) {
      if (device.signalingId == null) continue;
      for (final sig in device.channels.whereType<SignalingChannel>()) {
        if (connections.containsKey(sig.channelConfigId)) {
          targets.add(
            _ComposeTarget(
              key: 'peer:${sig.channelConfigId}:${device.signalingId}',
              label: '设备：${device.alias} · ${sig.channelName}',
              channelConfigId: sig.channelConfigId,
              targetSignalingId: device.signalingId,
              targetFingerprint: device.fingerprint,
            ),
          );
        }
      }
    }
    return targets;
  }

  Future<void> _send(_ComposeTarget target) async {
    final text = _inputController.text;
    if (text.trim().isEmpty || _sending) {
      return;
    }
    setState(() => _sending = true);
    final error = await sendChannelTextMessage(
      ref: ref,
      channelConfigId: target.channelConfigId,
      text: text,
      kind: ChannelMessageKind.text,
      targetSignalingId: target.targetSignalingId,
      targetFingerprint: target.targetFingerprint,
      storeOffline: true,
    );
    if (!mounted) return;
    setState(() => _sending = false);
    if (error != null) {
      context.showSnackBar(error);
    } else {
      _inputController.clear();
      context.showSnackBar('消息已发送');
    }
  }

  Future<void> _pushLocalClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || text.trim().isEmpty) {
      if (mounted) {
        context.showSnackBar('本机剪贴板为空');
      }
      return;
    }
    ref.read(clipboardSyncProvider).markLocalClipboardKnown(text);
    final count = await pushClipboardToPersonalChannels(ref: ref, text: text);
    if (!mounted) return;
    context.showSnackBar(
      count > 0 ? '已推送到 $count 个私人频道' : '当前没有已连接的私人频道',
    );
  }

  Future<void> _copyMessage(ChannelTextMessage msg) async {
    ref.read(clipboardSyncProvider).markLocalClipboardKnown(msg.text);
    await Clipboard.setData(ClipboardData(text: msg.text));
    if (mounted) {
      context.showSnackBar('已复制到剪贴板');
    }
  }

  @override
  Widget build(BuildContext context) {
    final msgState = ref.watch(channelMessagesProvider);
    final targets = _buildTargets();
    final activeTarget = targets.firstWhereOrNull((t) => t.key == _selectedTargetKey) ?? targets.firstOrNull;

    return Scaffold(
      appBar: AppBar(
        title: const Text('消息与剪贴板'),
        actions: [
          IconButton(
            tooltip: '公网频道管理',
            icon: const Icon(Icons.cloud_outlined),
            onPressed: () async => await context.push(() => const ChannelsPage()),
          ),
          if (msgState.messages.isNotEmpty)
            IconButton(
              tooltip: '清空记录',
              icon: const Icon(Icons.delete_sweep_outlined),
              onPressed: () => ref.redux(channelMessagesProvider).dispatch(ClearChannelMessagesAction()),
            ),
        ],
      ),
      body: ResponsiveListView(
        padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Column(
                children: [
                  SwitchListTile(
                    title: const Text('私人频道自动同步剪贴板'),
                    subtitle: const Text('仅在「私人频道」生效，共享频道绝不同步'),
                    value: msgState.autoClipboardSyncEnabled,
                    onChanged: (v) async {
                      await ref.redux(channelMessagesProvider).dispatchAsync(SetAutoClipboardSyncAction(v));
                    },
                  ),
                  SwitchListTile(
                    title: const Text('自动写入收到的私人剪贴板'),
                    subtitle: const Text('实时收到来自私人频道的剪贴板更新时自动写入本机'),
                    value: msgState.autoCopyIncomingClipboard,
                    onChanged: (v) async {
                      await ref.redux(channelMessagesProvider).dispatchAsync(SetAutoCopyIncomingClipboardAction(v));
                    },
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                    child: Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      children: [
                        FilledButton.tonalIcon(
                          onPressed: _pushLocalClipboard,
                          icon: const Icon(Icons.upload_outlined, size: 18),
                          label: const Text('立即推送本机剪贴板'),
                        ),
                        if (defaultTargetPlatform == TargetPlatform.android)
                          OutlinedButton.icon(
                            onPressed: () async {
                              final granted = await requestNotificationPermissionAndroid();
                              if (context.mounted) {
                                context.showSnackBar(granted ? '已开启通知栏一键复制' : '未授予通知权限');
                              }
                            },
                            icon: const Icon(Icons.notifications_outlined, size: 18),
                            label: const Text('开启通知一键复制'),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('发送文字（对方一键复制）', style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 10),
                  if (targets.isEmpty)
                    Row(
                      children: [
                        const Expanded(
                          child: Text('当前没有已连接的公网频道，请先配置并连接频道。', style: TextStyle(color: Colors.grey)),
                        ),
                        TextButton(
                          onPressed: () async => await context.push(() => const ChannelsPage()),
                          child: const Text('去配置'),
                        ),
                      ],
                    )
                  else ...[
                    DropdownButtonFormField<String>(
                      initialValue: activeTarget?.key,
                      decoration: const InputDecoration(
                        labelText: '发送目标',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                      items: targets
                          .map(
                            (t) => DropdownMenuItem(
                              value: t.key,
                              child: Text(t.label, overflow: TextOverflow.ellipsis),
                            ),
                          )
                          .toList(),
                      onChanged: (value) => setState(() => _selectedTargetKey = value),
                    ),
                    const SizedBox(height: 10),
                    CallbackShortcuts(
                      bindings: {
                        const SingleActivator(LogicalKeyboardKey.enter, control: true): () {
                          if (activeTarget != null) {
                            unawaited(_send(activeTarget));
                          }
                        },
                      },
                      child: TextField(
                        controller: _inputController,
                        minLines: 2,
                        maxLines: 5,
                        decoration: InputDecoration(
                          hintText: '输入文字或链接（Ctrl+Enter 发送）',
                          border: const OutlineInputBorder(),
                          suffixIcon: IconButton(
                            tooltip: '粘贴',
                            icon: const Icon(Icons.paste),
                            onPressed: () async {
                              final data = await Clipboard.getData(Clipboard.kTextPlain);
                              if (data?.text != null) {
                                _inputController.text = data!.text!;
                              }
                            },
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Align(
                      alignment: Alignment.centerRight,
                      child: FilledButton.icon(
                        onPressed: activeTarget == null || _sending ? null : () => _send(activeTarget),
                        icon: const Icon(Icons.send, size: 18),
                        label: const Text('发送消息'),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          if (msgState.messages.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 36, horizontal: 16),
              child: Column(
                children: [
                  Icon(Icons.chat_bubble_outline, size: 48, color: Colors.grey),
                  SizedBox(height: 12),
                  Text('暂无消息或剪贴板记录', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w500)),
                  SizedBox(height: 6),
                  Text(
                    '在这里发送的文字会端到端加密转发，并在对方不在线时短时暂存在服务器内存中。\n私人频道复制文本也会自动同步到这里。',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.grey),
                  ),
                ],
              ),
            )
          else
            ...msgState.messages.map((msg) {
              final timeText = SystemDateTimeFormatter.dateTime(context, msg.createdAt.toLocal());
              return Card(
                margin: const EdgeInsets.only(bottom: 10),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            msg.outgoing ? '我 → ${msg.channelName}' : msg.senderAlias,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                          Chip(
                            visualDensity: VisualDensity.compact,
                            label: Text(msg.isClipboard ? '剪贴板' : '消息'),
                          ),
                          Chip(
                            visualDensity: VisualDensity.compact,
                            label: Text('${msg.isPersonalChannel ? '私人' : '共享'}: ${msg.channelName}'),
                          ),
                          if (msg.offlineReplayed)
                            const Chip(
                              visualDensity: VisualDensity.compact,
                              label: Text('离线'),
                            ),
                          Text(timeText, style: const TextStyle(fontSize: 12, color: Colors.grey)),
                        ],
                      ),
                      const SizedBox(height: 8),
                      SelectableText(msg.text),
                      const SizedBox(height: 10),
                      Align(
                        alignment: Alignment.centerRight,
                        child: FilledButton.tonalIcon(
                          onPressed: () => _copyMessage(msg),
                          icon: const Icon(Icons.copy, size: 16),
                          label: const Text('复制'),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }),
        ],
      ),
    );
  }
}
