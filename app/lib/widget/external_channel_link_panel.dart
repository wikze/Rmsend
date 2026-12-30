import 'package:flutter/material.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/pages/control_plane/server_control_pages.dart';
import 'package:localsend_app/provider/control_plane/external_channel_link.dart';

/// Access-token helper copy shared by the external link panel and legacy server fields.
const externalServerTokenLabel = '服务器访问令牌（SERVER_ACCESS_TOKEN）';
const externalServerTokenHelp = '由服务器部署者在 .env 中设置。服务端没有设置时可以留空。它不是频道密码，也不是导出配置时的加密密码。';

/// Standalone panel that renders the external-channel-link state machine.
///
/// It takes the resolved [ExternalChannelLink] plus callbacks, so it can be mounted
/// in isolation in widget tests without booting the app or touching the network.
/// A null [link] means the resolution is still in progress (loading state).
class ExternalChannelLinkPanel extends StatefulWidget {
  final ChannelConfig channel;
  final ExternalChannelLink? link;
  final String? pendingCode;
  final String? errorText;
  final bool busy;

  /// Request owner: show the existing AddServerDialog / registerDevice flow.
  final Future<void> Function()? onRequestOwner;

  /// Save the legacy server profile from the channel's own (already verified) values.
  final Future<void> Function()? onSaveLegacy;

  /// Probe with a (possibly empty) token; returns an error message or null on success.
  final Future<String?> Function(String token)? onSubmitLegacyToken;

  /// Re-run the capability/signaling probes.
  final Future<void> Function()? onRetry;

  /// Open the existing server control detail page.
  final VoidCallback? onViewProgress;

  /// Retry the forced full sync after an owner link was attached but sync failed.
  final Future<void> Function()? onRetrySync;

  const ExternalChannelLinkPanel({
    super.key,
    required this.channel,
    required this.link,
    this.pendingCode,
    this.errorText,
    this.busy = false,
    this.onRequestOwner,
    this.onSaveLegacy,
    this.onSubmitLegacyToken,
    this.onRetry,
    this.onViewProgress,
    this.onRetrySync,
  });

  @override
  State<ExternalChannelLinkPanel> createState() => _ExternalChannelLinkPanelState();
}

class _ExternalChannelLinkPanelState extends State<ExternalChannelLinkPanel> {
  final TextEditingController _tokenController = TextEditingController();
  bool _submitting = false;
  String? _inlineError;

  @override
  void dispose() {
    _tokenController.dispose();
    super.dispose();
  }

  bool get _busy => widget.busy || _submitting;

  Future<void> _runAction(Future<void> Function()? action) async {
    if (_busy || action == null) return;
    setState(() {
      _submitting = true;
      _inlineError = null;
    });
    try {
      await action();
    } catch (e) {
      if (mounted) setState(() => _inlineError = '操作失败：$e');
    }
    if (mounted) {
      setState(() => _submitting = false);
    }
  }

  Future<String?> _submitToken(String token) async {
    final callback = widget.onSubmitLegacyToken;
    if (callback == null) return '此操作不可用';
    return callback(token.trim());
  }

  Future<void> _submitInlineToken() async {
    if (_busy) return;
    setState(() {
      _submitting = true;
      _inlineError = null;
    });
    String? error;
    try {
      error = await _submitToken(_tokenController.text);
    } catch (e) {
      error = '验证失败：$e';
    }
    if (!mounted) return;
    setState(() {
      _submitting = false;
      _inlineError = error;
    });
  }

