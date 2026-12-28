import 'dart:async';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/config/theme.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/persistence/channel_text_message.dart';
import 'package:localsend_app/model/state/nearby_devices_state.dart';
import 'package:localsend_app/pages/home_page.dart';
import 'package:localsend_app/pages/home_page_controller.dart';
import 'package:localsend_app/provider/channels_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/scan_facade.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/provider/network/webrtc/channel_messages_provider.dart';
import 'package:localsend_app/provider/network/webrtc/clipboard_sync_service.dart';
import 'package:localsend_app/provider/network/webrtc/signaling_provider.dart';
import 'package:localsend_app/provider/network/webrtc/webrtc_sender.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart' as android_channel;
import 'package:localsend_app/util/native/cross_file_converters.dart';
import 'package:localsend_app/util/native/platform_check.dart';
import 'package:localsend_app/util/send_ignore.dart';
import 'package:localsend_app/util/system_date_time_formatter.dart';
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:localsend_app/widget/clipboard_sync_settings_content.dart';
import 'package:localsend_app/widget/rmsend_ui.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/rust/api/metadata.dart';
import 'package:localsend_isolates/rust/api/model.dart' show FileMetadata;
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:localsend_isolates/util/file_path_helper.dart';
import 'package:path/path.dart' as p;
import 'package:refena_flutter/refena_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

final _urlPattern = RegExp(r'''https?://[^\s<>"'\u3000-\u303F\uFF00-\uFFEF]+''', caseSensitive: false);

String _trimUrlTrailingPunctuation(String raw) {
  var result = raw;
  while (result.isNotEmpty) {
    final last = result[result.length - 1];
    if ('.,;:!?\'"，。！？；：'.contains(last)) {
      result = result.substring(0, result.length - 1);
      continue;
    }
    if (last == ')' && '('.allMatches(result).length < ')'.allMatches(result).length) {
      result = result.substring(0, result.length - 1);
      continue;
    }
    if (last == ']' && '['.allMatches(result).length < ']'.allMatches(result).length) {
      result = result.substring(0, result.length - 1);
      continue;
    }
    if (last == '}' && '{'.allMatches(result).length < '}'.allMatches(result).length) {
      result = result.substring(0, result.length - 1);
      continue;
    }
    break;
  }
  return result;
}

/// Extracts unique, valid HTTP/HTTPS URLs from [text] in order of appearance.
List<String> extractMessageUrls(String text) {
  final seen = <String>{};
  final urls = <String>[];
  for (final match in _urlPattern.allMatches(text)) {
    final cleaned = _trimUrlTrailingPunctuation(match.group(0)!);
    final uri = Uri.tryParse(cleaned);
    if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https') && uri.host.isNotEmpty) {
      if (seen.add(cleaned)) {
        urls.add(cleaned);
      }
    }
  }
  return urls;
}

List<TextSpan> _buildHighlightedSpans(String text, Color linkColor) {
  final spans = <TextSpan>[];
  var cursor = 0;
  for (final match in _urlPattern.allMatches(text)) {
    final raw = match.group(0)!;
    final cleaned = _trimUrlTrailingPunctuation(raw);
    final uri = Uri.tryParse(cleaned);
    final isValid = uri != null && (uri.scheme == 'http' || uri.scheme == 'https') && uri.host.isNotEmpty;
    if (!isValid) {
      continue;
    }
    if (match.start > cursor) {
      spans.add(TextSpan(text: text.substring(cursor, match.start)));
    }
    spans.add(
      TextSpan(
        text: cleaned,
        style: TextStyle(
          color: linkColor,
          decoration: TextDecoration.underline,
          decorationColor: linkColor,
        ),
      ),
    );
    cursor = match.start + cleaned.length;
  }
  if (cursor < text.length) {
    spans.add(TextSpan(text: text.substring(cursor)));
  }
  return spans;
}

/// Reusable modal bottom sheet for configuring personal-channel clipboard sync.
Future<void> showClipboardSyncSettingsSheet(BuildContext context) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) {
      return const SafeArea(
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(16, 0, 16, 20),
          child: ClipboardSyncSettingsContent(showTitle: true),
        ),
      );
    },
  );
}

class _ChatRoom {
  final String id;
  final String name;
  final bool isLan;
  final ChannelConfig? channelConfig;
  final ChannelConnectionStatus? status;
  final int onlinePeerCount;
  final int unreadCount;
  final ChannelTextMessage? latestMessage;

  const _ChatRoom({
    required this.id,
    required this.name,
    required this.isLan,
    required this.channelConfig,
    required this.status,
    required this.onlinePeerCount,
    required this.unreadCount,
    required this.latestMessage,
  });

  bool get isPersonal => channelConfig?.isPersonal ?? false;
  bool get isConnected => isLan || status?.phase == ChannelConnectionPhase.connected;
}

class _PeerTarget {
  final String key;
  final String label;
  final Device? device;

  const _PeerTarget({
    required this.key,
    required this.label,
    required this.device,
  });
}

