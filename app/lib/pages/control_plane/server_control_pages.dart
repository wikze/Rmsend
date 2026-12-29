import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/persistence/server_address.dart';
import 'package:localsend_app/model/persistence/server_profile.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/control_plane/control_plane_service.dart';
import 'package:localsend_app/provider/server_profiles_provider.dart';
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';

/// Formats a 6-digit code as `123 456` for easier cross-device reading.
String formatSixDigitCode(String code) {
  final digits = code.replaceAll(RegExp(r'\D'), '');
  if (digits.length != 6) return code;
  return '${digits.substring(0, 3)} ${digits.substring(3)}';
}

/// Big 6-digit code card shown both on the applying device and on the owner approval dialog.
class VerificationCodePanel extends StatelessWidget {
  final String code;
  final String? label;

  const VerificationCodePanel({super.key, required this.code, this.label});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(vertical: 18, horizontal: 16),
      decoration: BoxDecoration(
        color: theme.colorScheme.primaryContainer.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: theme.colorScheme.primary.withValues(alpha: 0.4)),
      ),
      child: Column(
        children: [
          if (label != null) ...[
            Text(label!, style: TextStyle(color: theme.colorScheme.onSurfaceVariant, fontSize: 12)),
            const SizedBox(height: 6),
          ],
          Text(
            formatSixDigitCode(code),
            key: const Key('verification_code_text'),
            textAlign: TextAlign.center,
            style: theme.textTheme.headlineLarge?.copyWith(
              fontWeight: FontWeight.w800,
              letterSpacing: 4,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

/// Single-box server address / import link input sheet.
///
/// Pass [onSubmit] in tests to override real control-plane calls.
class AddServerDialog extends StatefulWidget {
  final String? initialValue;
  final Future<AddServerOutcome> Function(String raw, {String? claimCode})? onSubmit;
  final bool allowPlaintextForLoopback;

  const AddServerDialog({
    super.key,
    this.initialValue,
    this.onSubmit,
    this.allowPlaintextForLoopback = false,
  });

  static Future<AddServerOutcome?> show(BuildContext context, {String? initialValue}) {
    return showDialog<AddServerOutcome>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AddServerDialog(initialValue: initialValue),
    );
  }

  @override
  State<AddServerDialog> createState() => AddServerDialogState();
}

class AddServerDialogState extends State<AddServerDialog> with Refena {
  late final TextEditingController _controller;
  bool _submitting = false;
  String? _errorText;
  String? _normalizationHint;
  PendingApprovalInfo? _pendingInfo;
  String? _pendingMessage;
  String? _pendingProfileId;
  bool _autoClosing = false;
  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialValue ?? '');
    _controller.addListener(_previewNormalization);
  }

  void _previewNormalization() {
    final raw = _controller.text;
    if (raw.isEmpty) {
      if (_normalizationHint != null) setState(() => _normalizationHint = null);
      return;
    }
    final parsed = parseServerAddress(raw, allowPlaintextForLoopback: widget.allowPlaintextForLoopback);
    String? hint;
    if (parsed.isValid && !parsed.isExistingShareLink) {
      hint = '将探测：${parsed.probeUrls.join(' → ')}';
    }
    if (mounted) setState(() => _normalizationHint = hint);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final raw = _controller.text.trim();
    if (_submitting) return;
    setState(() {
      _submitting = true;
      _errorText = null;
      _pendingInfo = null;
    });

    AddServerOutcome outcome;
    try {
      if (widget.onSubmit != null) {
        outcome = await widget.onSubmit!(raw);
      } else {
        outcome = await ref
            .notifier(controlPlaneProvider)
            .addOrConnectServer(
              raw,
              allowPlaintextForLoopback: widget.allowPlaintextForLoopback,
            );
      }
    } catch (e) {
      outcome = AddServerOutcome(kind: AddServerOutcomeKind.failed, message: '操作失败：$e');
    }

    if (!mounted) return;
    if (outcome.kind == AddServerOutcomeKind.pendingApproval && outcome.pendingApproval != null) {
      setState(() {
        _submitting = false;
        _pendingInfo = outcome.pendingApproval;
        _pendingMessage = outcome.message;
        _pendingProfileId = outcome.profile?.id;
        _errorText = null;
      });
      return;
    }

    setState(() => _submitting = false);
    if (outcome.isSuccess || outcome.profile != null) {
      Navigator.of(context).pop(outcome);
      return;
    }
    setState(() {
      _errorText = outcome.message;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final pending = _pendingInfo;
    // The pending view promised to close itself once the owner approves: watch the
    // profile state (polling updates it to owner) and pop with a success outcome.
    if (pending != null && _pendingProfileId != null && !_autoClosing) {
      final approvedProfile = ref.watch(serverProfilesProvider).where((p) => p.id == _pendingProfileId).firstOrNull;
      if (approvedProfile != null && approvedProfile.isControlPlaneOwner) {
        _autoClosing = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          Navigator.of(context).pop(
            AddServerOutcome(
              kind: AddServerOutcomeKind.addedActiveOwner,
              profile: approvedProfile,
              message: '已获得所有者批准，配置已同步',
            ),
          );
        });
      }
    }
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
      title: Row(
        children: [
          Icon(pending != null ? Icons.hourglass_top : Icons.add_link, color: theme.colorScheme.primary),
          const SizedBox(width: 8),
          Expanded(child: Text(pending != null ? '等待所有者批准' : '连接服务器')),
        ],
      ),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: pending != null
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(_pendingMessage ?? '请将下方 6 位验证码告知已连接的所有者设备（例如手机）。'),
                    const SizedBox(height: 14),
                    VerificationCodePanel(code: pending.verificationCode, label: '本机申请验证码（10 分钟内有效）'),
                    const SizedBox(height: 12),
                    Text('公钥指纹：${pending.publicKeyFingerprint}', style: theme.textTheme.bodySmall),
                    Text('服务器：${pending.entryUrl}', style: theme.textTheme.bodySmall),
                    const SizedBox(height: 8),
                    Text(
                      '批准后本窗口会自动关闭并同步频道。也可先点「后台等待」关闭弹窗，稍后在服务器详情页查看进度。',
                      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                    ),
                  ],
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      '只需填写服务器地址（如 1.2.3.4:3443 或 https://example.com）或粘贴安装脚本输出的导入串，即可自动连接并认领/申请设备。',
                      style: TextStyle(fontSize: 13, color: theme.colorScheme.onSurfaceVariant, height: 1.45),
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      key: const Key('add_server_input'),
                      controller: _controller,
                      autofocus: true,
                      enabled: !_submitting,
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      decoration: InputDecoration(
                        labelText: '服务器 IP / 域名 / 地址 / 导入链接',
                        hintText: '例如 1.2.3.4:3443 或 https://example.com',
                        contentPadding: const EdgeInsets.all(14),
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          tooltip: '粘贴',
                          onPressed: _submitting
                              ? null
                              : () async {
                                  final data = await Clipboard.getData(Clipboard.kTextPlain);
                                  if (data?.text != null) {
                                    _controller.text = data!.text!.trim();
                                  }
                                },
                          icon: const Icon(Icons.paste),
                        ),
                      ),
                      onSubmitted: (_) => _submit(),
                    ),
                    if (_normalizationHint != null) ...[
                      const SizedBox(height: 8),
                      Text(_normalizationHint!, style: TextStyle(fontSize: 11.5, color: theme.colorScheme.primary)),
                    ],
                    if (_errorText != null) ...[
                      const SizedBox(height: 12),
                      Container(
                        key: const Key('add_server_error_box'),
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.errorContainer.withValues(alpha: 0.55),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(Icons.error_outline, size: 18, color: theme.colorScheme.error),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(_errorText!, style: TextStyle(color: theme.colorScheme.onErrorContainer, fontSize: 12.5)),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      title: Text('高级 / 其它加入方式', style: theme.textTheme.bodySmall),
                      childrenPadding: const EdgeInsets.only(bottom: 8),
                      children: [
                        Align(
                          alignment: Alignment.centerLeft,
                          child: Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            children: [
                              OutlinedButton.icon(
                                onPressed: _submitting ? null : _pasteEncryptedOrClaimLink,
                                icon: const Icon(Icons.password, size: 16),
                                label: const Text('带认领码链接'),
                              ),
                            ],
                          ),
                        ),
                        Text('首次部署若窗口已关闭，可在服务器终端执行 reclaim 获取 6 位认领码后填入链接；朋友分享的单个频道请用「导入频道链接」。', style: theme.textTheme.bodySmall),
                      ],
                    ),
                  ],
                ),
        ),
      ),
      actions: pending != null
          ? [
              FilledButton(
                onPressed: () => Navigator.of(context).pop(
                  AddServerOutcome(
                    kind: AddServerOutcomeKind.pendingApproval,
                    pendingApproval: pending,
                    message: _pendingMessage ?? '等待所有者批准',
                  ),
                ),
                child: const Text('后台等待批准'),
              ),
            ]
          : [
              TextButton(
                onPressed: _submitting ? null : () => Navigator.of(context).pop(),
                child: const Text('取消'),
              ),
              FilledButton.icon(
                onPressed: _submitting ? null : _submit,
                icon: _submitting
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.bolt, size: 18),
                label: Text(_submitting ? '连接中…' : '连接 / 认领'),
              ),
            ],
    );
  }

  Future<void> _pasteEncryptedOrClaimLink() async {
    final c = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('粘贴一次性导入链接（含认领码）'),
        content: TextField(
          controller: c,
          maxLines: 3,
          decoration: const InputDecoration(hintText: 'rmsend://server?d=...'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('使用')),
        ],
      ),
    );
    if (ok == true && mounted) {
      _controller.text = c.text.trim();
      _previewNormalization();
    }
    c.dispose();
  }
}

