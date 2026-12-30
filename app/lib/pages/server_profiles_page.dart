import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/persistence/server_profile.dart';
import 'package:localsend_app/pages/control_plane/server_control_pages.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/control_plane/control_plane_service.dart';
import 'package:localsend_app/provider/server_profiles_provider.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart';
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:localsend_app/widget/external_channel_link_panel.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_app/widget/rmsend_ui.dart';
import 'package:localsend_isolates/rust/api/webrtc.dart' as webrtc;
import 'package:pretty_qr_code/pretty_qr_code.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:uuid/uuid.dart';

const _uuid = Uuid();

/// Management page for saved self-hosted signaling server profiles.
class ServerProfilesPage extends StatefulWidget {
  const ServerProfilesPage({super.key});

  @override
  State<ServerProfilesPage> createState() => _ServerProfilesPageState();
}

class _ServerProfilesPageState extends State<ServerProfilesPage> with Refena {
  String? _probingProfileId;

  bool get _isAndroid => defaultTargetPlatform == TargetPlatform.android;

  Future<void> _probeProfile(ServerProfile profile) async {
    setState(() => _probingProfileId = profile.id);
    final result = await webrtc.probeSignalingServer(
      uri: profile.serverUrl,
      serverToken: profile.serverToken.trim().isEmpty ? null : profile.serverToken.trim(),
    );
    if (!mounted) return;
    setState(() => _probingProfileId = null);
    context.showSnackBar(result.message);
  }

