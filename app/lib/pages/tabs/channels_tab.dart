import 'dart:async';
import 'dart:math';

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/persistence/server_address.dart';
import 'package:localsend_app/model/persistence/server_profile.dart';
import 'package:localsend_app/pages/control_plane/server_control_pages.dart';
import 'package:localsend_app/pages/home_page.dart';
import 'package:localsend_app/pages/home_page_controller.dart';
import 'package:localsend_app/pages/server_profiles_page.dart';
import 'package:localsend_app/pages/server_setup_guide_page.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/control_plane/control_plane_client.dart';
import 'package:localsend_app/provider/control_plane/control_plane_service.dart';
import 'package:localsend_app/provider/control_plane/external_channel_link.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/server_profiles_provider.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart';
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:localsend_app/widget/custom_icon_button.dart';
import 'package:localsend_app/widget/external_channel_link_panel.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_app/widget/rmsend_ui.dart';
import 'package:localsend_isolates/rust/api/crypto.dart' as crypto;
import 'package:localsend_isolates/rust/api/webrtc.dart' as webrtc;
import 'package:nanoid2/nanoid2.dart';
import 'package:pretty_qr_code/pretty_qr_code.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';
import 'package:uuid/uuid.dart';

const _uuid = Uuid();
const _passwordAlphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789';

String _generateStrongPassword([int length = 14]) {
  final rng = Random.secure();
  return List.generate(length, (_) => _passwordAlphabet[rng.nextInt(_passwordAlphabet.length)]).join();
}

class _ChannelDialogResult {
  final ChannelConfig channel;
  final ServerProfile? newProfile;
  final bool shareAfter;

  /// Set when the dialog already attached the channel to a server profile
  /// (owner application / legacy save). The parent must not dispatch another
  /// channel update in that case because the attachment has already persisted.
  final ServerProfile? attachedProfile;
  final String? message;