/// Approve / Reject confirmation dialog shown to an existing owner device.
class ApproveDeviceDialog extends StatefulWidget {
  final Map<String, dynamic> request;
  final Future<String?> Function(Map<String, dynamic> request, String code) onApprove;
  final Future<String?> Function(Map<String, dynamic> request) onReject;

  const ApproveDeviceDialog({
    super.key,
    required this.request,
    required this.onApprove,
    required this.onReject,
  });

  static Future<bool?> show(
    BuildContext context, {
    required Map<String, dynamic> request,
    required Future<String?> Function(Map<String, dynamic> request, String code) onApprove,
    required Future<String?> Function(Map<String, dynamic> request) onReject,
  }) {
    return showDialog<bool>(
      context: context,
      builder: (_) => ApproveDeviceDialog(request: request, onApprove: onApprove, onReject: onReject),
    );
  }

  @override
  State<ApproveDeviceDialog> createState() => _ApproveDeviceDialogState();
}

class _ApproveDeviceDialogState extends State<ApproveDeviceDialog> {
  late final TextEditingController _codeController;
  bool _working = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _codeController = TextEditingController(text: (widget.request['code'] as String?) ?? '');
  }

  @override
  void dispose() {
    _codeController.dispose();
    super.dispose();
  }

  String get _fingerprint {
    final pub = (widget.request['publicKey'] as String?) ?? '';
    try {
      return PendingApprovalInfo(
        requestId: '',
        verificationCode: '',
        expiresAtEpochSec: 0,
        publicKeyPem: pub,
        serverId: '',
        entryUrl: '',
        wsUrl: '',
      ).publicKeyFingerprint;
    } catch (_) {
      return '未知';
    }
  }

  @override
  Widget build(BuildContext context) {
    final name = (widget.request['name'] as String?) ?? '未知设备';
    final platform = (widget.request['platform'] as String?) ?? '';
    final serverCode = (widget.request['code'] as String?) ?? '';
    return AlertDialog(
      title: const Text('新的所有者设备申请'),
      content: SizedBox(
        width: 400,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('设备：$name ${platform.isNotEmpty ? "($platform)" : ""}', style: const TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 8),
              Text('公钥指纹：$_fingerprint', style: Theme.of(context).textTheme.bodySmall),
              const SizedBox(height: 14),
              if (serverCode.isNotEmpty) VerificationCodePanel(code: serverCode, label: '服务器记录的申请验证码'),
              const SizedBox(height: 10),
              TextField(
                key: const Key('approve_code_input'),
                controller: _codeController,
                keyboardType: TextInputType.number,
                maxLength: 7,
                decoration: const InputDecoration(
                  labelText: '输入对方屏幕上的 6 位验证码核对',
                  counterText: '',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.errorContainer.withValues(alpha: 0.4),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Text('安全提示：批准后对方将成为与你同等权限的所有者（可改密码、删频道、批其他设备）。若非你本人正在添加设备，请点「拒绝」。', style: TextStyle(fontSize: 12)),
              ),
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error, fontSize: 12)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _working
              ? null
              : () async {
                  setState(() => _working = true);
                  final navigator = Navigator.of(context);
                  final err = await widget.onReject(widget.request);
                  if (!mounted) return;
                  if (err != null) {
                    setState(() {
                      _working = false;
                      _error = err;
                    });
                  } else {
                    navigator.pop(false);
                  }
                },
          child: const Text('拒绝', style: TextStyle(color: Colors.red)),
        ),
        FilledButton(
          key: const Key('approve_owner_button'),
          onPressed: _working
              ? null
              : () async {
                  final typed = _codeController.text.replaceAll(RegExp(r'\s'), '');
                  if (typed.length != 6) {
                    setState(() => _error = '请输入完整的 6 位验证码');
                    return;
                  }
                  setState(() {
                    _working = true;
                    _error = null;
                  });
                  final navigator = Navigator.of(context);
                  final err = await widget.onApprove(widget.request, typed);
                  if (!mounted) return;
                  if (err != null) {
                    setState(() {
                      _working = false;
                      _error = err;
                    });
                  } else {
                    navigator.pop(true);
                  }
                },
          child: const Text('设为所有者设备'),
        ),
      ],
    );
  }
}

