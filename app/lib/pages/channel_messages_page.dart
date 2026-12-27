import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/pages/tabs/chat_tab.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:refena_flutter/refena_flutter.dart';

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

/// Standalone page wrapper around [ChatTab] for pushed navigation routes.
class ChannelMessagesPage extends StatelessWidget {
  const ChannelMessagesPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('聊天与剪贴板')),
      body: const ChatTab(),
    );
  }
}