  const _ChannelDialogResult({
    required this.channel,
    this.newProfile,
    this.shareAfter = false,
    this.attachedProfile,
    this.message,
  });
}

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
  late int _directRelayMaxMb;

  bool get _isAndroid => defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    final persistence = ref.read(persistenceProvider);
    _warnMb = persistence.getWanRelayWarnMb();
    _directRelayMaxMb = persistence.getWanDirectRelayMaxMb();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.notifier(controlPlaneProvider).startAllKnownPushes();
    });
  }

  /// Single-box entry for adding channels or servers (M1).
  /// Supports: bare IP/domain (connects & claims / requests owner), `rmsend://server?...`,
  /// `rmsend://channel?...` single-channel link, or manual legacy channel edit.
  Future<void> openSmartAddSheet() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: const Icon(Icons.bolt_outlined, color: Colors.blue),
              title: const Text('连接服务器（只需填 IP / 地址）'),
              subtitle: const Text('自动认领为所有者或向已有所有者发起批准申请，自动同步频道'),
              onTap: () => Navigator.pop(ctx, 'server'),
            ),
            ListTile(
              leading: const Icon(Icons.link, color: Colors.teal),
              title: const Text('导入朋友分享的单个频道链接 / 邀请'),
              subtitle: const Text('支持 rmsend://channel 链接、二维码或频道分享文本'),
              onTap: () => Navigator.pop(ctx, 'channel_link'),
            ),
            ListTile(
              leading: const Icon(Icons.tune, color: Colors.grey),
              title: const Text('高级：手动填写频道 / 旧版服务器参数'),
              subtitle: const Text('自定义 channelId、密码、令牌、STUN/TURN 或免服务器 MQTT'),
              onTap: () => Navigator.pop(ctx, 'manual'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || choice == null) return;
    switch (choice) {
      case 'server':
        await openSingleBoxServerDialog();
        break;
      case 'channel_link':
        await openImportDialog();
        break;
      case 'manual':
        await openAddOrEditDialog();
        break;
    }
  }

  Future<AddServerOutcome?> openSingleBoxServerDialog({String? initialValue}) async {
    final outcome = await AddServerDialog.show(context, initialValue: initialValue);
    if (!mounted || outcome == null) return outcome;
    if (outcome.isSuccess && outcome.profile != null) {
      context.showSnackBar(outcome.message);
      await openServerControlDetail(context, outcome.profile!);
    } else if (outcome.kind == AddServerOutcomeKind.legacyServer && outcome.profile != null) {
      context.showSnackBar(outcome.message);
    } else if (outcome.kind == AddServerOutcomeKind.legacyServer && outcome.profile == null) {
      context.showSnackBar(outcome.message);
    } else if (outcome.kind == AddServerOutcomeKind.encryptedLinkNeedsPassword && outcome.encryptedPayload != null) {
      await showServerConfigImportDialog(context, ref);
    } else if (outcome.kind == AddServerOutcomeKind.pendingApproval) {
      context.showSnackBar('申请已提交，请在服务器详情页查看进度');
      if (outcome.profile != null) {
        await openServerControlDetail(context, outcome.profile!);
      }
    }
    return outcome;
  }

  Future<void> openAddOrEditDialog([ChannelConfig? existing]) async {
    if (existing != null && existing.serverManaged && existing.serverProfileId != null) {
      final profile = ref.read(serverProfilesProvider).where((p) => p.id == existing.serverProfileId).firstOrNull;
      if (profile != null && profile.isControlPlaneManaged) {
        await openServerControlDetail(context, profile);
        return;
      }
    }
    final profiles = ref.read(serverProfilesProvider);
    final lastProfileId = ref.notifier(serverProfilesProvider).lastUsedProfileId;
    final hasPersonalChannel = ref.read(channelsProvider).any((c) => c.isPersonal);

    final result = await showRmsendResponsiveForm<_ChannelDialogResult>(
      context: context,
      builder: (dialogContext) => _ChannelEditDialog(
        existing: existing,
        serverProfiles: profiles,
        lastUsedProfileId: lastProfileId,
        hasPersonalChannel: hasPersonalChannel,
        onImportServer: () async {
          final imported = await showServerConfigImportDialog(dialogContext, ref);
          return imported;
        },
      ),
    );
    if (result == null || !mounted) return;

    if (result.attachedProfile != null) {
      final profile = result.attachedProfile!;
      final message = result.message;
      if (message != null && message.isNotEmpty) {
        context.showSnackBar(message);
      }
      if (profile.isControlPlaneManaged) {
        await openServerControlDetail(context, profile);
      }
      return;
    }

    if (result.newProfile != null) {
      await ref.notifier(serverProfilesProvider).addProfile(result.newProfile!);
    } else if (result.channel.serverProfileId != null) {
      await ref.notifier(serverProfilesProvider).setLastUsedProfileId(result.channel.serverProfileId!);
    }

    if (existing == null) {
      await ref.redux(channelsProvider).dispatchAsync(AddChannelAction(result.channel));
    } else {
      await ref.redux(channelsProvider).dispatchAsync(UpdateChannelAction(result.channel));
    }

    if (result.shareAfter && mounted) {
      await _openShareDialog(result.channel);
    }
  }

  /// Public helper so global single-box paste (e.g. home page / server page) can route any link.
  Future<void> importAnyShareLink(String raw) async {
    final parsedAddr = parseServerAddress(raw);
    if (parsedAddr.kind == ServerAddressKind.channelShareUri && parsedAddr.channelShare != null) {
      await _importParsedChannel(parsedAddr.channelShare!, sourceLabel: '');
      return;
    }
    if (parsedAddr.plainServer != null || parsedAddr.encryptedServerPayload != null) {
      final plain = parsedAddr.plainServer;
      if (plain != null && plain.claimCode != null) {
        await openSingleBoxServerDialog(initialValue: raw);
        return;
      }
      await showServerConfigImportDialog(context, ref, initialRaw: raw);
      return;
    }
    context.showSnackBar('链接格式无效');
  }

  Future<void> _importParsedChannel(ChannelConfig parsed, {required String sourceLabel}) async {
    final existing = ref.read(channelsProvider).firstWhereOrNull((c) => c.matchesEndpoint(parsed));
    if (existing == null) {
      await ref.redux(channelsProvider).dispatchAsync(AddChannelAction(parsed));
      if (mounted) {
        context.showSnackBar('已$sourceLabel导入频道：${parsed.name}');
      }
      unawaited(_autoLinkOwnerAfterImport(parsed));
      return;
    }

    final choice = await showDialog<_DuplicateImportChoice>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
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
      final updated = parsed.copyWith(id: existing.id, enabled: existing.enabled);
      await ref.redux(channelsProvider).dispatchAsync(UpdateChannelAction(updated));
      if (mounted) {
        context.showSnackBar('已更新频道：${parsed.name}');
      }
      unawaited(_autoLinkOwnerAfterImport(updated));
    } else {
      await ref.redux(channelsProvider).dispatchAsync(AddChannelAction(parsed));
      if (mounted) {
        context.showSnackBar('已新增频道：${parsed.name}');
      }
      unawaited(_autoLinkOwnerAfterImport(parsed));
    }
  }

  /// Non-blocking resolution after importing a channel link: only `linkedOwner`
  /// is acted upon automatically (attach + full sync). Every other state stays
  /// silent until the user opens the channel's edit dialog.
  Future<void> _autoLinkOwnerAfterImport(ChannelConfig channel) async {
    if (channel.transport == 'mqtt') return;
    try {
      final profiles = ref.read(serverProfilesProvider);
      final link = await resolveExternalChannelLinkCached(
        channel: channel,
        profiles: profiles,
        probeCapability: (entryUrl) => ControlPlaneClient.probe(entryUrl: entryUrl),
        probeSignaling: (uri, token) => webrtc.probeSignalingServer(uri: uri, serverToken: token),
      );
      if (!mounted) return;
      final owner = link.profile;
      if (link.kind != ExternalChannelLinkKind.linkedOwner || owner == null) return;
      final result = await ref.notifier(controlPlaneProvider).attachExternalChannel(channel.id, owner);
      if (!mounted) return;
      if (result.ok) {
        context.showSnackBar('已关联服务器：${owner.name}');
      }
    } catch (_) {
      // Classification is best-effort and must never break the import itself.
    }
  }

  Future<void> openScanQrImport() async {
    final raw = await scanQrCodeAndroid();
    if (raw == null || !mounted) return;
    if (ServerProfile.tryParseUri(raw) != null) {
      await showServerConfigImportDialog(context, ref, initialRaw: raw);
      return;
    }
    final parsed = ChannelConfig.tryParseShareUri(raw);
    if (parsed == null) {
      context.showSnackBar('二维码不是有效的 Rmsend 频道或服务器链接');
      return;
    }
    await _importParsedChannel(parsed, sourceLabel: '扫码');
  }

  Future<void> openImportDialog() async {
    final controller = TextEditingController();
    final rawText = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
        title: const Text('导入频道或服务器链接'),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: controller,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: 'rmsend://channel?... 或 rmsend://server?...',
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
              final text = controller.text.trim();
              if (ServerProfile.tryParseUri(text) == null && ChannelConfig.tryParseShareUri(text) == null) {
                dialogContext.showSnackBar('链接格式无效');
                return;
              }
              Navigator.of(dialogContext).pop(text);
            },
            child: const Text('导入'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (rawText == null || !mounted) return;
    if (ServerProfile.tryParseUri(rawText) != null) {
      await showServerConfigImportDialog(context, ref, initialRaw: rawText);
      return;
    }
    final parsed = ChannelConfig.tryParseShareUri(rawText);
    if (parsed != null) {
      await _importParsedChannel(parsed, sourceLabel: '');
    }
  }

  Future<void> _editWarnThreshold() async {
    final directController = TextEditingController(text: _directRelayMaxMb.toString());
    final warnController = TextEditingController(text: _warnMb.toString());
    final result = await showDialog<(int, int)>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
        title: const Text('外网传输阈值设置'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: directController,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '服务器直传上限 (MB)',
                helperText: '≤ 此大小的外网文件优先走自建服务器加密二进制直传（秒弹确认、免打洞）；设为 0 表示关闭直传，一律走 P2P。',
                helperMaxLines: 3,
                contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: warnController,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '外网大文件提醒阈值 (MB)',
                helperText: '超过此大小发送前将弹窗提醒流量消耗；设为 0 表示不提醒。',
                helperMaxLines: 2,
                contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 12),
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
              final directParsed = int.tryParse(directController.text.trim());
              final warnParsed = int.tryParse(warnController.text.trim());
              if (directParsed != null && directParsed >= 0 && warnParsed != null && warnParsed >= 0) {
                Navigator.of(dialogContext).pop((directParsed, warnParsed));
              }
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
    directController.dispose();
    warnController.dispose();
    if (result != null) {
      final (nextDirect, nextWarn) = result;
      final persistence = ref.read(persistenceProvider);
      await persistence.setWanDirectRelayMaxMb(nextDirect);
      await persistence.setWanRelayWarnMb(nextWarn);
      if (mounted) {
        setState(() {
          _directRelayMaxMb = nextDirect;
          _warnMb = nextWarn;
        });
      }
    }
  }

  Future<void> _openShareDialog(ChannelConfig channel) async {
    await showRmsendResponsiveForm<void>(
      context: context,
      builder: (dialogContext) => _ChannelShareDialog(channel: channel),
    );
  }

  Future<void> _confirmDelete(ChannelConfig channel) async {
    // Server-managed channels distinguish clearly between local removal and global server deletion.
    if (channel.serverManaged && channel.serverProfileId != null) {
      final profile = ref.read(serverProfilesProvider).where((p) => p.id == channel.serverProfileId).firstOrNull;
      final isOwner = profile?.isControlPlaneOwner == true;
      final choice = await showDialog<String>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
          title: const Text('删除服务器频道'),
          content: const Text('这是由服务器统一管理的频道，请选择删除方式：\n\n• 从本机移除：只删除本机显示与自动连接，服务器和其他设备不受影响。\n• 全局删除服务器频道：从服务器删除，所有所有者设备都会移除该频道并吊销访客票据。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
            if (isOwner)
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop('global'),
                child: const Text('全局删除…', style: TextStyle(color: Colors.red)),
              ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop('local'),
              child: const Text('仅从本机移除'),
            ),
          ],
        ),
      );
      if (!mounted || choice == null) return;
      final svc = ref.notifier(controlPlaneProvider);
      if (choice == 'local') {
        await svc.removeChannelLocalOnly(channel.serverProfileId!, channel);
        if (mounted) context.showSnackBar('已从本机移除');
      } else if (choice == 'global') {
        final confirmCtrl = TextEditingController();
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => StatefulBuilder(
            builder: (ctx, setSt) => AlertDialog(
              title: const Text('确认全局删除'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('所有设备将移除「${channel.name}」。请输入频道名称确认：'),
                  const SizedBox(height: 10),
                  TextField(
                    controller: confirmCtrl,
                    onChanged: (_) => setSt(() {}),
                    decoration: InputDecoration(hintText: channel.name),
                  ),
                ],
              ),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
                FilledButton(
                  onPressed: confirmCtrl.text.trim() == channel.name ? () => Navigator.pop(ctx, true) : null,
                  child: const Text('全局删除'),
                ),
              ],
            ),
          ),
        );
        confirmCtrl.dispose();
        if (ok == true && mounted) {
          final res = await svc.globalDeleteServerChannel(channel.serverProfileId!, channel, confirmName: channel.name);
          if (mounted) context.showSnackBar(res.message ?? '已处理');
        }
      }
      return;
    }

    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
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
                message: '服务器管理',
                child: CustomIconButton(
                  onPressed: () async => await context.push(() => const ServerProfilesPage()),
                  child: const Icon(Icons.dns_outlined),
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
                message: '添加服务器或频道',
                child: CustomIconButton(
                  key: const Key('channels_header_smart_add'),
                  onPressed: openSmartAddSheet,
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
                      '服务器直传：${_directRelayMaxMb > 0 ? "≤${_directRelayMaxMb}MB" : "已关闭"} · 大文件提醒：${_warnMb > 0 ? "${_warnMb}MB" : "已关闭"}',
                      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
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
              key: const Key('channels_primary_add'),
              onPressed: openSmartAddSheet,
              icon: const Icon(Icons.add, size: 18),
              label: const Text('添加服务器 / 频道'),
            ),
            OutlinedButton.icon(
              onPressed: openImportDialog,
              icon: const Icon(Icons.link, size: 18),
              label: const Text('导入链接'),
            ),
            OutlinedButton.icon(
              onPressed: () async => await context.push(() => const ServerProfilesPage()),
              icon: const Icon(Icons.dns_outlined, size: 18),
              label: const Text('服务器管理'),
            ),
            OutlinedButton.icon(
              onPressed: () async => await context.push(() => const ServerSetupGuidePage()),
              icon: const Icon(Icons.menu_book_outlined, size: 18),
              label: const Text('部署教程'),
            ),
          ],
        ),
        // Direct entry to the server control plane (device approval / channel
        // management / legacy migration) instead of burying it in 服务器管理.
        for (final p in ref.watch(serverProfilesProvider).where((p) => p.isControlPlaneManaged))
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: RmsendSectionCard(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              child: ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  p.isControlPlaneOwner ? Icons.verified_user_outlined : Icons.hourglass_top,
                  color: theme.colorScheme.primary,
                ),
                title: Text(p.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                subtitle: Text(
                  p.isControlPlaneOwner ? '服务器所有者 · 设备审批 / 频道管理 / 迁移旧频道' : '等待所有者批准 · 点此查看进度',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => openServerControlDetail(context, p),
              ),
            ),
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
                Text(
                  '可选「免服务器公共信令」即开即用，或添加自建信令服务器 / 扫码导入频道，跨网络传文件与消息。\n同局域网设备会自动优先直连，且 100% 兼容原版 LocalSend。',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: theme.colorScheme.onSurfaceVariant, fontSize: 13, height: 1.45),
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
                      onPressed: openSingleBoxServerDialog,
                      icon: const Icon(Icons.bolt, size: 18),
                      label: const Text('只填 IP 连接服务器'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => openAddOrEditDialog(),
                      icon: const Icon(Icons.tune, size: 18),
                      label: const Text('高级手动添加'),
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
                              channel.transport == 'mqtt'
                                  ? '公共 MQTT(WSS)  ·  ID: ${channel.channelId}'
                                  : '${channel.serverUrl}  ·  ID: ${channel.channelId}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11.5, color: theme.colorScheme.onSurfaceVariant, fontFamily: 'monospace'),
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
                      if (channel.transport == 'mqtt')
                        const RmsendStatusPill(label: '免服务器 · 公共信令', color: Colors.indigo, icon: Icons.public_outlined)
                      else if (channel.serverManaged)
                        const RmsendStatusPill(label: '服务器托管 · 自动同步', color: Colors.blue, icon: Icons.cloud_sync_outlined)
                      else if (channel.serverProfileId == null)
                        const RmsendStatusPill(label: '外部频道', color: Colors.purple),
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
                  Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 2,
                    runSpacing: 2,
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
                        icon: Icon(channel.serverManaged ? Icons.cloud_sync_outlined : Icons.edit_outlined, size: 17),
                        label: Text(channel.serverManaged ? '同步管理' : '编辑'),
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
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('自建服务器教程与 AI 自动化提示词', style: TextStyle(fontWeight: FontWeight.w600)),
                    const SizedBox(height: 2),
                    Text('包含免费 TURN、手动部署步骤及一键复制给 AI 自动配置的完整提示词', style: TextStyle(fontSize: 12, color: theme.colorScheme.onSurfaceVariant)),
                  ],
                ),
              ),
              Icon(Icons.chevron_right, color: theme.colorScheme.onSurfaceVariant),
            ],
          ),
        ),
        const SizedBox(height: 36),
      ],
    );
  }
}

