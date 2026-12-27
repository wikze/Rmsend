import 'package:flutter/material.dart';
import 'package:localsend_app/pages/channel_messages_page.dart';
import 'package:localsend_app/pages/tabs/channels_tab.dart';
import 'package:routerino/routerino.dart';

/// Standalone route wrapper around [ChannelsTab].
class ChannelsPage extends StatefulWidget {
  const ChannelsPage({super.key});

  @override
  State<ChannelsPage> createState() => _ChannelsPageState();
}

class _ChannelsPageState extends State<ChannelsPage> {
  final _tabKey = GlobalKey<ChannelsTabState>();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('公网频道'),
        actions: [
          IconButton(
            tooltip: '消息与剪贴板',
            icon: const Icon(Icons.chat_bubble_outline),
            onPressed: () async => await context.push(() => const ChannelMessagesPage()),
          ),
          IconButton(
            tooltip: '导入分享链接',
            icon: const Icon(Icons.qr_code_scanner),
            onPressed: () => _tabKey.currentState?.openImportDialog(),
          ),
          IconButton(
            tooltip: '添加频道',
            icon: const Icon(Icons.add),
            onPressed: () => _tabKey.currentState?.openAddOrEditDialog(),
          ),
        ],
      ),
      body: ChannelsTab(key: _tabKey, showHeader: false),
    );
  }
}