  Future<void> _addOrEdit([ServerProfile? existing]) async {
    if (existing != null && existing.isControlPlaneManaged) {
      await openServerControlDetail(context, existing);
      return;
    }
    if (existing == null) {
      final outcome = await AddServerDialog.show(context);
      if (outcome == null || !mounted) return;
      if (outcome.isSuccess && outcome.profile != null) {
        context.showSnackBar(outcome.message);
        await openServerControlDetail(context, outcome.profile!);
      } else if (outcome.kind == AddServerOutcomeKind.legacyServer && outcome.profile != null) {
        context.showSnackBar(outcome.message);
      } else if (outcome.kind == AddServerOutcomeKind.encryptedLinkNeedsPassword) {
        final outcomeRetry = await showServerConfigImportDialog(context, ref);
        if (outcomeRetry != null && mounted) {
          context.showSnackBar('已导入服务器配置：${outcomeRetry.name}');
        }
      } else if (outcome.kind == AddServerOutcomeKind.pendingApproval && outcome.profile != null) {
        context.showSnackBar('申请已提交，正在等待所有者批准');
        await openServerControlDetail(context, outcome.profile!);
      }
      return;
    }
    final saved = await showServerProfileEditDialog(context, existing: existing);
    if (saved == null || !mounted) return;

    final notifier = ref.notifier(serverProfilesProvider);
    final linkedCount = _countLinkedChannels(existing);
    var syncLinked = false;
    if (linkedCount > 0) {
      final choice = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('同步更新关联频道？'),
          content: Text('当前有 $linkedCount 个频道使用此服务器。\n是否将新的地址、访问令牌及 STUN/TURN 同步更新到这些频道？'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('仅保存服务器'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('同步更新'),
            ),
          ],
        ),
      );
      if (choice == null) return;
      syncLinked = choice;
    }
    await notifier.updateProfile(saved, syncLinkedChannels: syncLinked);
    if (mounted) {
      context.showSnackBar(syncLinked ? '已更新服务器并同步 $linkedCount 个频道' : '已更新服务器：${saved.name}');
    }
  }

  Future<void> _confirmDelete(ServerProfile profile) async {
    final linkedCount = _countLinkedChannels(profile);
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除服务器配置'),
        content: Text(
          linkedCount > 0 ? '确定删除「${profile.name}」吗？\n关联的 $linkedCount 个频道不会被删除，但会变成独立配置。' : '确定删除「${profile.name}」吗？',
        ),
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
      await ref.notifier(controlPlaneProvider).clearDeviceIdentityOnRemove(profile.id);
      await ref.notifier(serverProfilesProvider).removeProfile(profile.id);
    }
  }

  int _countLinkedChannels(ServerProfile profile) {
    final channels = ref.read(channelsProvider);
    final norm = ChannelConfig.normalizeServerUrl(profile.serverUrl);
    return channels
        .where((c) => c.serverProfileId == profile.id || (c.serverProfileId == null && ChannelConfig.normalizeServerUrl(c.serverUrl) == norm))
        .length;
  }

  @override
  Widget build(BuildContext context) {
    final profiles = ref.watch(serverProfilesProvider);
    final channels = ref.watch(channelsProvider);
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: const Text('服务器管理'),
      ),
      body: ResponsiveListView(
        padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 16),
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.tonalIcon(
                onPressed: () => _addOrEdit(),
                icon: const Icon(Icons.add, size: 18),
                label: const Text('添加服务器（只填地址）'),
              ),
              OutlinedButton.icon(
                onPressed: () async {
                  await showServerConfigImportDialog(context, ref);
                },
                icon: const Icon(Icons.link, size: 18),
                label: const Text('导入配置串'),
              ),
              if (_isAndroid)
                OutlinedButton.icon(
                  onPressed: () async {
                    final raw = await scanQrCodeAndroid();
                    if (raw == null || !context.mounted) return;
                    await showServerConfigImportDialog(context, ref, initialRaw: raw);
                  },
                  icon: const Icon(Icons.qr_code_scanner, size: 18),
                  label: const Text('扫码导入'),
                ),
            ],
          ),
          const SizedBox(height: 12),
          if (profiles.isEmpty)
            RmsendSectionCard(
              padding: const EdgeInsets.symmetric(vertical: 34, horizontal: 20),
              child: Column(
                children: [
                  Icon(Icons.dns_outlined, size: 46, color: theme.colorScheme.primary.withValues(alpha: 0.7)),
                  const SizedBox(height: 12),
                  const Text('尚未保存「我的服务器」', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 8),
                  Text(
                    '保存一次信令地址、访问令牌与 STUN/TURN 后，每次新建频道都能直接复用，无需重复输入。\n朋友分享的外部频道不会自动混入此列表。',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: colorScheme.onSurfaceVariant, fontSize: 13, height: 1.45),
                  ),
                ],
              ),
            )
          else
            for (final profile in profiles) ...[
              Builder(
                builder: (context) {
                  final norm = ChannelConfig.normalizeServerUrl(profile.serverUrl);
                  final linkedCount = channels
                      .where(
                        (c) =>
                            c.serverProfileId == profile.id || (c.serverProfileId == null && ChannelConfig.normalizeServerUrl(c.serverUrl) == norm),
                      )
                      .length;
                  final isProbing = _probingProfileId == profile.id;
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
                                color: theme.colorScheme.primary.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Icon(Icons.dns_outlined, size: 20, color: theme.colorScheme.primary),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(profile.name, style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600)),
                                  const SizedBox(height: 2),
                                  Text(
                                    profile.serverUrl,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 11.5, color: colorScheme.onSurfaceVariant, fontFamily: 'monospace'),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            if (profile.isControlPlaneOwner)
                              const RmsendStatusPill(label: '所有者 · 自动同步', color: Colors.green, icon: Icons.verified_user_outlined)
                            else if (profile.role == 'pending')
                              const RmsendStatusPill(label: '待所有者批准', color: Colors.orange, icon: Icons.hourglass_top)
                            else if (profile.role == 'revoked')
                              const RmsendStatusPill(label: '已被撤销', color: Colors.red, icon: Icons.gpp_bad_outlined),
                            RmsendStatusPill(label: '$linkedCount 个关联频道', color: Colors.blue),
                            if (profile.hasAccessToken) const RmsendStatusPill(label: '访问令牌保护', color: Colors.teal, icon: Icons.lock_outline),
                            if (profile.hasTurn) const RmsendStatusPill(label: 'TURN 中继', color: Colors.blueGrey),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Divider(height: 1, color: theme.colorScheme.outlineVariant.withValues(alpha: 0.45)),
                        Wrap(
                          alignment: WrapAlignment.end,
                          spacing: 2,
                          children: [
                            TextButton.icon(
                              style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                              onPressed: isProbing ? null : () => _probeProfile(profile),
                              icon: isProbing
                                  ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                                  : const Icon(Icons.wifi_tethering, size: 17),
                              label: Text(isProbing ? '测试中...' : '测试连接'),
                            ),
                            if (profile.isControlPlaneManaged)
                              TextButton.icon(
                                style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                                onPressed: () => openServerControlDetail(context, profile),
                                icon: const Icon(Icons.settings_outlined, size: 17),
                                label: const Text('同步与设备管理'),
                              )
                            else
                              TextButton.icon(
                                style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                                onPressed: () => showServerProfileExportDialog(context, profile),
                                icon: const Icon(Icons.qr_code_2, size: 17),
                                label: const Text('导出/备份'),
                              ),
                            if (!profile.isControlPlaneManaged)
                              TextButton.icon(
                                style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                                onPressed: () => _addOrEdit(profile),
                                icon: const Icon(Icons.edit_outlined, size: 17),
                                label: const Text('编辑'),
                              ),
                            IconButton(
                              tooltip: '删除',
                              visualDensity: VisualDensity.compact,
                              onPressed: () => _confirmDelete(profile),
                              icon: const Icon(Icons.delete_outline, size: 19),
                            ),
                          ],
                        ),
                      ],
                    ),
                  );
                },
              ),
            ],
        ],
      ),
    );
  }
}