const _newServerSentinel = '__new_server__';

class _ChannelEditDialog extends StatefulWidget {
  final ChannelConfig? existing;
  final List<ServerProfile> serverProfiles;
  final String? lastUsedProfileId;
  final bool hasPersonalChannel;
  final Future<ServerProfile?> Function()? onImportServer;

  const _ChannelEditDialog({
    this.existing,
    required this.serverProfiles,
    required this.lastUsedProfileId,
    required this.hasPersonalChannel,
    this.onImportServer,
  });

  @override
  State<_ChannelEditDialog> createState() => _ChannelEditDialogState();
}

class _ChannelEditDialogState extends State<_ChannelEditDialog> with Refena {
  late List<ServerProfile> _profiles;
  late String _selectedProfileId;
  late final TextEditingController _nameController;
  late final TextEditingController _serverNameController;
  late final TextEditingController _serverController;
  late final TextEditingController _channelIdController;
  late final TextEditingController _passwordController;
  late final TextEditingController _serverTokenController;
  late final TextEditingController _stunController;
  late final TextEditingController _turnUrlController;
  late final TextEditingController _turnUserController;
  late final TextEditingController _turnCredController;
  late bool _isPersonal;
  late String _transport;
  bool _obscurePassword = true;
  bool _probing = false;
  webrtc.RsSignalingProbeResult? _probeResult;
  String? _validationError;