  /// Secondary (collapsed) entry used by guestTicket / probeFailed: the token
  /// input only exists inside a separate dialog, never inline in the panel.
  Future<void> _openLegacyTokenDialog() async {
    if (_busy) return;
    final submitted = await showDialog<String>(
      context: context,
      builder: (_) => const _LegacyTokenDialog(),
    );
    if (submitted == null || !mounted) return;
    setState(() {
      _submitting = true;
      _inlineError = null;
    });
    String? error;
    try {
      error = await _submitToken(submitted);
    } catch (e) {
      error = '验证失败：$e';
    }
    if (!mounted) return;
    setState(() {
      _submitting = false;
      _inlineError = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final link = widget.link;
    if (link == null) {
      return _shell(
        icon: Icons.hourglass_empty,
        children: [
          Row(
            children: [
              const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
              const SizedBox(width: 10),
              Expanded(
                child: Text('正在判断服务器类型与当前设备的权限…', style: TextStyle(fontSize: 12.5, color: Theme.of(context).colorScheme.onSurfaceVariant)),
              ),
            ],
          ),
        ],
      );
    }

    return switch (link.kind) {
      ExternalChannelLinkKind.linkedOwner => _buildLinkedOwner(context, link),
      ExternalChannelLinkKind.controlPlaneCanApply => _buildControlPlaneCanApply(context, link),
      ExternalChannelLinkKind.pendingApproval => _buildPendingApproval(context, link),
      ExternalChannelLinkKind.legacyCanSave => _buildLegacyCanSave(context, link),
      ExternalChannelLinkKind.legacyNeedsToken => _buildLegacyNeedsToken(context, link),
      ExternalChannelLinkKind.guestTicket => _buildGuestTicket(context, link),
      ExternalChannelLinkKind.probeFailed => _buildProbeFailed(context, link),
    };
  }

  Widget _shell({required IconData icon, required List<Widget> children, Color? accent}) {
    final theme = Theme.of(context);
    final color = accent ?? theme.colorScheme.primary;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.25)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(icon, size: 18, color: color),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
              ),
            ],
          ),
          if (_inlineError != null) ...[
            const SizedBox(height: 8),
            Text(_inlineError!, style: TextStyle(fontSize: 12, color: theme.colorScheme.error)),
          ],
        ],
      ),
    );
  }

  Widget _title(String text) => Text(text, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600));

  Widget _body(String text) => Padding(
    padding: const EdgeInsets.only(top: 4),
    child: Text(text, style: TextStyle(fontSize: 12, height: 1.4, color: Theme.of(context).colorScheme.onSurfaceVariant)),
  );

  Widget _errorLine(String? text) {
    if (text == null || text.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Text(text, style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.error)),
    );
  }

  Widget _buildLinkedOwner(BuildContext context, ExternalChannelLink link) {
    final profile = link.profile;
    final name = profile?.name ?? '服务器';
    return _shell(
      icon: Icons.verified_user_outlined,
      accent: Colors.green,
      children: [
        _title('已关联服务器：$name'),
        if (widget.errorText != null) ...[
          _errorLine(widget.errorText),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (widget.onRetrySync != null)
                FilledButton.icon(
                  key: const Key('external_link_retry_sync_button'),
                  onPressed: _busy ? null : () => _runAction(widget.onRetrySync),
                  icon: const Icon(Icons.refresh, size: 16),
                  label: const Text('重试同步'),
                ),
              if (widget.onViewProgress != null)
                TextButton(
                  key: const Key('external_link_open_server_button'),
                  onPressed: widget.onViewProgress,
                  child: const Text('查看服务器详情'),
                ),
            ],
          ),
        ] else ...[
          _body('这台设备已是该服务器的所有者设备，频道会自动同步。'),
          if (widget.onViewProgress != null) ...[
            const SizedBox(height: 6),
            TextButton(
              key: const Key('external_link_open_server_button'),
              onPressed: widget.onViewProgress,
              child: const Text('查看服务器详情'),
            ),
          ],
        ],
      ],
    );
  }

  Widget _buildControlPlaneCanApply(BuildContext context, ExternalChannelLink link) {
    return _shell(
      icon: Icons.admin_panel_settings_outlined,
      children: [
        _title('此服务器由控制面管理'),
        _body('这台设备还不是服务器的所有者设备。频道可以直接使用；要管理服务器并自动同步频道，请申请成为所有者，由已有所有者设备批准。'),
        const SizedBox(height: 8),
        FilledButton.icon(
          key: const Key('external_link_request_owner_button'),
          onPressed: _busy || widget.onRequestOwner == null ? null : () => _runAction(widget.onRequestOwner),
          icon: _busy
              ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.person_add_alt_1, size: 17),
          label: const Text('申请成为所有者设备'),
        ),
      ],
    );
  }

  Widget _buildPendingApproval(BuildContext context, ExternalChannelLink link) {
    final code = widget.pendingCode;
    return _shell(
      icon: Icons.hourglass_top_outlined,
      accent: Colors.orange,
      children: [
        _title('已提交申请，等待已有所有者设备批准'),
        _body('请在此设备上核对下方验证码，并让已在线的所有者设备批准本次申请。'),
        if (code != null && code.isNotEmpty) ...[
          const SizedBox(height: 10),
          VerificationCodePanel(code: code, label: '本机申请验证码（10 分钟内有效）'),
        ],
        const SizedBox(height: 8),
        OutlinedButton.icon(
          key: const Key('external_link_view_progress_button'),
          onPressed: widget.onViewProgress,
          icon: const Icon(Icons.timeline, size: 17),
          label: const Text('查看进度'),
        ),
      ],
    );
  }

  Widget _buildLegacyCanSave(BuildContext context, ExternalChannelLink link) {
    return _shell(
      icon: Icons.bookmark_add_outlined,
      children: [
        _title('来自分享链接的频道'),
        _body('链接已包含这台服务器的连接信息，可以保存为服务器档案，以后新建频道时直接复用。'),
        const SizedBox(height: 8),
        FilledButton.icon(
          key: const Key('external_link_save_legacy_button'),
          onPressed: _busy || widget.onSaveLegacy == null ? null : () => _runAction(widget.onSaveLegacy),
          icon: _busy
              ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.save_outlined, size: 17),
          label: const Text('保存为我的服务器'),
        ),
      ],
    );
  }

  Widget _buildLegacyNeedsToken(BuildContext context, ExternalChannelLink link) {
    return _shell(
      icon: Icons.vpn_key_outlined,
      accent: Colors.orange,
      children: [
        _title('旧版服务器需要访问令牌'),
        if (link.tokenRejected) _body('链接中的访问令牌已失效，请向所有者确认，或输入新的服务器访问令牌。'),
        const SizedBox(height: 8),
        TextField(
          key: const Key('external_link_token_field'),
          controller: _tokenController,
          enabled: !_busy,
          decoration: const InputDecoration(
            labelText: externalServerTokenLabel,
            helperText: externalServerTokenHelp,
            helperMaxLines: 4,
          ),
          onSubmitted: (_) => _submitInlineToken(),
        ),
        _errorLine(link.message),
        const SizedBox(height: 8),
        FilledButton.icon(
          key: const Key('external_link_token_submit_button'),
          onPressed: _busy ? null : _submitInlineToken,
          icon: _busy
              ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.verified_outlined, size: 17),
          label: const Text('验证并保存'),
        ),
      ],
    );
  }

  Widget _buildGuestTicket(BuildContext context, ExternalChannelLink link) {
    return _shell(
      icon: Icons.confirmation_number_outlined,
      accent: Colors.teal,
      children: [
        _title('单频道访客邀请'),
        _body('这是单频道访客邀请，只能加入这个频道，不能作为服务器档案或所有者凭证。'),
        if (link.message != null && link.message!.isNotEmpty) _errorLine(link.message),
        const SizedBox(height: 4),
        Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            tilePadding: EdgeInsets.zero,
            childrenPadding: const EdgeInsets.only(bottom: 4),
            title: const Text('旧版服务器选项', style: TextStyle(fontSize: 12.5)),
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const Key('external_link_legacy_token_entry'),
                  onPressed: _busy ? null : _openLegacyTokenDialog,
                  icon: const Icon(Icons.vpn_key_outlined, size: 16),
                  label: const Text('输入服务器访问令牌'),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildProbeFailed(BuildContext context, ExternalChannelLink link) {
    return _shell(
      icon: Icons.error_outline,
      accent: Theme.of(context).colorScheme.error,
      children: [
        _title('无法判断服务器类型'),
        _body(link.message ?? '探测失败，请检查网络后重试。'),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          key: const Key('external_link_retry_button'),
          onPressed: _busy || widget.onRetry == null ? null : () => _runAction(widget.onRetry),
          icon: const Icon(Icons.refresh, size: 17),
          label: const Text('重试'),
        ),
        Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            tilePadding: EdgeInsets.zero,
            childrenPadding: const EdgeInsets.only(bottom: 4),
            title: const Text('手动填写服务器访问令牌（旧版）', style: TextStyle(fontSize: 12.5)),
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const Key('external_link_legacy_token_entry'),
                  onPressed: _busy ? null : _openLegacyTokenDialog,
                  icon: const Icon(Icons.vpn_key_outlined, size: 16),
                  label: const Text('输入服务器访问令牌'),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Owns its [TextEditingController] so it outlives the dialog's pop transition.
class _LegacyTokenDialog extends StatefulWidget {
  const _LegacyTokenDialog();

  @override
  State<_LegacyTokenDialog> createState() => _LegacyTokenDialogState();
}

class _LegacyTokenDialogState extends State<_LegacyTokenDialog> {
  final TextEditingController _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('输入旧版服务器访问令牌'),
      content: SizedBox(
        width: 360,
        child: TextField(
          controller: _controller,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: externalServerTokenLabel,
            helperText: externalServerTokenHelp,
            helperMaxLines: 4,
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.of(context).pop(_controller.text.trim()), child: const Text('验证')),
      ],
    );
  }
}