Future<ServerProfile?> showServerProfileEditDialog(
  BuildContext context, {
  ServerProfile? existing,
}) {
  return showRmsendResponsiveForm<ServerProfile>(
    context: context,
    builder: (_) => _ServerProfileEditDialog(existing: existing),
  );
}

class _ServerProfileEditDialog extends StatefulWidget {
  final ServerProfile? existing;

  const _ServerProfileEditDialog({this.existing});

  @override
  State<_ServerProfileEditDialog> createState() => _ServerProfileEditDialogState();
}

class _ServerProfileEditDialogState extends State<_ServerProfileEditDialog> {
  late final TextEditingController _nameController;
  late final TextEditingController _urlController;
  late final TextEditingController _tokenController;
  late final TextEditingController _stunController;
  late final TextEditingController _turnUrlController;
  late final TextEditingController _turnUserController;
  late final TextEditingController _turnCredController;
  bool _obscureToken = true;
  bool _probing = false;
  webrtc.RsSignalingProbeResult? _probeResult;
  String? _validationError;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _nameController = TextEditingController(text: e?.name ?? '');
    _urlController = TextEditingController(text: e?.serverUrl ?? 'wss://');
    _tokenController = TextEditingController(text: e?.serverToken ?? '');
    _stunController = TextEditingController(text: (e?.stunServers ?? defaultStunServers).join(', '));
    _turnUrlController = TextEditingController(text: e?.turnUrl ?? '');
    _turnUserController = TextEditingController(text: e?.turnUsername ?? '');
    _turnCredController = TextEditingController(text: e?.turnCredential ?? '');
  }

  @override
  void dispose() {
    _nameController.dispose();
    _urlController.dispose();
    _tokenController.dispose();
    _stunController.dispose();
    _turnUrlController.dispose();
    _turnUserController.dispose();
    _turnCredController.dispose();
    super.dispose();
  }

  Future<void> _testConnection() async {
    final url = _urlController.text.trim();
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
      serverToken: _tokenController.text.trim().isEmpty ? null : _tokenController.text.trim(),
    );
    if (!mounted) return;
    setState(() {
      _probing = false;
      _probeResult = res;
    });
  }

  void _save() {
    final url = _urlController.text.trim();
    if (!ChannelConfig.isValidServerUrl(url)) {
      setState(() => _validationError = '服务器地址需以 ws:// 或 wss:// 开头');
      return;
    }
    final uri = Uri.tryParse(url);
    final fallbackName = (uri != null && uri.host.isNotEmpty) ? uri.host : url;
    final name = _nameController.text.trim().isEmpty ? fallbackName : _nameController.text.trim();
    final stuns = _stunController.text.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
    Navigator.of(context).pop(
      ServerProfile(
        id: widget.existing?.id ?? _uuid.v4(),
        name: name,
        serverUrl: url,
        serverToken: _tokenController.text.trim(),
        stunServers: stuns.isNotEmpty ? stuns : List<String>.from(defaultStunServers),
        turnUrl: _turnUrlController.text.trim(),
        turnUsername: _turnUserController.text.trim(),
        turnCredential: _turnCredController.text,
        createdAtMs: widget.existing?.createdAtMs ?? DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return RmsendResponsiveFormDialog(
      title: widget.existing == null ? '新建自建服务器' : '编辑服务器配置',
      mobileActions: [
        FilledButton(onPressed: _save, child: const Text('保存')),
      ],
      desktopActions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消')),
        FilledButton(onPressed: _save, child: const Text('保存')),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          RmsendSectionCard(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('基本信息与连接', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
                const SizedBox(height: 12),
                TextField(controller: _nameController, decoration: rmsendFieldDecoration(context, '服务器名称（如：阿里云主节点）')),
                const SizedBox(height: 12),
                TextField(
                  controller: _urlController,
                  keyboardType: TextInputType.url,
                  decoration: rmsendFieldDecoration(context, '信令服务器 URL', hintText: 'wss://rmsend.example.com/v1/ws'),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _tokenController,
                  obscureText: _obscureToken,
                  decoration: rmsendFieldDecoration(
                    context,
                    externalServerTokenLabel,
                    helperText: externalServerTokenHelp,
                    suffixIcon: IconButton(
                      onPressed: () => setState(() => _obscureToken = !_obscureToken),
                      icon: Icon(_obscureToken ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    OutlinedButton.icon(
                      onPressed: _probing ? null : _testConnection,
                      icon: _probing
                          ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.wifi_tethering, size: 18),
                      label: Text(_probing ? '正在测试连接...' : '测试连接'),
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
          RmsendSectionCard(
            padding: EdgeInsets.zero,
            child: Theme(
              data: theme.copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                tilePadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
                childrenPadding: const EdgeInsets.fromLTRB(14, 4, 14, 14),
                title: Text('STUN / TURN 高级设置', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
                subtitle: Text('填写后，不在同一网络且无法直连时，会自动通过服务器帮忙转发大文件', style: TextStyle(fontSize: 12, color: colorScheme.onSurfaceVariant)),
                children: [
                  TextField(controller: _stunController, decoration: rmsendFieldDecoration(context, 'STUN 服务器（逗号分隔）')),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _turnUrlController,
                    decoration: rmsendFieldDecoration(
                      context,
                      'TURN 地址（可选）',
                      hintText: 'free.expressturn.com:3478 或 turn:host:3478',
                      helperText: '直接粘贴地址即可（如 1.2.3.4:3478，仅支持 UDP）',
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(controller: _turnUserController, decoration: rmsendFieldDecoration(context, 'TURN 用户名（可选）')),
                  const SizedBox(height: 12),
                  TextField(controller: _turnCredController, decoration: rmsendFieldDecoration(context, 'TURN 密码（可选）')),
                ],
              ),
            ),
          ),
          if (_validationError != null) ...[
            const SizedBox(height: 10),
            Text(_validationError!, style: TextStyle(fontSize: 12.5, color: colorScheme.error)),
          ],
        ],
      ),
    );
  }
}

/// Imports a `rmsend://server?d=...` or password-encrypted `rmsend://server?e=...` string.
Future<ServerProfile?> showServerConfigImportDialog(
  BuildContext context,
  Ref ref, {
  String? initialRaw,
}) async {
  final raw =
      initialRaw ??
      await showDialog<String>(
        context: context,
        builder: (dialogContext) => const _ServerRawInputDialog(),
      );
  if (raw == null || raw.trim().isEmpty || !context.mounted) {
    return null;
  }

  final parsed = ServerProfile.tryParseUri(raw);
  if (parsed == null) {
    context.showSnackBar('配置串不是有效的 rmsend://server 链接');
    return null;
  }

  ServerProfile? profile;
  switch (parsed) {
    case PlainServerUri(:final profile, :final claimCode):
      if (claimCode != null && claimCode.isNotEmpty && context.mounted) {
        final outcome = await ref.notifier(controlPlaneProvider).addOrConnectServer(raw, claimCode: claimCode);
        if (!context.mounted) return outcome.profile;
        if (outcome.isSuccess && outcome.profile != null) {
          context.showSnackBar(outcome.message);
          await openServerControlDetail(context, outcome.profile!);
          return outcome.profile;
        }
        if (outcome.kind == AddServerOutcomeKind.legacyServer && outcome.profile != null) {
          context.showSnackBar(outcome.message);
          return outcome.profile;
        }
        if (outcome.kind != AddServerOutcomeKind.failed) return outcome.profile;
        context.showSnackBar(outcome.message);
        return null;
      }
      return _confirmAndSaveImportedProfile(context, ref, profile);
    case EncryptedServerUri(:final encodedPayload):
      profile = await showDialog<ServerProfile>(
        context: context,
        builder: (_) => _DecryptServerPasswordDialog(encodedPayload: encodedPayload),
      );
      if (profile == null || !context.mounted) {
        return null;
      }
      return _confirmAndSaveImportedProfile(context, ref, profile);
  }
}

Future<ServerProfile?> _confirmAndSaveImportedProfile(
  BuildContext context,
  Ref ref,
  ServerProfile profile,
) async {
  final notifier = ref.notifier(serverProfilesProvider);
  final existing = notifier.findMatchingUrl(profile.serverUrl);
  if (existing != null) {
    final overwrite = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('发现已有相同服务器'),
        content: Text('已存在地址相同的服务器「${existing.name}」。\n是否用新导入的配置覆盖更新并同步到关联频道？'),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.of(dialogContext).pop(true), child: const Text('覆盖更新')),
        ],
      ),
    );
    if (overwrite != true) return null;
    final merged = profile.copyWith(id: existing.id, createdAtMs: existing.createdAtMs);
    await notifier.updateProfile(merged, syncLinkedChannels: true);
    if (context.mounted) {
      context.showSnackBar('已更新服务器：${merged.name}');
    }
    return merged;
  }

  await notifier.addProfile(profile);
  if (context.mounted) {
    context.showSnackBar('已导入服务器：${profile.name}');
  }
  return profile;
}

class _ServerRawInputDialog extends StatefulWidget {
  const _ServerRawInputDialog();

  @override
  State<_ServerRawInputDialog> createState() => _ServerRawInputDialogState();
}

class _ServerRawInputDialogState extends State<_ServerRawInputDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
      title: const Text('导入服务器配置串'),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _controller,
              maxLines: 3,
              decoration: const InputDecoration(
                labelText: 'rmsend://server?d=... 或 ?e=...',
                contentPadding: EdgeInsets.all(12),
              ),
            ),
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () async {
                  final data = await Clipboard.getData(Clipboard.kTextPlain);
                  if (data?.text != null) {
                    _controller.text = data!.text!.trim();
                  }
                },
                icon: const Icon(Icons.paste, size: 18),
                label: const Text('粘贴剪贴板'),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.of(context).pop(_controller.text.trim()), child: const Text('下一步')),
      ],
    );
  }
}