/// Converts dropped files and directories into a deduplicated list of [CrossFile]s,
/// recursively expanding directories while respecting [SendIgnore].
Future<List<CrossFile>> collectCrossFilesFromDroppedItems(
  List<XFile> items, {
  Future<FileMetadata?> Function(String path)? metadataReader,
  Future<CrossFile> Function(XFile file)? fileConverter,
}) async {
  final readMeta = metadataReader ?? (String path) => readFileMetadata(path: path);
  final convertFile = fileConverter ?? CrossFileConverters.convertXFile;
  final result = <CrossFile>[];

  void addIfUnique(CrossFile file) {
    if (!result.any((existing) => existing.isSameFile(otherFile: file))) {
      result.add(file);
    }
  }

  for (final item in items) {
    final path = item.path;
    if (path.isNotEmpty && Directory(path).existsSync()) {
      final directoryName = p.basename(path);
      final sendIgnore = SendIgnore();
      await for (final entity in Directory(path).list(recursive: true)) {
        if (entity is! File) {
          continue;
        }
        final innerRelative = p.relative(entity.path, from: path).replaceAll('\\', '/');
        final relative = '$directoryName/$innerRelative';
        if (sendIgnore.isIgnoreFile(p.basename(entity.path))) {
          sendIgnore.loadIgnoreContent(
            parentPath: innerRelative.contains('/') ? p.dirname(innerRelative) : null,
            ignoreContents: await entity.readAsLines(),
          );
          continue;
        }
        if (sendIgnore.isIgnored(innerRelative)) {
          continue;
        }
        final metadata = await readMeta(entity.path);
        addIfUnique(
          CrossFile(
            name: relative,
            fileType: relative.guessFileType(),
            size: entity.lengthSync(),
            thumbnail: null,
            asset: null,
            path: entity.path,
            bytes: null,
            lastModified: metadata?.modified,
            lastAccessed: metadata?.accessed,
          ),
        );
      }
    } else {
      addIfUnique(await convertFile(item));
    }
  }

  return result;
}

/// Dedicated per-channel chat and clipboard tab.
///
/// Each configured public channel gets its own isolated room, plus a synthetic
/// LAN room compatible with official LocalSend's v2 text transfer protocol.
class ChatTab extends StatefulWidget {
  const ChatTab({super.key});

  @override
  State<ChatTab> createState() => ChatTabState();
}

class ChatTabState extends State<ChatTab> with Refena {
  final _inputController = TextEditingController();
  final _scrollController = ScrollController();
  late final FocusNode _inputFocusNode;
  bool _sending = false;
  int _lastRenderedMessageCount = 0;
  String? _lastRenderedRoomId;

