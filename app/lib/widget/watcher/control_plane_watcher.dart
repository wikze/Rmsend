import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:localsend_app/pages/control_plane/server_control_pages.dart';
import 'package:localsend_app/provider/control_plane/control_plane_service.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';

/// Global lifecycle watcher for control-plane owner push, reconnect sync and
/// cross-screen device approval popups.
class ControlPlaneWatcher extends StatefulWidget {
  final Widget child;

  const ControlPlaneWatcher({super.key, required this.child});

  @override
  State<ControlPlaneWatcher> createState() => _ControlPlaneWatcherState();
}

class _ControlPlaneWatcherState extends State<ControlPlaneWatcher> with Refena {
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  bool _busyDialog = false;
  final List<Map<String, dynamic>> _queuedPrompts = [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final svc = ref.notifier(controlPlaneProvider);
      svc.onApprovalPromptRequested = _enqueueApprovalPrompt;
      svc.startAllKnownPushes();
      _connectivitySub = Connectivity().onConnectivityChanged.listen((results) {
        if (results.isEmpty || results.every((r) => r == ConnectivityResult.none)) return;
        unawaited(svc.onAppResumed());
      });
    });
  }

  @override
  void dispose() {
    unawaited(_connectivitySub?.cancel());
    super.dispose();
  }

  void _enqueueApprovalPrompt(Map<String, dynamic> request, String profileId) {
    // ignore: unawaited_futures
    _queuedPrompts.add({'profileId': profileId, 'request': request});
    unawaited(_drainPrompts());
  }

  Future<void> _drainPrompts() async {
    if (_busyDialog || !mounted || _queuedPrompts.isEmpty) return;
    final ctx = Routerino.context;
    if (!ctx.mounted) {
      // Navigator may not be built yet; retry shortly.
      Future<void>.delayed(const Duration(seconds: 2), () => unawaited(_drainPrompts()));
      return;
    }
    final item = _queuedPrompts.removeAt(0);
    _busyDialog = true;
    try {
      final profileId = item['profileId'] as String;
      final request = item['request'] as Map<String, dynamic>;
      await ApproveDeviceDialog.show(
        ctx,
        request: request,
        onApprove: (r, code) => ref.notifier(controlPlaneProvider).approvePendingRequest(profileId, request: r, code: code),
        onReject: (r) => ref.notifier(controlPlaneProvider).rejectPendingRequest(profileId, r['requestId'] as String),
      );
    } finally {
      _busyDialog = false;
      if (_queuedPrompts.isNotEmpty) {
        Future<void>.delayed(const Duration(milliseconds: 300), () => unawaited(_drainPrompts()));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return widget.child;
  }
}