class _DecryptServerPasswordDialog extends StatefulWidget {
  final String encodedPayload;

  const _DecryptServerPasswordDialog({required this.encodedPayload});

  @override
  State<_DecryptServerPasswordDialog> createState() => _DecryptServerPasswordDialogState();
}

class _DecryptServerPasswordDialogState extends State<_DecryptServerPasswordDialog> {
  final _passwordController = TextEditingController();
  bool _obscure = true;
  bool _decrypting = false;
  String? _error;

  @override
  void dispose() {
    _passwordController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final password = _passwordController.text;
    if (password.isEmpty) {
      setState(() => _error = '请输入安全密码');
      return;
    }
    setState(() {
      _decrypting = true;
      _error = null;
    });
    try {
      final profile = await ServerProfile.decryptEncryptedUri(widget.encodedPayload, password);
      if (mounted) {
        Navigator.of(context).pop(profile);
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _decrypting = false;
          _error = '安全密码错误或配置串已损坏';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
      title: const Text('输入安全密码复原服务器'),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('该配置串已使用 ChaCha20-Poly1305 加密，输入正确的安全密码后才能解密复原。', style: TextStyle(fontSize: 13)),
            const SizedBox(height: 12),
            TextField(
              controller: _passwordController,
              obscureText: _obscure,
              autofocus: true,
              onSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                labelText: '安全密码',
                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                suffixIcon: IconButton(
                  onPressed: () => setState(() => _obscure = !_obscure),
                  icon: Icon(_obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                ),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(_error!, style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.error)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消')),
        FilledButton(onPressed: _decrypting ? null : _submit, child: Text(_decrypting ? '解密中...' : '解密导入')),
      ],
    );
  }
}

/// Exports a [ServerProfile] as a password-encrypted `rmsend://server?e=...` backup
/// (recommended) or optional plaintext `rmsend://server?d=...`.
Future<void> showServerProfileExportDialog(BuildContext context, ServerProfile profile) {
  return showRmsendResponsiveForm<void>(
    context: context,
    builder: (_) => _ServerProfileExportDialog(profile: profile),
  );
}

class _ServerProfileExportDialog extends StatefulWidget {
  final ServerProfile profile;

  const _ServerProfileExportDialog({required this.profile});

  @override
  State<_ServerProfileExportDialog> createState() => _ServerProfileExportDialogState();
}

class _ServerProfileExportDialogState extends State<_ServerProfileExportDialog> {
  final _passwordController = TextEditingController();
  bool _encrypt = true;
  bool _obscure = true;
  String? _generatedUri;
  String? _error;

  @override
  void dispose() {
    _passwordController.dispose();
    super.dispose();
  }

  Future<void> _generate() async {
    if (!_encrypt) {
      setState(() {
        _error = null;
        _generatedUri = widget.profile.toPlainShareUri();
      });
      return;
    }
    final password = _passwordController.text;
    if (password.length < 4) {
      setState(() => _error = '请设置至少 4 位安全密码');
      return;
    }
    try {
      final uri = await widget.profile.toEncryptedShareUri(password);
      if (mounted) {
        setState(() {
          _error = null;
          _generatedUri = uri;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _error = '加密失败：$e');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final uri = _generatedUri;
    final copyButton = uri == null
        ? null
        : FilledButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: uri));
              if (context.mounted) {
                context.showSnackBar('已复制服务器配置串');
              }
            },
            icon: const Icon(Icons.copy, size: 18),
            label: const Text('复制配置串'),
          );

    return RmsendResponsiveFormDialog(
      title: '导出服务器：${widget.profile.name}',
      maxWidth: 440,
      mobileActions: [
        if (copyButton != null) copyButton else OutlinedButton(onPressed: () => Navigator.of(context).pop(), child: const Text('关闭')),
      ],
      desktopActions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('关闭')),
        ?copyButton,
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          RmsendSectionCard(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('使用安全密码加密备份（推荐）'),
                  subtitle: Text(_encrypt ? '生成 rmsend://server?e=...，复原时必须输对密码' : '生成明文 rmsend://server?d=...，请勿保存在公开聊天记录中'),
                  value: _encrypt,
                  onChanged: (v) => setState(() {
                    _encrypt = v;
                    _generatedUri = null;
                    _error = null;
                  }),
                ),
                if (_encrypt) ...[
                  const SizedBox(height: 8),
                  TextField(
                    controller: _passwordController,
                    obscureText: _obscure,
                    decoration: rmsendFieldDecoration(
                      context,
                      '备份安全密码',
                      suffixIcon: IconButton(
                        onPressed: () => setState(() => _obscure = !_obscure),
                        icon: Icon(_obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                      ),
                    ),
                  ),
                ],
                if (_error != null) ...[
                  const SizedBox(height: 8),
                  Text(_error!, style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.error)),
                ],
                const SizedBox(height: 12),
                FilledButton.tonal(
                  onPressed: _generate,
                  child: Text(uri == null ? '生成配置串与二维码' : '重新生成'),
                ),
              ],
            ),
          ),
          if (uri != null) ...[
            const SizedBox(height: 12),
            RmsendSectionCard(
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12)),
                    child: SizedBox(width: 200, height: 200, child: PrettyQrView.data(data: uri)),
                  ),
                  const SizedBox(height: 10),
                  SelectableText(uri, maxLines: 3, style: TextStyle(fontSize: 11, color: Theme.of(context).colorScheme.onSurfaceVariant)),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}