  @override
  void initState() {
    super.initState();
    _inputFocusNode = FocusNode(
      onKeyEvent: (node, event) {
        if (checkPlatform([TargetPlatform.android, TargetPlatform.iOS])) {
          return KeyEventResult.ignored;
        }
        if (event is KeyDownEvent &&
            (event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.numpadEnter) &&
            !HardwareKeyboard.instance.isShiftPressed &&
            !HardwareKeyboard.instance.isControlPressed &&
            !HardwareKeyboard.instance.isAltPressed &&
            !HardwareKeyboard.instance.isMetaPressed) {
          unawaited(_submitCurrent());
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
    );
  }

  @override
  void dispose() {
    _inputController.dispose();
    _scrollController.dispose();
    _inputFocusNode.dispose();
    super.dispose();
  }

  Future<void> _submitCurrent() async {
    final rooms = _readCurrentRooms();
    final activeRoom = _resolveActiveRoom(rooms, ref.read(chatSelectionProvider));
    final targets = _buildTargetsForRoom(activeRoom, ref.read(nearbyDevicesProvider));
    final activeTarget = _resolveActiveTarget(targets, ref.read(chatSelectionProvider));
    await _sendText(activeRoom, activeTarget);
  }

  List<_ChatRoom> _buildRooms({
    required List<ChannelConfig> channels,
    required Map<String, ChannelConnectionStatus> statuses,
    required ChannelMessagesState msgState,
    required List<Device> lanDevices,
    required List<Device> publicDevices,
    required List<String> savedOrder,
  }) {
    final rooms = <_ChatRoom>[
      _ChatRoom(
        id: lanChatChannelId,
        name: '局域网',
        isLan: true,
        channelConfig: null,
        status: null,
        onlinePeerCount: lanDevices.length,
        unreadCount: msgState.chatUnreadCountForRoom(lanChatChannelId),
        latestMessage: msgState.latestChatMessageForRoom(lanChatChannelId),
      ),
    ];
    for (final ch in channels) {
      final status = statuses[ch.id] ?? const ChannelConnectionStatus(phase: ChannelConnectionPhase.disconnected);
      final peerCount = publicDevices.where((d) => d.channels.whereType<SignalingChannel>().any((s) => s.channelConfigId == ch.id)).length;
      rooms.add(
        _ChatRoom(
          id: ch.id,
          name: ch.name,
          isLan: false,
          channelConfig: ch,
          status: status,
          onlinePeerCount: peerCount,
          unreadCount: msgState.chatUnreadCountForRoom(ch.id),
          latestMessage: msgState.latestChatMessageForRoom(ch.id),
        ),
      );
    }
    return sortChatRooms<_ChatRoom>(
      rooms: rooms,
      idOf: (r) => r.id,
      isLanOf: (r) => r.isLan,
      isPersonalOf: (r) => r.isPersonal,
      savedOrder: savedOrder,
    );
  }

  List<_ChatRoom> _readCurrentRooms() {
    final nearbyState = ref.read(nearbyDevicesProvider);
    return _buildRooms(
      channels: ref.read(channelsProvider),
      statuses: ref.read(signalingProvider).statuses,
      msgState: ref.read(channelMessagesProvider),
      lanDevices: nearbyState.lanDevices,
      publicDevices: nearbyState.publicDevices,
      savedOrder: ref.read(chatRoomOrderProvider),
    );
  }

  _ChatRoom _resolveActiveRoom(List<_ChatRoom> rooms, ChatRoomSelection selection) {
    final byId = rooms.firstWhereOrNull((r) => r.id == selection.roomId);
    if (byId != null) {
      return byId;
    }
    return rooms.first;
  }

  Future<void> _showRoomReorderSheet(List<_ChatRoom> currentRooms) async {
    final isCompact = MediaQuery.sizeOf(context).width < 600;
    final notifier = ref.notifier(chatRoomOrderProvider);

    Widget buildSheetContent(BuildContext sheetContext) {
      return _ChatRoomReorderContent(
        initialRooms: currentRooms,
        onSaveOrder: (ids) => notifier.setOrder(ids),
        onResetOrder: () => notifier.resetOrder(),
        onClose: () => Navigator.of(sheetContext).pop(),
      );
    }

    if (isCompact) {
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (sheetContext) => SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.78,
            ),
            child: buildSheetContent(sheetContext),
          ),
        ),
      );
      return;
    }

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440, maxHeight: 580),
          child: buildSheetContent(dialogContext),
        ),
      ),
    );
  }

  List<_PeerTarget> _buildTargetsForRoom(_ChatRoom room, NearbyDevicesState nearbyState) {
    final targets = <_PeerTarget>[];
    if (room.isLan) {
      for (final device in nearbyState.lanDevices) {
        targets.add(
          _PeerTarget(
            key: 'lan:${device.fingerprint}',
            label: device.alias,
            device: device,
          ),
        );
      }
      return targets;
    }

    targets.add(
      _PeerTarget(
        key: 'all:${room.id}',
        label: '频道全体（含离线暂存）',
        device: null,
      ),
    );
    for (final device in nearbyState.publicDevices) {
      if (device.signalingId == null) continue;
      final inRoom = device.channels.whereType<SignalingChannel>().any((s) => s.channelConfigId == room.id);
      if (inRoom) {
        targets.add(
          _PeerTarget(
            key: 'peer:${room.id}:${device.signalingId}',
            label: device.alias,
            device: device,
          ),
        );
      }
    }
    return targets;
  }

  _PeerTarget? _resolveActiveTarget(List<_PeerTarget> targets, ChatRoomSelection selection) {
    if (targets.isEmpty) {
      return null;
    }
    return targets.firstWhereOrNull((t) => t.key == selection.peerKey) ?? targets.first;
  }

  void _scrollToBottom({bool animated = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final maxExtent = _scrollController.position.maxScrollExtent;
      if (animated) {
        unawaited(
          _scrollController.animateTo(
            maxExtent,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOut,
          ),
        );
      } else {
        _scrollController.jumpTo(maxExtent);
      }
    });
  }

  Future<void> _sendText(_ChatRoom room, _PeerTarget? target) async {
    final text = _inputController.text;
    if (text.trim().isEmpty || _sending) {
      return;
    }

    if (room.isLan) {
      if (target?.device == null) {
        context.showSnackBar('请先在局域网发现并选择目标设备');
        return;
      }
      setState(() => _sending = true);
      final error = await sendLanTextMessage(
        ref: ref,
        target: target!.device!,
        text: text,
        onBackgroundError: (msg) {
          if (mounted) {
            context.showSnackBar(msg);
          }
        },
      );
      if (!mounted) return;
      setState(() => _sending = false);
      if (error != null) {
        context.showSnackBar(error);
      } else {
        _inputController.clear();
        _scrollToBottom();
      }
      return;
    }

    setState(() => _sending = true);
    final error = await sendChannelTextMessage(
      ref: ref,
      channelConfigId: room.id,
      text: text,
      kind: ChannelMessageKind.text,
      targetSignalingId: target?.device?.signalingId,
      targetFingerprint: target?.device?.fingerprint,
      storeOffline: true,
    );
    if (!mounted) return;
    setState(() => _sending = false);
    if (error != null) {
      context.showSnackBar(error);
    } else {
      _inputController.clear();
      _scrollToBottom();
    }
  }

  /// Returns contextual copy for the desktop drag-and-drop overlay while on the chat tab.
  ({String title, String? subtitle}) getDropOverlayInfo() {
    final rooms = _readCurrentRooms();
    final activeRoom = _resolveActiveRoom(rooms, ref.read(chatSelectionProvider));
    final targets = _buildTargetsForRoom(activeRoom, ref.read(nearbyDevicesProvider));
    final activeTarget = _resolveActiveTarget(targets, ref.read(chatSelectionProvider));

    if (activeRoom.isLan) {
      if (activeTarget?.device != null) {
        return (
          title: '松开以直接发送给「${activeTarget!.device!.alias}」',
          subtitle: '局域网直连传输',
        );
      }
      return (
        title: '当前未发现局域网设备',
        subtitle: '请先扫描并选择目标设备',
      );
    }

    if (activeTarget?.device != null) {
      final peer = activeTarget!.device!;
      return (
        title: '松开以直接发送给「${peer.alias}」',
        subtitle: '频道：${activeRoom.name}',
      );
    }

    final onlinePeers = targets.where((t) => t.device != null).toList();
    if (onlinePeers.isEmpty) {
      return (
        title: '当前频道暂无在线设备',
        subtitle: '频道：${activeRoom.name}',
      );
    }
    if (onlinePeers.length == 1) {
      return (
        title: '松开以直接发送给「${onlinePeers.first.device!.alias}」',
        subtitle: '频道：${activeRoom.name}',
      );
    }
    return (
      title: '松开以选择「${activeRoom.name}」的在线设备并发送',
      subtitle: '当前有 ${onlinePeers.length} 台在线设备',
    );
  }

  /// Handles files or directories dropped onto the chat tab on desktop.
  Future<void> handleDroppedItems(List<XFile> items) async {
    if (items.isEmpty || !mounted) {
      return;
    }

    final rooms = _readCurrentRooms();
    final activeRoom = _resolveActiveRoom(rooms, ref.read(chatSelectionProvider));
    final targets = _buildTargetsForRoom(activeRoom, ref.read(nearbyDevicesProvider));
    final activeTarget = _resolveActiveTarget(targets, ref.read(chatSelectionProvider));

    final targetDevice = await _resolveFileTargetDevice(
      activeRoom,
      activeTarget,
      targets,
      droppedCount: items.length,
    );
    if (targetDevice == null || !mounted) {
      return;
    }

    List<CrossFile> files;
    try {
      files = await collectCrossFilesFromDroppedItems(items);
    } catch (e) {
      if (mounted) {
        context.showSnackBar('读取拖入文件失败：$e');
      }
      return;
    }

    if (!mounted) {
      return;
    }
    if (files.isEmpty) {
      context.showSnackBar('拖入的内容中没有可发送的文件');
      return;
    }

    await _sendFilesToTarget(activeRoom, targetDevice, files);
  }

  Future<Device?> _resolveFileTargetDevice(
    _ChatRoom room,
    _PeerTarget? selectedTarget,
    List<_PeerTarget> allTargets, {
    int? droppedCount,
  }) async {
    Device? targetDevice = selectedTarget?.device;

    if (room.isLan) {
      if (targetDevice == null) {
        context.showSnackBar('当前未发现局域网设备，请先扫描');
        return null;
      }
      return targetDevice;
    }

    if (targetDevice != null) {
      return targetDevice;
    }

    final peers = allTargets.where((t) => t.device != null).map((t) => t.device!).toList();
    if (peers.isEmpty) {
      context.showSnackBar('当前频道暂无在线设备可接收文件');
      return null;
    }
    if (peers.length == 1) {
      return peers.first;
    }

    final dialogTitle = droppedCount != null ? '选择接收文件的设备（共 $droppedCount 项）' : '选择接收文件的设备';
    return showDialog<Device>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: Text(dialogTitle),
        children: peers
            .map(
              (peer) => SimpleDialogOption(
                onPressed: () => Navigator.of(dialogContext).pop(peer),
                child: Row(
                  children: [
                    Icon(peer.ip != null ? Icons.wifi : Icons.public, size: 18),
                    const SizedBox(width: 10),
                    Expanded(child: Text(peer.alias)),
                    if (peer.ip != null)
                      const Text(
                        '同局域网直连',
                        style: TextStyle(fontSize: 12, color: Colors.green),
                      ),
                  ],
                ),
              ),
            )
            .toList(),
      ),
    );
  }

  Future<void> _sendFilesToTarget(_ChatRoom room, Device targetDevice, List<CrossFile> files) async {
    if (room.isLan) {
      await ref
          .notifier(sendProvider)
          .startSession(
            target: targetDevice,
            files: files,
            background: false,
          );
    } else if (targetDevice.ip != null && await isDeviceLanReachable(targetDevice)) {
      if (!mounted) return;
      await ref
          .notifier(sendProvider)
          .startSession(
            target: targetDevice,
            files: files,
            background: false,
          );
    } else if (targetDevice.signalingId != null) {
      if (!mounted) return;
      await sendFilesViaWebRTC(
        context: context,
        ref: ref,
        target: targetDevice,
        files: files,
      );
    } else if (targetDevice.ip != null) {
      if (!mounted) return;
      await ref
          .notifier(sendProvider)
          .startSession(
            target: targetDevice,
            files: files,
            background: false,
          );
    }
  }

  Future<void> _pickAndSendFiles(_ChatRoom room, _PeerTarget? selectedTarget, List<_PeerTarget> allTargets) async {
    final targetDevice = await _resolveFileTargetDevice(room, selectedTarget, allTargets);
    if (targetDevice == null || !mounted) {
      return;
    }

    final List<CrossFile> files = [];
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        final picked = await android_channel.pickFilesAndroid();
        if (picked != null) {
          for (final item in picked) {
            files.add(await CrossFileConverters.convertFileInfo(item));
          }
        }
      } else {
        final picked = await openFiles();
        for (final item in picked) {
          files.add(await CrossFileConverters.convertXFile(item));
        }
      }
    } on PlatformException catch (e) {
      if (e.code == 'CANCELED') return;
      if (mounted) {
        context.showSnackBar('选择文件失败：${e.message ?? e.code}');
      }
      return;
    } catch (e) {
      if (mounted) {
        context.showSnackBar('选择文件失败：$e');
      }
      return;
    }

    if (files.isEmpty || !mounted) {
      return;
    }

    await _sendFilesToTarget(room, targetDevice, files);
  }

  Future<void> _copyMessage(ChannelTextMessage msg) async {
    ref.read(clipboardSyncProvider).markLocalClipboardKnown(msg.text);
    await Clipboard.setData(ClipboardData(text: msg.text));
    if (mounted) {
      context.showSnackBar('已复制到剪贴板');
    }
  }

  Future<void> _openClipboardSettings() async {
    await showClipboardSyncSettingsSheet(context);
  }

  void _confirmClearRoom(_ChatRoom room) {
    unawaited(
      showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text('清空「${room.name}」记录'),
          content: const Text('仅清空当前会话的本地消息记录，不影响其他频道。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('清空'),
            ),
          ],
        ),
      ).then((ok) {
        if (ok == true && mounted) {
          ref.redux(channelMessagesProvider).dispatch(ClearRoomMessagesAction(room.id));
        }
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final channels = ref.watch(channelsProvider);
    final statuses = ref.watch(signalingProvider.select((s) => s.statuses));
    final msgState = ref.watch(channelMessagesProvider);
    final nearbyState = ref.watch(nearbyDevicesProvider);
    final selection = ref.watch(chatSelectionProvider);
    final savedOrder = ref.watch(chatRoomOrderProvider);
    final isChatTabActive = ref.watch(homePageControllerProvider.select((s) => s.currentTab == HomeTab.chat));

    final rooms = _buildRooms(
      channels: channels,
      statuses: statuses,
      msgState: msgState,
      lanDevices: nearbyState.lanDevices,
      publicDevices: nearbyState.publicDevices,
      savedOrder: savedOrder,
    );
    final activeRoom = _resolveActiveRoom(rooms, selection);
    final targets = _buildTargetsForRoom(activeRoom, nearbyState);
    final activeTarget = _resolveActiveTarget(targets, selection);
    final messages = msgState.chatMessagesForRoom(activeRoom.id);

    if (isChatTabActive && activeRoom.unreadCount > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          ref.redux(channelMessagesProvider).dispatch(MarkRoomMessagesReadAction(activeRoom.id));
        }
      });
    }

    if (_lastRenderedRoomId != activeRoom.id) {
      _lastRenderedRoomId = activeRoom.id;
      _lastRenderedMessageCount = messages.length;
      _scrollToBottom(animated: false);
    } else if (messages.length > _lastRenderedMessageCount) {
      _lastRenderedMessageCount = messages.length;
      _scrollToBottom(animated: true);
    } else {
      _lastRenderedMessageCount = messages.length;
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final isWide = constraints.maxWidth >= 720;
        final chatPane = _buildChatPane(
          context: context,
          room: activeRoom,
          targets: targets,
          activeTarget: activeTarget,
          messages: messages,
        );

        if (isWide) {
          return Row(
            children: [
              SizedBox(
                width: 250,
                child: _buildRoomListPane(context, rooms, activeRoom.id),
              ),
              const VerticalDivider(width: 1),
              Expanded(child: chatPane),
            ],
          );
        }

        return Column(
          children: [
            _buildCompactRoomBar(context, rooms, activeRoom.id),
            const Divider(height: 1),
            Expanded(child: chatPane),
          ],
        );
      },
    );
  }

  Widget _buildRoomListPane(BuildContext context, List<_ChatRoom> rooms, String activeRoomId) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return ColoredBox(
      color: theme.cardColorWithElevation.withValues(alpha: 0.45),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 18, 8, 12),
            child: Row(
              children: [
                Expanded(
                  child: Text('聊天频道', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                ),
                IconButton(
                  tooltip: '调整频道顺序',
                  icon: const Icon(Icons.swap_vert_rounded, size: 20),
                  onPressed: () => unawaited(_showRoomReorderSheet(rooms)),
                ),
                IconButton(
                  tooltip: '管理频道',
                  icon: const Icon(Icons.settings_outlined, size: 20),
                  onPressed: () => ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.channels)),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: colorScheme.outlineVariant.withValues(alpha: 0.5)),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 8),
              itemCount: rooms.length,
              itemBuilder: (context, index) {
                final room = rooms[index];
                final selected = room.id == activeRoomId;
                final (icon, dotColor) = _roomVisuals(room, colorScheme);
                final preview = room.latestMessage?.text.replaceAll('\n', ' ') ?? (room.isLan ? '兼容原版 LocalSend 文本传输' : '暂无消息');
                return Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: ListTile(
                    selected: selected,
                    selectedTileColor: colorScheme.primaryContainer.withValues(alpha: 0.5),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    leading: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        CircleAvatar(
                          radius: 18,
                          backgroundColor: selected ? colorScheme.primary.withValues(alpha: 0.16) : colorScheme.surfaceContainerHighest,
                          child: Icon(icon, size: 18, color: dotColor),
                        ),
                        Positioned(
                          right: -1,
                          bottom: -1,
                          child: Container(
                            width: 9,
                            height: 9,
                            decoration: BoxDecoration(
                              color: dotColor,
                              shape: BoxShape.circle,
                              border: Border.all(color: theme.scaffoldBackgroundColor, width: 1.5),
                            ),
                          ),
                        ),
                      ],
                    ),
                    title: Row(
                      children: [
                        Expanded(
                          child: Text(
                            room.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontWeight: selected ? FontWeight.w600 : FontWeight.w500),
                          ),
                        ),
                        if (room.unreadCount > 0) Badge.count(count: room.unreadCount),
                      ],
                    ),
                    subtitle: Text(
                      preview,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: colorScheme.onSurfaceVariant),
                    ),
                    onTap: () => ref.notifier(chatSelectionProvider).selectRoom(room.id),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCompactRoomBar(BuildContext context, List<_ChatRoom> rooms, String activeRoomId) {
    final colorScheme = Theme.of(context).colorScheme;
    return SizedBox(
      height: 54,
      child: Row(
        children: [
          Expanded(
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
              itemCount: rooms.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (context, index) {
                final room = rooms[index];
                final selected = room.id == activeRoomId;
                final (icon, dotColor) = _roomVisuals(room, colorScheme);
                return ChoiceChip(
                  showCheckmark: false,
                  selected: selected,
                  avatar: Badge.count(
                    count: room.unreadCount,
                    isLabelVisible: room.unreadCount > 0,
                    child: Icon(icon, size: 16, color: dotColor),
                  ),
                  label: Text(room.name),
                  onSelected: (_) => ref.notifier(chatSelectionProvider).selectRoom(room.id),
                );
              },
            ),
          ),
          const VerticalDivider(width: 1, indent: 12, endIndent: 12),
          IconButton(
            tooltip: '调整频道顺序',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.swap_vert_rounded, size: 20),
            onPressed: () => unawaited(_showRoomReorderSheet(rooms)),
          ),
          const SizedBox(width: 4),
        ],
      ),
    );
  }

  (IconData, Color) _roomVisuals(_ChatRoom room, ColorScheme colorScheme) {
    if (room.isLan) {
      return (Icons.wifi, room.onlinePeerCount > 0 ? Colors.blue : colorScheme.onSurfaceVariant);
    }
    final icon = room.isPersonal ? Icons.shield_outlined : Icons.group_outlined;
    final color = switch (room.status?.phase) {
      ChannelConnectionPhase.connected => Colors.green,
      ChannelConnectionPhase.connecting => Colors.orange,
      ChannelConnectionPhase.authFailed || ChannelConnectionPhase.error => Colors.redAccent,
      _ => colorScheme.onSurfaceVariant,
    };
    return (icon, color);
  }

  Widget _buildChatPane({
    required BuildContext context,
    required _ChatRoom room,
    required List<_PeerTarget> targets,
    required _PeerTarget? activeTarget,
    required List<ChannelTextMessage> messages,
  }) {
    final (bannerLabel, bannerColor, bannerIcon) = room.isLan
        ? ('局域网直连 · 兼容原版 LocalSend', Colors.blue, Icons.wifi)
        : room.isPersonal
        ? ('私人频道 · 端到端加密', Colors.teal, Icons.shield_outlined)
        : ('共享频道 · 绝不同步剪贴板', Colors.orange.shade800, Icons.group_outlined);

    // Room Header
    final showClipboardPill = room.isLan || room.isPersonal;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      room.name,
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (showClipboardPill) ...[
                    const SizedBox(width: 8),
                    Consumer(
                      builder: (context, ref) {
                        final autoPolling = ref.watch(channelMessagesProvider.select((s) => s.autoClipboardSyncEnabled));
                        final syncOnResume = ref.watch(syncClipboardOnResumeProvider);
                        final active = autoPolling || syncOnResume;
                        return Tooltip(
                          message: '配置私人频道剪贴板自动同步、定时监听或手动推送',
                          child: InkWell(
                            borderRadius: BorderRadius.circular(999),
                            onTap: _openClipboardSettings,
                            child: RmsendStatusPill(
                              label: active ? '剪贴板同步 · 已开' : '剪贴板同步',
                              color: active ? Colors.teal : Theme.of(context).colorScheme.onSurfaceVariant,
                              icon: Icons.content_paste_go_outlined,
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                  if (messages.isNotEmpty)
                    IconButton(
                      tooltip: '清空当前会话记录',
                      icon: const Icon(Icons.delete_sweep_outlined),
                      onPressed: () => _confirmClearRoom(room),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  RmsendStatusPill(
                    label: bannerLabel,
                    color: bannerColor,
                    icon: bannerIcon,
                  ),
                ],
              ),
              if (!room.isLan && !room.isConnected)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    room.status?.phase == ChannelConnectionPhase.connecting ? '正在重新连接...' : (room.status?.errorMessage ?? '当前频道未连接，消息将暂无法发送'),
                    style: TextStyle(
                      fontSize: 12,
                      color: room.status?.phase == ChannelConnectionPhase.connecting
                          ? Theme.of(context).colorScheme.onSurfaceVariant
                          : Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
            ],
          ),
        ),
        // Target Peer Selector Strip
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
          child: targets.isEmpty
              ? Row(
                  children: [
                    Icon(Icons.info_outline, size: 16, color: Theme.of(context).colorScheme.onSurfaceVariant),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text('未发现局域网设备', style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
                    ),
                    TextButton.icon(
                      onPressed: () => unawaited(context.global.dispatchAsync(StartSmartScan())),
                      icon: const Icon(Icons.sync, size: 16),
                      label: const Text('扫描'),
                    ),
                  ],
                )
              : SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      Text('发给：', style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
                      const SizedBox(width: 4),
                      ...targets.map((target) {
                        final selected = target.key == activeTarget?.key;
                        return Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ChoiceChip(
                            showCheckmark: false,
                            visualDensity: VisualDensity.compact,
                            label: Text(target.label, style: const TextStyle(fontSize: 12)),
                            selected: selected,
                            onSelected: (_) {
                              ref.notifier(chatSelectionProvider).selectRoom(room.id, peerKey: target.key);
                            },
                          ),
                        );
                      }),
                    ],
                  ),
                ),
        ),
        const Divider(height: 1),
        // Message List
        Expanded(
          child: messages.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          room.isLan ? Icons.wifi : Icons.chat_bubble_outline,
                          size: 46,
                          color: Theme.of(context).colorScheme.onSurfaceVariant.withValues(alpha: 0.6),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          room.isLan ? '在下方直接发字或传文件给局域网设备' : '在「${room.name}」开始发送消息',
                          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          room.isLan
                              ? '发送纯文本走 LocalSend v2 协议，兼容原版接收端；\n若对方未开启快速保存，对方会弹出确认框。'
                                    '${checkPlatform([TargetPlatform.android, TargetPlatform.iOS]) ? '' : '\n也可直接将文件拖入聊天窗口发送。'}'
                              : room.isPersonal
                              ? '纯文本端到端加密转发，秒到免确认并支持短时离线暂存；\n点击右上角「剪贴板同步」可配置切回自动同步、定时监听或手动推送，\n剪贴板同步静默生效，不会在聊天框重复显示。'
                                    '${checkPlatform([TargetPlatform.android, TargetPlatform.iOS]) ? '' : '\n也可直接将文件拖入聊天窗口发送。'}'
                              : '纯文本端到端加密转发，秒到免确认并支持短时离线暂存；\n也可点击左下角回形针${checkPlatform([TargetPlatform.android, TargetPlatform.iOS]) ? '' : '或直接将文件拖入聊天窗口'}发送文件。',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant, height: 1.5),
                        ),
                      ],
                    ),
                  ),
                )
              : ListView.builder(
                  controller: _scrollController,
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  itemCount: messages.length,
                  itemBuilder: (context, index) => _MessageBubble(
                    message: messages[index],
                    onCopy: () => _copyMessage(messages[index]),
                  ),
                ),
        ),
        const Divider(height: 1),
        // Sticky Composer
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                IconButton(
                  tooltip: '选择文件发送',
                  onPressed: () => unawaited(_pickAndSendFiles(room, activeTarget, targets)),
                  icon: const Icon(Icons.attach_file),
                ),
                Expanded(
                  child: TextField(
                    controller: _inputController,
                    focusNode: _inputFocusNode,
                    minLines: 1,
                    maxLines: 4,
                    textInputAction: checkPlatform([TargetPlatform.android, TargetPlatform.iOS]) ? TextInputAction.newline : TextInputAction.none,
                    decoration: InputDecoration(
                      hintText: room.isLan
                          ? (activeTarget != null ? '发送给 ${activeTarget.label}...' : '等待发现局域网设备...')
                          : '发消息到「${room.name}」${checkPlatform([TargetPlatform.android, TargetPlatform.iOS]) ? '' : '（Enter 发送，Shift+Enter 换行）'}',
                      filled: true,
                      fillColor: Theme.of(context).colorScheme.secondaryContainer.withValues(alpha: 0.7),
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(20),
                        borderSide: BorderSide.none,
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(20),
                        borderSide: BorderSide.none,
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(20),
                        borderSide: BorderSide(color: Theme.of(context).colorScheme.primary.withValues(alpha: 0.6)),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filled(
                  tooltip: '发送',
                  onPressed: _sending ? null : () => unawaited(_sendText(room, activeTarget)),
                  icon: _sending
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.send),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _MessageBubble extends StatelessWidget {
  final ChannelTextMessage message;
  final VoidCallback onCopy;

  const _MessageBubble({
    required this.message,
    required this.onCopy,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isOutgoing = message.outgoing;
    final timeText = SystemDateTimeFormatter.dateTime(context, message.createdAt.toLocal());
    final bubbleColor = isOutgoing
        ? theme.colorScheme.primaryContainer
        : (theme.colorScheme.secondaryContainerIfDark ?? theme.colorScheme.surfaceContainerLow);
    final urls = extractMessageUrls(message.text);

    return Align(
      alignment: isOutgoing ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Container(
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          decoration: BoxDecoration(
            color: bubbleColor,
            border: isOutgoing ? null : Border.all(color: theme.colorScheme.outlineVariant.withValues(alpha: 0.45)),
            borderRadius: BorderRadius.only(
              topLeft: const Radius.circular(14),
              topRight: const Radius.circular(14),
              bottomLeft: Radius.circular(isOutgoing ? 14 : 4),
              bottomRight: Radius.circular(isOutgoing ? 4 : 14),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 2,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    isOutgoing ? '我' : message.senderAlias,
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                  if (message.isClipboard)
                    const Text(
                      '剪贴板',
                      style: TextStyle(fontSize: 11, color: Colors.teal, fontWeight: FontWeight.w600),
                    ),
                  if (message.offlineReplayed)
                    const Text(
                      '离线',
                      style: TextStyle(fontSize: 11, color: Colors.orange, fontWeight: FontWeight.w600),
                    ),
                  Text(
                    timeText,
                    style: TextStyle(fontSize: 11, color: theme.colorScheme.onSurfaceVariant),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              if (urls.isEmpty)
                SelectableText(message.text)
              else
                SelectableText.rich(
                  TextSpan(
                    style: DefaultTextStyle.of(context).style,
                    children: _buildHighlightedSpans(message.text, theme.colorScheme.primary),
                  ),
                ),
              const SizedBox(height: 4),
              Row(
                children: [
                  Expanded(
                    child: urls.isEmpty
                        ? const SizedBox.shrink()
                        : Wrap(
                            spacing: 6,
                            runSpacing: 4,
                            children: urls.take(3).map((url) {
                              final host = Uri.tryParse(url)?.host ?? url;
                              return InkWell(
                                borderRadius: BorderRadius.circular(999),
                                onTap: () async {
                                  final ok = await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
                                  if (!ok && context.mounted) {
                                    context.showSnackBar('无法打开链接：$url');
                                  }
                                },
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                  decoration: BoxDecoration(
                                    color: theme.colorScheme.primary.withValues(alpha: 0.12),
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(Icons.open_in_new_rounded, size: 12, color: theme.colorScheme.primary),
                                      const SizedBox(width: 4),
                                      Flexible(
                                        child: Text(
                                          host,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(fontSize: 11.5, color: theme.colorScheme.primary, fontWeight: FontWeight.w500),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            }).toList(),
                          ),
                  ),
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: onCopy,
                    icon: const Icon(Icons.copy, size: 14),
                    label: const Text('复制', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ChatRoomReorderContent extends StatefulWidget {
  final List<_ChatRoom> initialRooms;
  final Future<void> Function(List<String> ids) onSaveOrder;
  final Future<void> Function() onResetOrder;
  final VoidCallback onClose;

  const _ChatRoomReorderContent({
    required this.initialRooms,
    required this.onSaveOrder,
    required this.onResetOrder,
    required this.onClose,
  });

  @override
  State<_ChatRoomReorderContent> createState() => _ChatRoomReorderContentState();
}

class _ChatRoomReorderContentState extends State<_ChatRoomReorderContent> {
  late List<_ChatRoom> _rooms;

  @override
  void initState() {
    super.initState();
    _rooms = [...widget.initialRooms];
  }

  void _commitOrder() {
    unawaited(widget.onSaveOrder(_rooms.map((r) => r.id).toList()));
  }

  void _moveItem(int oldIndex, int newIndex) {
    if (oldIndex == newIndex || newIndex < 0 || newIndex >= _rooms.length) {
      return;
    }
    setState(() {
      final item = _rooms.removeAt(oldIndex);
      _rooms.insert(newIndex, item);
    });
    _commitOrder();
  }

  void _resetToDefault() {
    setState(() {
      _rooms = sortChatRooms<_ChatRoom>(
        rooms: _rooms,
        idOf: (r) => r.id,
        isLanOf: (r) => r.isLan,
        isPersonalOf: (r) => r.isPersonal,
        savedOrder: const [],
      );
    });
    unawaited(widget.onResetOrder());
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 8, 6),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '调整聊天频道顺序',
                  style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              TextButton(
                onPressed: _resetToDefault,
                child: const Text('恢复默认'),
              ),
              IconButton(
                tooltip: '完成',
                icon: const Icon(Icons.close),
                onPressed: widget.onClose,
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
          child: Text(
            '拖动右侧手柄或点击上下箭头调整顺序，默认局域网与私人频道排在最前。',
            style: TextStyle(fontSize: 12.5, color: colorScheme.onSurfaceVariant, height: 1.4),
          ),
        ),
        Divider(height: 1, color: colorScheme.outlineVariant.withValues(alpha: 0.5)),
        Flexible(
          child: ReorderableListView.builder(
            shrinkWrap: true,
            buildDefaultDragHandles: false,
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
            itemCount: _rooms.length,
            onReorder: (oldIndex, newIndex) {
              if (newIndex > oldIndex) {
                newIndex -= 1;
              }
              _moveItem(oldIndex, newIndex);
            },
            itemBuilder: (context, index) {
              final room = _rooms[index];
              final (icon, badgeColor, badgeText) = room.isLan
                  ? (Icons.wifi, Colors.blue, '局域网')
                  : room.isPersonal
                  ? (Icons.shield_outlined, Colors.teal, '私人')
                  : (Icons.group_outlined, Colors.orange, '共享');
              return Padding(
                key: ValueKey(room.id),
                padding: const EdgeInsets.only(bottom: 6),
                child: RmsendSectionCard(
                  padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
                  child: Row(
                    children: [
                      Icon(icon, size: 19, color: badgeColor),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              room.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500),
                            ),
                            const SizedBox(height: 2),
                            RmsendStatusPill(label: badgeText, color: badgeColor),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: '上移',
                        visualDensity: VisualDensity.compact,
                        onPressed: index == 0 ? null : () => _moveItem(index, index - 1),
                        icon: const Icon(Icons.arrow_upward_rounded, size: 18),
                      ),
                      IconButton(
                        tooltip: '下移',
                        visualDensity: VisualDensity.compact,
                        onPressed: index == _rooms.length - 1 ? null : () => _moveItem(index, index + 1),
                        icon: const Icon(Icons.arrow_downward_rounded, size: 18),
                      ),
                      ReorderableDragStartListener(
                        index: index,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                          child: Icon(Icons.drag_handle_rounded, size: 22, color: colorScheme.onSurfaceVariant),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