/// Detail page for a control-plane managed server profile.
class ServerControlDetailPage extends StatefulWidget {
  final String profileId;

  const ServerControlDetailPage({super.key, required this.profileId});

  @override
  State<ServerControlDetailPage> createState() => _ServerControlDetailPageState();
}

class _ServerControlDetailPageState extends State<ServerControlDetailPage> with Refena {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final svc = ref.notifier(controlPlaneProvider);
      unawaited(svc.refreshDevicesAndPending(widget.profileId));
      unawaited(svc.syncFromServer(widget.profileId));
    });
  }

  Future<void> _handleCreateChannel() async {
    final nameCtrl = TextEditingController();
    final idCtrl = TextEditingController();
    final created = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('在服务器上新建频道'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: nameCtrl,
              decoration: const InputDecoration(labelText: '频道名称（如 家庭共享）'),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: idCtrl,
              decoration: const InputDecoration(labelText: '频道 ID（留空由服务器自动生成）'),
            ),
            const SizedBox(height: 8),
            Text('密码由服务器生成强随机密钥并同步给所有所有者设备，无需手填。', style: Theme.of(ctx).textTheme.bodySmall),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('创建并同步')),
        ],
      ),
    );
    final name = nameCtrl.text.trim();
    final id = idCtrl.text.trim();
    nameCtrl.dispose();
    idCtrl.dispose();
    if (created != true || !mounted) return;
    final res = await ref
        .notifier(controlPlaneProvider)
        .createServerChannel(
          widget.profileId,
          name: name.isEmpty ? null : name,
          channelId: id.isEmpty ? null : id,
        );
    if (!mounted) return;
    context.showSnackBar(res.ok ? (res.message ?? '已创建') : (res.message ?? '创建失败'));
  }

  Future<void> _handleMigrateLegacy() async {
    final svc = ref.notifier(controlPlaneProvider);
    final candidates = svc.findUnmigratedLegacyChannels(widget.profileId);
    if (candidates.isEmpty) {
      context.showSnackBar('没有需要迁移的本地旧频道');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('上传本地旧频道到服务器'),
        content: Text(
          '将把以下 ${candidates.length} 个本地频道的名称、ID 和密码原样上传到服务器注册表（密码不变，聊天记录与本地 ID 保留）：\n\n${candidates.map((c) => "• ${c.name} (${c.channelId})").join("\n")}\n\n若服务器已有同 ID 频道，不会静默覆盖密码，将在结果中列出冲突。',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('上传并同步')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final res = await svc.migrateLocalChannelsToServer(widget.profileId, candidates);
    if (!mounted) return;
    context.showSnackBar('已上传 ${res.migratedCount} 个频道${res.conflictNames.isNotEmpty ? "，冲突跳过 ${res.conflictNames.length} 个" : ""}');
  }

  Future<void> _openServerChannelAction(ChannelConfig channel) async {
    final profile = ref.read(serverProfilesProvider).where((p) => p.id == widget.profileId).firstOrNull;
    final isOwner = profile?.isControlPlaneOwner == true;
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: const Icon(Icons.drive_file_rename_outline),
              title: const Text('修改频道名称（全端同步）'),
              onTap: () => Navigator.pop(ctx, 'rename'),
            ),
            if (isOwner)
              ListTile(
                leading: const Icon(Icons.autorenew),
                title: const Text('轮换频道密码'),
                subtitle: const Text('生成新密码，离线所有者重连后自动拉取'),
                onTap: () => Navigator.pop(ctx, 'rotate'),
              ),
            if (isOwner)
              ListTile(
                leading: const Icon(Icons.person_add_alt_1),
                title: const Text('生成朋友访客邀请票据 (tkt_)'),
                onTap: () => Navigator.pop(ctx, 'invite'),
              ),
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.remove_circle_outline),
              title: const Text('从本机移除（不影响服务器和其他设备）'),
              onTap: () => Navigator.pop(ctx, 'local_remove'),
            ),
            if (isOwner)
              ListTile(
                leading: const Icon(Icons.delete_forever, color: Colors.red),
                title: const Text('全局删除服务器频道', style: TextStyle(color: Colors.red)),
                subtitle: const Text('所有设备移除、不可复用该 ID、吊销票据'),
                onTap: () => Navigator.pop(ctx, 'global_delete'),
              ),
          ],
        ),
      ),
    );
    if (action == null || !mounted) return;
    final svc = ref.notifier(controlPlaneProvider);
    switch (action) {
      case 'rename':
        final c = TextEditingController(text: channel.name);
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('修改服务器频道名称'),
            content: TextField(
              controller: c,
              autofocus: true,
              decoration: const InputDecoration(labelText: '新名称'),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保存')),
            ],
          ),
        );
        final newName = c.text.trim();
        c.dispose();
        if (ok == true && newName.isNotEmpty && mounted) {
          final res = await svc.renameServerChannel(widget.profileId, channel, newName);
          if (mounted) context.showSnackBar(res.message ?? (res.ok ? '已修改' : '失败'));
        }
        break;
      case 'rotate':
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('轮换频道密码？'),
            content: Text('将为「${channel.name}」生成新的强随机密码。在线所有者设备会自动同步；访客票据不会被提升权限，旧密码新连接将被拒绝。'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('立即轮换')),
            ],
          ),
        );
        if (ok == true && mounted) {
          final res = await svc.rotateOrSetServerChannelPassword(widget.profileId, channel);
          if (mounted) context.showSnackBar(res.message ?? (res.ok ? '已轮换' : '失败'));
        }
        break;
      case 'invite':
        final inv = await svc.createChannelInvite(widget.profileId, channel.channelId, expiresInSecs: 7 * 24 * 3600);
        if (mounted) {
          if (inv.ticket != null) {
            await showDialog<void>(
              context: context,
              builder: (ctx) => AlertDialog(
                title: const Text('朋友访客邀请票据'),
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('把票据填到访客「频道密码/访问令牌」对应票据字段即可仅加入本频道（不含管理权限，默认 7 天有效）：', style: Theme.of(ctx).textTheme.bodySmall),
                    const SizedBox(height: 10),
                    SelectableText(inv.ticket!, style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
                  ],
                ),
                actions: [
                  TextButton(
                    onPressed: () {
                      unawaited(Clipboard.setData(ClipboardData(text: inv.ticket!)));
                      Navigator.pop(ctx);
                    },
                    child: const Text('复制并关闭'),
                  ),
                  TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
                ],
              ),
            );
          } else {
            context.showSnackBar(inv.message ?? '创建邀请失败');
          }
        }
        break;
      case 'local_remove':
        await svc.removeChannelLocalOnly(widget.profileId, channel);
        if (mounted) context.showSnackBar('已从本机移除（其他设备不受影响；重连同步不会自动拉回）');
        break;
      case 'global_delete':
        final confirmCtrl = TextEditingController();
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => StatefulBuilder(
            builder: (ctx, setSt) => AlertDialog(
              title: const Text('全局删除服务器频道'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('这会从服务器删除「${channel.name}」，所有所有者设备都会移除它，访客票据也会被吊销。此操作不可撤销！'),
                  const SizedBox(height: 10),
                  TextField(
                    controller: confirmCtrl,
                    onChanged: (_) => setSt(() {}),
                    decoration: InputDecoration(labelText: '请输入频道名「${channel.name}」确认'),
                  ),
                ],
              ),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
                FilledButton(
                  onPressed: confirmCtrl.text.trim() == channel.name ? () => Navigator.pop(ctx, true) : null,
                  child: const Text('确认全局删除'),
                ),
              ],
            ),
          ),
        );
        confirmCtrl.dispose();
        if (ok == true && mounted) {
          final res = await svc.globalDeleteServerChannel(widget.profileId, channel, confirmName: channel.name);
          if (mounted) context.showSnackBar(res.message ?? '已处理');
        }
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final profiles = ref.watch(serverProfilesProvider);
    final profile = profiles.where((p) => p.id == widget.profileId).firstOrNull;
    final cpState = ref.watch(controlPlaneProvider)[widget.profileId];
    final channels = ref.watch(channelsProvider).where((c) => c.serverManaged && c.serverProfileId == widget.profileId).toList();
    // Revoked device records stay on the server (the key is permanently blocked),
    // but they must not clutter the owner device list.
    final activeDevices = (cpState?.devices ?? const <Map<String, dynamic>>[]).where((d) => d['status'] != 'revoked').toList();

    final pending = cpState?.pendingRequests ?? const [];
    if (profile == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('服务器详情')),
        body: const Center(child: Text('该服务器配置已删除')),
      );
    }

    final theme = Theme.of(context);
    final isOwner = profile.isControlPlaneOwner && !(cpState?.revoked ?? false);
    final isPending = profile.role == 'pending' || cpState?.pendingApproval != null;

    return Scaffold(
      appBar: AppBar(
        title: Text(profile.name),
        actions: [
          IconButton(
            tooltip: '刷新同步',
            onPressed: isOwner ? () => ref.notifier(controlPlaneProvider).syncFromServer(widget.profileId, forceFull: true) : null,
            icon: const Icon(Icons.sync),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () async {
          await ref.notifier(controlPlaneProvider).syncFromServer(widget.profileId);
          await ref.notifier(controlPlaneProvider).refreshDevicesAndPending(widget.profileId);
        },
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        Chip(
                          label: Text(isOwner ? '所有者 (owner)' : (isPending ? '等待批准' : (profile.role ?? 'legacy'))),
                          avatar: Icon(isOwner ? Icons.verified_user_outlined : Icons.schedule, size: 16),
                        ),
                        if (cpState?.pushConnected == true) const Chip(label: Text('实时推送已连接')),
                        if (cpState?.syncing == true) const Chip(label: Text('同步中…')),
                        Chip(label: Text('配置版本 v${profile.configRevision}')),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text('入口地址（只读，服务器侧脚本修改）：${profile.entryUrl ?? ServerProfile.entryUrlFromWs(profile.serverUrl)}'),
                    const SizedBox(height: 4),
                    Text('WebSocket：${profile.serverUrl}', style: theme.textTheme.bodySmall),
                    if (profile.serverId != null) Text('Server ID：${profile.serverId}', style: theme.textTheme.bodySmall),
                    if (cpState?.message != null) ...[
                      const SizedBox(height: 8),
                      Text(cpState!.message!, style: TextStyle(color: cpState.revoked ? theme.colorScheme.error : theme.colorScheme.primary)),
                    ],
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        if (isOwner)
                          FilledButton.tonalIcon(
                            onPressed: _handleCreateChannel,
                            icon: const Icon(Icons.add, size: 18),
                            label: const Text('新建服务器频道'),
                          ),
                        if (isOwner)
                          OutlinedButton.icon(
                            onPressed: _handleMigrateLegacy,
                            icon: const Icon(Icons.upload_outlined, size: 18),
                            label: const Text('迁移本地旧频道'),
                          ),
                        if (isOwner)
                          OutlinedButton.icon(
                            onPressed: () => ref.notifier(controlPlaneProvider).refreshDevicesAndPending(widget.profileId),
                            icon: const Icon(Icons.devices, size: 18),
                            label: const Text('刷新设备列表'),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            if (cpState?.pendingApproval != null) ...[
              const SizedBox(height: 12),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: VerificationCodePanel(code: cpState!.pendingApproval!.verificationCode, label: '本机申请验证码（等待其他所有者批准）'),
                ),
              ),
            ],
            if (isOwner && pending.isNotEmpty) ...[
              const SizedBox(height: 20),
              Text('待批准申请 (${pending.length})', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
              const SizedBox(height: 8),
              for (final req in pending)
                Card(
                  child: ListTile(
                    leading: const Icon(Icons.person_add_alt_1, color: Colors.orange),
                    title: Text('${req['name'] ?? '设备'} (${req['platform'] ?? ''})'),
                    subtitle: Text('验证码：${formatSixDigitCode((req['code'] as String?) ?? '')}'),
                    trailing: FilledButton.tonal(
                      onPressed: () => ApproveDeviceDialog.show(
                        context,
                        request: req,
                        onApprove: (r, code) => ref.notifier(controlPlaneProvider).approvePendingRequest(widget.profileId, request: r, code: code),
                        onReject: (r) => ref.notifier(controlPlaneProvider).rejectPendingRequest(widget.profileId, r['requestId'] as String),
                      ),
                      child: const Text('审批'),
                    ),
                  ),
                ),
            ],
            const SizedBox(height: 20),
            Text('服务器频道 (${channels.length})', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            if (channels.isEmpty)
              const Card(
                child: Padding(padding: EdgeInsets.all(20), child: Text('服务器尚未同步到频道。若你是旧版频道用户，可点上方「迁移本地旧频道」。')),
              )
            else
              for (final ch in channels)
                Card(
                  child: ListTile(
                    onTap: isOwner ? () => _openServerChannelAction(ch) : null,
                    leading: const Icon(Icons.tag),
                    title: Text(ch.name),
                    subtitle: Text('ID: ${ch.channelId} · 密码 v${ch.keyVersion} · rev ${ch.revision}', style: theme.textTheme.bodySmall),
                    trailing: isOwner ? IconButton(icon: const Icon(Icons.more_vert), onPressed: () => _openServerChannelAction(ch)) : null,
                  ),
                ),
            if (isOwner && activeDevices.isNotEmpty) ...[
              const SizedBox(height: 20),
              Text('所有者设备 (${activeDevices.length})', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
              const SizedBox(height: 8),
              for (final d in activeDevices)
                Card(
                  child: ListTile(
                    leading: Icon(
                      d['status'] == 'active' ? Icons.smartphone : Icons.phone_android,
                      color: d['status'] == 'active' ? Colors.green : Colors.grey,
                    ),
                    title: Text('${d['name'] ?? '设备'} ${d['deviceId'] == profile.deviceId ? "（本机）" : ""}'),
                    subtitle: Text('${d['platform'] ?? ''} · ${d['role']} · ${d['status']}'),
                    trailing: (d['status'] == 'active' && d['deviceId'] != profile.deviceId)
                        ? TextButton(
                            onPressed: () async {
                              final confirm = await showDialog<bool>(
                                context: context,
                                builder: (ctx) => AlertDialog(
                                  title: const Text('撤销该设备？'),
                                  content: Text('撤销后「${d['name']}」将立即失去访问权限（返回 403）并断开推送连接。'),
                                  actions: [
                                    TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
                                    FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('撤销')),
                                  ],
                                ),
                              );
                              if (confirm == true && context.mounted) {
                                final err = await ref.notifier(controlPlaneProvider).revokeDevice(widget.profileId, d['deviceId'] as String);
                                if (context.mounted && err != null) context.showSnackBar(err);
                              }
                            },
                            child: const Text('撤销', style: TextStyle(color: Colors.red)),
                          )
                        : null,
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

class ServerControlDetailPageRoute extends StatelessWidget {
  final ServerProfile profile;

  const ServerControlDetailPageRoute({super.key, required this.profile});

  @override
  Widget build(BuildContext context) {
    return ServerControlDetailPage(profileId: profile.id);
  }
}

Future<void> openServerControlDetail(BuildContext context, ServerProfile profile) async {
  await context.push(() => ServerControlDetailPage(profileId: profile.id));
}