  ExternalChannelLink? _externalLink;
  bool _externalLoading = false;
  bool _externalBusy = false;
  String? _externalError;
  String? _attachedProfileId;
  PendingApprovalInfo? _localPendingInfo;

  bool get _isMqtt => _transport == 'mqtt';

  /// An imported channel without a linked server profile runs through the
  /// external channel link state machine instead of the legacy token prompt.
  bool get _isExternalFlow => widget.existing != null && !_isMqtt && widget.existing!.serverProfileId == null;

  ServerProfile? get _selectedProfile =>
      (_isMqtt || _selectedProfileId == _newServerSentinel) ? null : _profiles.firstWhereOrNull((p) => p.id == _selectedProfileId);

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _profiles = [...widget.serverProfiles];
    _transport = e?.transport ?? 'ws';

    if (e == null) {
      if (_profiles.isNotEmpty) {
        final preferred = _profiles.firstWhereOrNull((p) => p.id == widget.lastUsedProfileId) ?? _profiles.first;
        _selectedProfileId = preferred.id;
      } else {
        _selectedProfileId = _newServerSentinel;
      }
      _isPersonal = !widget.hasPersonalChannel;
    } else {
      _selectedProfileId = e.serverProfileId ?? _newServerSentinel;
      _isPersonal = e.isPersonal;
    }

    final activeProfile = _selectedProfile;
    _nameController = TextEditingController(text: e?.name ?? '');
    _serverNameController = TextEditingController();
    _serverController = TextEditingController(text: e?.serverUrl ?? activeProfile?.serverUrl ?? 'wss://');
    _channelIdController = TextEditingController(text: e?.channelId ?? nanoid(length: 10));
    _passwordController = TextEditingController(text: e?.password ?? '');
    _serverTokenController = TextEditingController(text: e?.serverToken ?? activeProfile?.serverToken ?? '');
    _stunController = TextEditingController(text: (e?.stunServers ?? activeProfile?.stunServers ?? defaultStunServers).join(', '));
    _turnUrlController = TextEditingController(text: e?.turnUrl ?? activeProfile?.turnUrl ?? '');
    _turnUserController = TextEditingController(text: e?.turnUsername ?? activeProfile?.turnUsername ?? '');
    _turnCredController = TextEditingController(text: e?.turnCredential ?? activeProfile?.turnCredential ?? '');

    if (_isExternalFlow) {
      _externalLoading = true;
      unawaited(_resolveExternal(markLoading: false));
    }
  }

  @override
  void dispose() {
    _nameController.dispose();
    _serverNameController.dispose();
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

  void _applyProfileToFields(ServerProfile p) {
    _serverController.text = p.serverUrl;
    _serverTokenController.text = p.serverToken;
    _stunController.text = p.stunServers.join(', ');
    _turnUrlController.text = p.turnUrl;
    _turnUserController.text = p.turnUsername;
    _turnCredController.text = p.turnCredential;
  }

  Future<void> _testConnection() async {
    final url = _serverController.text.trim();
    if (!ChannelConfig.isValidServerUrl(url)) {
      setState(() => _validationError = '服务器地址需以 ws:// 或 wss:// 开头');
      return;
    }
    setState(() {
      _validationError = null;
      _probing = true;
      _probeResult = null;
    });
    final res = await webrtc.probeSignalingServer(
      uri: url,
      serverToken: _serverTokenController.text.trim().isEmpty ? null : _serverTokenController.text.trim(),
    );
    if (!mounted) return;
    setState(() {
      _probing = false;
      _probeResult = res;
    });
  }

  Future<void> _resolveExternal({bool force = false, bool markLoading = true}) async {
    if (!_isExternalFlow) return;
    if (markLoading) {
      setState(() {
        _externalLoading = true;
        _externalError = null;
      });
    }
    final channel = widget.existing!;
    final profiles = ref.read(serverProfilesProvider);
    ExternalChannelLink link;
    try {
      link = await resolveExternalChannelLinkCached(
        channel: channel,
        profiles: profiles,
        probeCapability: (entryUrl) => ControlPlaneClient.probe(entryUrl: entryUrl),
        probeSignaling: (uri, token) => webrtc.probeSignalingServer(uri: uri, serverToken: token),
        forceRefresh: force,
      );
    } catch (e) {
      link = ExternalChannelLink(kind: ExternalChannelLinkKind.probeFailed, message: '探测失败：$e');
    }
    if (!mounted) return;
    setState(() {
      _externalLoading = false;
      _externalLink = link;
    });
    if (link.kind == ExternalChannelLinkKind.linkedOwner && link.profile != null) {
      await _attachOwnerProfile(link.profile!);
    } else if (link.kind == ExternalChannelLinkKind.pendingApproval && link.profile != null) {
      await _attachPendingProfile(link.profile!);
    }
  }

  Future<void> _attachOwnerProfile(ServerProfile profile) async {
    if (!mounted) return;
    setState(() {
      _externalBusy = true;
      _externalError = null;
    });
    SyncResultSummary result;
    try {
      result = await ref.notifier(controlPlaneProvider).attachExternalChannel(widget.existing!.id, profile);
    } catch (e) {
      result = SyncResultSummary(ok: false, message: '关联服务器失败：$e');
    }
    if (!mounted) return;
    setState(() {
      _externalBusy = false;
      _attachedProfileId = profile.id;
      if (!result.ok) {
        _externalError = result.message ?? '同步失败，请重试';
      }
    });
    if (!result.ok) return;
    externalChannelLinkCache.clear();
    Navigator.of(context).pop(
      _ChannelDialogResult(
        channel: widget.existing!,
        attachedProfile: profile,
        message: '已关联服务器：${profile.name}',
      ),
    );
  }

  Future<void> _attachPendingProfile(ServerProfile profile) async {
    if (_attachedProfileId == profile.id) return;
    _attachedProfileId = profile.id;
    try {
      await ref.notifier(controlPlaneProvider).attachExternalChannel(widget.existing!.id, profile);
    } catch (_) {
      // Best effort: the pending panel below is still shown.
    }
  }

  ServerProfile? _findPendingProfile(PendingApprovalInfo? info) {
    final profiles = ref.read(serverProfilesProvider);
    if (info != null) {
      final byServer = profiles.where((p) => p.role == 'pending' && p.serverId == info.serverId).firstOrNull;
      if (byServer != null) return byServer;
      final byEntry = profiles.where((p) => p.role == 'pending' && p.entryUrl == info.entryUrl).firstOrNull;
      if (byEntry != null) return byEntry;
    }
    final url = widget.existing?.serverUrl ?? '';
    return profiles
        .where((p) => p.role == 'pending' && ChannelConfig.normalizeServerUrl(p.serverUrl) == ChannelConfig.normalizeServerUrl(url))
        .firstOrNull;
  }

  Future<void> _handleRequestOwner() async {
    if (_externalBusy) return;
    final channel = widget.existing!;
    final entryUrl = ServerProfile.entryUrlFromWs(channel.serverUrl);
    setState(() {
      _externalBusy = true;
      _externalError = null;
    });
    final outcome = await AddServerDialog.show(context, initialValue: entryUrl);
    if (!mounted) return;
    setState(() => _externalBusy = false);
    if (outcome == null) return;
    switch (outcome.kind) {
      case AddServerOutcomeKind.claimedOwner:
      case AddServerOutcomeKind.addedActiveOwner:
        final profile = outcome.profile;
        if (profile == null) {
          setState(() => _externalError = outcome.message);
          return;
        }
        await _attachOwnerProfile(profile);
        break;
      case AddServerOutcomeKind.pendingApproval:
        final profile = outcome.profile ?? _findPendingProfile(outcome.pendingApproval);
        if (profile == null) {
          setState(() => _externalError = outcome.message.isEmpty ? '申请已提交，但未找到本机的待批准档案' : outcome.message);
          return;
        }
        await _attachPendingProfile(profile);
        if (!mounted) return;
        setState(() {
          _localPendingInfo = outcome.pendingApproval;
          _externalLink = ExternalChannelLink(
            kind: ExternalChannelLinkKind.pendingApproval,
            profile: profile,
            capability: _externalLink?.capability,
          );
        });
        externalChannelLinkCache.clear();
        break;
      default:
        setState(() => _externalError = outcome.message.isEmpty ? '未能完成所有者申请' : outcome.message);
        break;
    }
  }

  Future<void> _handleSaveLegacy() async {
    if (_externalBusy) return;
    setState(() {
      _externalBusy = true;
      _externalError = null;
    });
    try {
      await _saveLegacyProfile();
    } catch (e) {
      if (mounted) {
        setState(() {
          _externalBusy = false;
          _externalError = '保存失败：$e';
        });
      }
    }
  }

  Future<String?> _handleSubmitLegacyToken(String token) async {
    final channel = widget.existing!;
    final trimmed = token.trim();
    webrtc.RsSignalingProbeResult probe;
    try {
      probe = await webrtc.probeSignalingServer(uri: channel.serverUrl, serverToken: trimmed.isEmpty ? null : trimmed);
    } catch (e) {
      return '验证失败：$e';
    }
    if (!mounted) return null;
    if (!probe.ok) {
      return probe.message.isEmpty ? '服务器访问令牌验证失败' : probe.message;
    }
    setState(() {
      _externalBusy = true;
      _externalError = null;
    });
    try {
      await _saveLegacyProfile(tokenOverride: trimmed);
    } catch (e) {
      if (mounted) {
        setState(() {
          _externalBusy = false;
          _externalError = '保存失败：$e';
        });
      }
      return '保存失败：$e';
    }
    return null;
  }

  /// Creates a legacy [ServerProfile] from the channel's own connection info,
  /// stores it, and attaches the channel to it. Never sets serverId/deviceId/role.
  Future<void> _saveLegacyProfile({String? tokenOverride}) async {
    final channel = widget.existing!;
    final token = (tokenOverride ?? channel.serverToken).trim();
    final uri = Uri.tryParse(channel.serverUrl.trim());
    final name = (uri != null && uri.host.isNotEmpty) ? uri.host : channel.name;
    final profile = ServerProfile(
      id: _uuid.v4(),
      name: name,
      serverUrl: channel.serverUrl.trim(),
      serverToken: token,
      stunServers: channel.stunServers,
      turnUrl: channel.turnUrl.trim(),
      turnUsername: channel.turnUsername,
      turnCredential: channel.turnCredential,
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    await ref.notifier(serverProfilesProvider).addProfile(profile);
    final latest = ref.read(channelsProvider).where((c) => c.id == channel.id).firstOrNull;
    if (latest != null && latest.serverToken != token) {
      await ref.redux(channelsProvider).dispatchAsync(UpdateChannelAction(latest.copyWith(serverToken: token)));
    }
    final result = await ref.notifier(controlPlaneProvider).attachExternalChannel(channel.id, profile);
    if (!mounted) return;
    if (!result.ok) {
      setState(() {
        _externalBusy = false;
        _externalError = result.message ?? '保存失败';
      });
      return;
    }
    externalChannelLinkCache.clear();
    Navigator.of(context).pop(
      _ChannelDialogResult(
        channel: channel,
        attachedProfile: profile,
        message: '已保存为我的服务器：${profile.name}',
      ),
    );
  }

  void _save({required bool shareAfter}) {
    final selectedProfile = _selectedProfile;
    final creatingNewProfile = widget.existing == null && !_isMqtt && selectedProfile == null;

    final serverUrl = _isMqtt
        ? (_serverController.text.trim().isEmpty ? 'wss://broker.emqx.io:8084/mqtt' : _serverController.text.trim())
        : ((widget.existing == null && selectedProfile != null) ? selectedProfile.serverUrl.trim() : _serverController.text.trim());
    final channelId = _channelIdController.text.trim();
    if (!ChannelConfig.isValidServerUrl(serverUrl)) {
      setState(() => _validationError = '服务器地址需以 ws:// 或 wss:// 开头');
      return;
    }
    if (!ChannelConfig.isValidChannelId(channelId)) {
      setState(() => _validationError = '频道 ID 仅支持 1-64 位字母、数字、- 和 _');
      return;
    }
    if (_isMqtt && _passwordController.text.trim().isEmpty) {
      setState(() => _validationError = '免服务器模式必须设置频道密码以开启端到端加密');
      return;
    }

    final name = _nameController.text.trim().isEmpty ? channelId : _nameController.text.trim();
    final stuns = _stunController.text.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
    final resolvedStuns = stuns.isNotEmpty ? stuns : List<String>.from(defaultStunServers);
    final serverToken = _isMqtt
        ? ''
        : ((widget.existing == null && selectedProfile != null) ? selectedProfile.serverToken.trim() : _serverTokenController.text.trim());

    ServerProfile? newProfile;
    String? profileId = _isMqtt ? null : (_attachedProfileId ?? selectedProfile?.id ?? widget.existing?.serverProfileId);
    if (creatingNewProfile) {
      final uri = Uri.tryParse(serverUrl);
      final fallbackServerName = (uri != null && uri.host.isNotEmpty) ? uri.host : serverUrl;
      final serverName = _serverNameController.text.trim().isEmpty ? fallbackServerName : _serverNameController.text.trim();
      newProfile = ServerProfile(
        id: _uuid.v4(),
        name: serverName,
        serverUrl: serverUrl,
        serverToken: serverToken,
        stunServers: resolvedStuns,
        turnUrl: _turnUrlController.text.trim(),
        turnUsername: _turnUserController.text.trim(),
        turnCredential: _turnCredController.text,
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
      );
      profileId = newProfile.id;
    }

    final latestExisting = widget.existing == null ? null : ref.read(channelsProvider).where((c) => c.id == widget.existing!.id).firstOrNull;

    Navigator.of(context).pop(
      _ChannelDialogResult(
        channel: ChannelConfig(
          id: widget.existing?.id ?? _uuid.v4(),
          name: name,
          serverUrl: serverUrl,
          channelId: channelId,
          password: _passwordController.text,
          serverToken: serverToken,
          isPersonal: _isPersonal,
          enabled: widget.existing?.enabled ?? true,
          stunServers: resolvedStuns,
          turnUrl: _turnUrlController.text.trim(),
          turnUsername: _turnUserController.text.trim(),
          turnCredential: _turnCredController.text,
          serverProfileId: profileId,
          revision: latestExisting?.revision ?? 0,
          keyVersion: latestExisting?.keyVersion ?? 0,
          serverManaged: latestExisting?.serverManaged ?? false,
          nameUpdatedAt: latestExisting?.nameUpdatedAt ?? 0,
          transport: _transport,
        ),
        newProfile: newProfile,
        shareAfter: shareAfter,
      ),
    );
  }

  Widget _buildExternalPanel() {
    final link = _externalLoading ? null : _externalLink;
    String? pendingCode = _localPendingInfo?.verificationCode;
    final pendingProfile = link?.kind == ExternalChannelLinkKind.pendingApproval ? link?.profile : null;
    if (pendingProfile != null) {
      final cpState = ref.watch(controlPlaneProvider)[pendingProfile.id];
      pendingCode = cpState?.pendingApproval?.verificationCode ?? pendingCode;
      final fresh = ref.watch(serverProfilesProvider).where((p) => p.id == pendingProfile.id).firstOrNull;
      if (fresh != null && fresh.isControlPlaneOwner) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || link == null) return;
          setState(() {
            _externalLink = ExternalChannelLink(
              kind: ExternalChannelLinkKind.linkedOwner,
              profile: fresh,
              capability: link.capability,
            );
            _localPendingInfo = null;
          });
        });
      }
    }
    return ExternalChannelLinkPanel(
      channel: widget.existing!,
      link: link,
      pendingCode: pendingCode,
      errorText: _externalError,
      busy: _externalBusy,
      onRequestOwner: _handleRequestOwner,
      onSaveLegacy: _handleSaveLegacy,
      onSubmitLegacyToken: _handleSubmitLegacyToken,
      onRetry: () => _resolveExternal(force: true),
      onViewProgress: link?.profile == null ? null : () => unawaited(openServerControlDetail(context, link!.profile!)),
      onRetrySync: link?.profile == null ? null : () => _attachOwnerProfile(link!.profile!),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isNew = widget.existing == null;
    final selectedProfile = _selectedProfile;
    final showFullServerFields =
        !_isMqtt && !_isExternalFlow && (isNew ? selectedProfile == null : !(widget.existing?.serverToken.trim().startsWith('tkt_') ?? false));
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final colorScheme = theme.colorScheme;

    return RmsendResponsiveFormDialog(
      title: isNew ? '添加公网频道' : '编辑公网频道',
      maxWidth: 520,
      mobileActions: [
        if (isNew)
          OutlinedButton(
            onPressed: () => _save(shareAfter: true),
            child: const Text('保存并分享'),
          ),
        FilledButton(
          onPressed: () => _save(shareAfter: false),
          child: const Text('保存'),
        ),
      ],
      desktopActions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        if (isNew)
          OutlinedButton(
            onPressed: () => _save(shareAfter: true),
            child: const Text('保存并分享'),
          ),
        FilledButton(
          onPressed: () => _save(shareAfter: false),
          child: const Text('保存'),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (isNew) ...[
            RmsendSectionCard(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('连接方式', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 10),
                  RmsendSegmentedSwitch<String>(
                    expand: true,
                    items: const [
                      RmsendSegmentItem(value: 'ws', label: '自建服务器', icon: Icons.dns_outlined),
                      RmsendSegmentItem(value: 'mqtt', label: '免服务器', icon: Icons.public_outlined),
                    ],
                    selected: _transport,
                    onChanged: (next) {
                      setState(() {
                        _transport = next;
                        _validationError = null;
                        _probeResult = null;
                        if (next == 'mqtt') {
                          _serverController.text = 'wss://broker.emqx.io:8084/mqtt';
                          if (_passwordController.text.trim().isEmpty) {
                            _passwordController.text = _generateStrongPassword();
                            _obscurePassword = false;
                          }
                        } else if (_serverController.text.contains('emqx.io') || _serverController.text.contains('hivemq.com')) {
                          final p = _selectedProfile;
                          _serverController.text = p?.serverUrl ?? 'wss://';
                        }
                      });
                    },
                  ),
                  const SizedBox(height: 12),
                  if (_isMqtt) ...[
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: colorScheme.primary.withValues(alpha: isDark ? 0.14 : 0.07),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: colorScheme.primary.withValues(alpha: 0.25)),
                      ),
                      child: Text(
                        '无需自建服务器 · 公共节点仅中继全程端到端加密的握手与短文本；文件优先 P2P 点对点直连，打洞失败时 2MB 以内小文件自动加密托底（大文件可在下方配置免费 ExpressTURN）。',
                        style: TextStyle(fontSize: 12.5, height: 1.45, color: colorScheme.onSurfaceVariant),
                      ),
                    ),
                  ] else ...[
                    if (_profiles.isNotEmpty) ...[
                      DropdownButtonFormField<String>(
                        initialValue: _selectedProfileId,
                        isExpanded: true,
                        decoration: rmsendFieldDecoration(context, '选择已有服务器'),
                        items: [
                          for (final p in _profiles)
                            DropdownMenuItem(
                              value: p.id,
                              child: Text('${p.name}（${p.displayHost}）', overflow: TextOverflow.ellipsis),
                            ),
                          const DropdownMenuItem(
                            value: _newServerSentinel,
                            child: Text('+ 新建自建服务器'),
                          ),
                        ],
                        onChanged: (value) {
                          if (value == null) return;
                          setState(() {
                            _selectedProfileId = value;
                            _probeResult = null;
                            final p = _profiles.firstWhereOrNull((item) => item.id == value);
                            if (p != null) {
                              _applyProfileToFields(p);
                            } else {
                              _serverController.text = 'wss://';
                              _serverTokenController.clear();
                              _stunController.text = defaultStunServers.join(', ');
                              _turnUrlController.clear();
                              _turnUserController.clear();
                              _turnCredController.clear();
                            }
                          });
                        },
                      ),
                      const SizedBox(height: 10),
                    ],
                    if (selectedProfile != null) ...[
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: colorScheme.outlineVariant.withValues(alpha: 0.45)),
                        ),
                        child: Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(selectedProfile.serverUrl, style: const TextStyle(fontSize: 11.5, fontFamily: 'monospace')),
                            if (selectedProfile.hasAccessToken) const RmsendStatusPill(label: '已配置令牌', color: Colors.teal, icon: Icons.lock_outline),
                            if (selectedProfile.hasTurn) const RmsendStatusPill(label: 'TURN 中继', color: Colors.blueGrey),
                          ],
                        ),
                      ),
                    ] else ...[
                      if (widget.onImportServer != null) ...[
                        Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                            onPressed: () async {
                              final imported = await widget.onImportServer!.call();
                              if (imported != null && mounted) {
                                setState(() {
                                  if (!_profiles.any((p) => p.id == imported.id)) {
                                    _profiles.add(imported);
                                  }
                                  _selectedProfileId = imported.id;
                                  _applyProfileToFields(imported);
                                });
                              }
                            },
                            icon: const Icon(Icons.link, size: 17),
                            label: const Text('直接导入 rmsend://server 配置串'),
                          ),
                        ),
                        const SizedBox(height: 6),
                      ],
                      TextField(
                        controller: _serverNameController,
                        decoration: rmsendFieldDecoration(context, '服务器备注名（可选，自动保存以供复用）'),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _serverController,
                        keyboardType: TextInputType.url,
                        decoration: rmsendFieldDecoration(context, '信令服务器 URL', hintText: 'wss://rmsend.example.com/v1/ws'),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _serverTokenController,
                        decoration: rmsendFieldDecoration(
                          context,
                          externalServerTokenLabel,
                          helperText: externalServerTokenHelp,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          OutlinedButton.icon(
                            onPressed: _probing ? null : _testConnection,
                            icon: _probing
                                ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                                : const Icon(Icons.wifi_tethering, size: 17),
                            label: Text(_probing ? '测试中...' : '测试连接'),
                          ),
                          if (_probeResult != null)
                            RmsendStatusPill(
                              label: _probeResult!.message,
                              color: _probeResult!.ok ? Colors.green : colorScheme.error,
                              icon: _probeResult!.ok ? Icons.check_circle_outline : Icons.error_outline,
                            ),
                        ],
                      ),
                    ],
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),
          ] else if (_isExternalFlow) ...[
            _buildExternalPanel(),
            const SizedBox(height: 12),
          ] else if (showFullServerFields) ...[
            RmsendSectionCard(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: _serverController,
                    keyboardType: TextInputType.url,
                    decoration: rmsendFieldDecoration(context, '信令服务器 URL', hintText: 'wss://rmsend.example.com/v1/ws'),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _serverTokenController,
                    decoration: rmsendFieldDecoration(
                      context,
                      externalServerTokenLabel,
                      helperText: externalServerTokenHelp,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      OutlinedButton.icon(
                        onPressed: _probing ? null : _testConnection,
                        icon: _probing
                            ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.wifi_tethering, size: 17),
                        label: Text(_probing ? '测试中...' : '测试连接'),
                      ),
                      if (_probeResult != null)
                        RmsendStatusPill(
                          label: _probeResult!.message,
                          color: _probeResult!.ok ? Colors.green : colorScheme.error,
                          icon: _probeResult!.ok ? Icons.check_circle_outline : Icons.error_outline,
                        ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
          ],
          RmsendSectionCard(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('频道信息与隐私', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
                const SizedBox(height: 12),
                TextField(
                  controller: _nameController,
                  decoration: rmsendFieldDecoration(context, '频道名称（如：和小王传文件）'),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _channelIdController,
                        decoration: rmsendFieldDecoration(context, '频道 ID'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton.filledTonal(
                      tooltip: '随机生成频道 ID',
                      style: IconButton.styleFrom(minimumSize: const Size(48, 48)),
                      onPressed: () {
                        _channelIdController.text = nanoid(length: 10);
                      },
                      icon: const Icon(Icons.casino_outlined, size: 20),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _passwordController,
                        obscureText: _obscurePassword,
                        decoration: rmsendFieldDecoration(
                          context,
                          '频道密码（端到端加密与鉴权）',
                          suffixIcon: IconButton(
                            onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
                            icon: Icon(_obscurePassword ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton.filledTonal(
                      tooltip: '随机生成强密码',
                      style: IconButton.styleFrom(minimumSize: const Size(48, 48)),
                      onPressed: () {
                        setState(() {
                          _passwordController.text = _generateStrongPassword();
                          _obscurePassword = false;
                        });
                      },
                      icon: const Icon(Icons.casino_outlined, size: 20),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('私人频道（个人设备专用）'),
                  subtitle: Text('仅私人频道允许剪贴板同步，共享频道绝不同步', style: TextStyle(fontSize: 12, color: colorScheme.onSurfaceVariant)),
                  value: _isPersonal,
                  onChanged: (v) => setState(() => _isPersonal = v),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          RmsendSectionCard(
            padding: EdgeInsets.zero,
            child: Theme(
              data: theme.copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                tilePadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
                childrenPadding: const EdgeInsets.fromLTRB(14, 4, 14, 14),
                title: Text(
                  _isMqtt ? '高级设置（公共节点 / 免费 TURN）' : (isNew && selectedProfile != null ? '临时覆盖 STUN / TURN（可选）' : 'STUN / TURN 高级设置'),
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                ),
                subtitle: Text('填写后，不在同一网络且无法直连时，会自动通过服务器帮忙转发大文件', style: TextStyle(fontSize: 12, color: colorScheme.onSurfaceVariant)),
                children: [
                  if (_isMqtt) ...[
                    TextField(
                      controller: _serverController,
                      keyboardType: TextInputType.url,
                      decoration: rmsendFieldDecoration(context, '首选公共 MQTT WSS 节点', hintText: 'wss://broker.emqx.io:8084/mqtt'),
                    ),
                    const SizedBox(height: 12),
                  ],
                  TextField(
                    controller: _stunController,
                    decoration: rmsendFieldDecoration(context, 'STUN 服务器（逗号分隔）', hintText: 'stun:host:3478, stun:stun.miwifi.com:3478'),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _turnUrlController,
                    decoration: rmsendFieldDecoration(
                      context,
                      'TURN 地址（可选，用于中继兜底）',
                      hintText: 'free.expressturn.com:3478 或 turn:host:3478',
                      helperText: '直接粘贴地址即可（如 1.2.3.4:3478，仅支持 UDP）',
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _turnUserController,
                    decoration: rmsendFieldDecoration(context, 'TURN 用户名（可选）'),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _turnCredController,
                    decoration: rmsendFieldDecoration(context, 'TURN 密码（可选）'),
                  ),
                ],
              ),
            ),
          ),
          if (_validationError != null) ...[
            const SizedBox(height: 10),
            Text(
              _validationError!,
              style: TextStyle(color: colorScheme.error, fontSize: 12.5),
            ),
          ],
        ],
      ),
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
  bool _includeFullServerToken = false;
  String? _scopedTicket;

  @override
  void initState() {
    super.initState();
    final token = widget.channel.serverToken.trim();
    if (token.isNotEmpty && !token.startsWith('tkt_')) {
      unawaited(
        crypto.deriveChannelTicket(serverToken: token, channelId: widget.channel.channelId).then((ticket) {
          if (mounted) {
            setState(() => _scopedTicket = ticket);
          }
        }),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasTurn = widget.channel.turnUrl.trim().isNotEmpty;
    final hasMasterToken = widget.channel.serverToken.trim().isNotEmpty && !widget.channel.serverToken.startsWith('tkt_');
    final overrideToken = hasMasterToken && !_includeFullServerToken ? _scopedTicket : null;

    final shareUri = widget.channel.toShareUri(
      includePersonalFlag: _includePersonalFlag,
      includeTurn: hasTurn && _includeTurn,
      overrideServerToken: overrideToken,
    );
    final waitingTicket = hasMasterToken && !_includeFullServerToken && _scopedTicket == null;
    final copyButton = FilledButton.icon(
      onPressed: waitingTicket
          ? null
          : () async {
              await Clipboard.setData(ClipboardData(text: shareUri));
              if (context.mounted) {
                context.showSnackBar('已复制频道分享链接');
              }
            },
      icon: const Icon(Icons.copy, size: 18),
      label: const Text('复制链接'),
    );

    return RmsendResponsiveFormDialog(
      title: '分享频道：${widget.channel.name}',
      maxWidth: 420,
      mobileActions: [copyButton],
      desktopActions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
        copyButton,
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          RmsendSectionCard(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                if (waitingTicket)
                  const Padding(
                    padding: EdgeInsets.all(48),
                    child: CircularProgressIndicator(),
                  )
                else
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: SizedBox(
                      width: 210,
                      height: 210,
                      child: PrettyQrView.data(data: shareUri),
                    ),
                  ),
                const SizedBox(height: 12),
                SelectableText(
                  shareUri,
                  maxLines: 3,
                  style: TextStyle(fontSize: 11, color: Theme.of(context).colorScheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
          if (hasMasterToken || widget.channel.isPersonal || hasTurn) ...[
            const SizedBox(height: 12),
            RmsendSectionCard(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              child: Column(
                children: [
                  if (hasMasterToken)
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('包含完整服务器令牌'),
                      subtitle: const Text('默认关闭，仅生成单频道访客票据，防止朋友复用你的服务器建其他频道'),
                      value: _includeFullServerToken,
                      onChanged: (v) => setState(() => _includeFullServerToken = v),
                    ),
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
                      subtitle: const Text('开启后，对方和他人无法直连时也能通过你的服务器转发文件（会消耗你的服务器流量）；不开启时，仅在你和对方互传时才会用你的服务器帮忙转发。'),
                      value: _includeTurn,
                      onChanged: (v) => setState(() => _includeTurn = v),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}
