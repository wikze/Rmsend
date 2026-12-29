import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:localsend_app/model/state/wan_transfer_state.dart';
import 'package:localsend_app/widget/wan_transfer_pill.dart';
import 'package:logging/logging.dart';
import 'package:refena_flutter/refena_flutter.dart' hide ChangeNotifier;
import 'package:uuid/uuid.dart';

final _logger = Logger('WanTransfer');
const _uuid = Uuid();

final wanTransferProvider = Provider<WanTransferService>((ref) => WanTransferService());

/// A single WAN transfer session (send or receive) shared by the progress
/// page, the floating pill and the result snackbars.
///
/// State changes are written through this object only. Progress updates are
/// throttled to at most one UI notification per 150 ms; phase changes and
/// terminal states are delivered immediately.
class WanTransferSession extends ValueNotifier<WanTransferState> {
  static const int _minProgressIntervalMs = 150;
  static const int _speedWindowMs = 3000;

  final Completer<void> _cancelCompleter = Completer<void>();
  final List<({int ms, int bytes})> _samples = [];
  Timer? _progressTimer;
  WanTransferState? _pendingState;
  int _lastProgressEmitMs = 0;
  final List<VoidCallback> _trackedListeners = [];
  bool _flowDone = false;
  bool _dismissed = false;
  bool _disposed = false;

  /// Invoked once when [cancel] is called (abort sockets, dispose controllers).
  VoidCallback? onCancel;

  WanTransferSession({required WanTransferState initialState}) : super(initialState);

  String get id => value.sessionId;

  bool get isCancelled => _cancelCompleter.isCompleted;

  bool get isTerminal => value.isTerminal;

  /// Completes when [cancel] is called; lets pending awaits abort promptly.
  Future<void> get cancelFuture => _cancelCompleter.future;

  int _nowMs() => DateTime.now().millisecondsSinceEpoch;

  @override
  void addListener(VoidCallback listener) {
    if (_disposed) {
      return;
    }
    _trackedListeners.add(listener);
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    _trackedListeners.remove(listener);
    if (!_disposed) {
      super.removeListener(listener);
    }
    _maybeDispose();
  }

  void _emit(WanTransferState next, {bool throttle = false}) {
    if (_disposed) {
      return;
    }
    if (!throttle) {
      _progressTimer?.cancel();
      _progressTimer = null;
      _pendingState = null;
      _lastProgressEmitMs = _nowMs();
      value = next;
      return;
    }
    final now = _nowMs();
    final elapsed = now - _lastProgressEmitMs;
    if (elapsed >= _minProgressIntervalMs) {
      _progressTimer?.cancel();
      _progressTimer = null;
      _pendingState = null;
      _lastProgressEmitMs = now;
      value = next;
      return;
    }
    _pendingState = next;
    _progressTimer ??= Timer(Duration(milliseconds: _minProgressIntervalMs - elapsed), () {
      _progressTimer = null;
      final pending = _pendingState;
      _pendingState = null;
      if (_disposed || pending == null) {
        return;
      }
      _lastProgressEmitMs = _nowMs();
      value = pending;
    });
  }

  void setRoute(String? routeLabel) {
    if (isTerminal) {
      return;
    }
    if (value.routeLabel == routeLabel) {
      return;
    }
    _emit(value.copyWith(routeLabel: routeLabel, clearRouteLabel: routeLabel == null));
  }

  void setPhase(WanTransferPhase phase) {
    if (isTerminal) {
      return;
    }
    if (value.phase == phase) {
      return;
    }
    _emit(value.copyWith(phase: phase));
  }

  /// Drops files the peer did not select and recalculates the progress total.
  void restrictToFiles(Set<String> selectedIds) {
    if (isTerminal) {
      return;
    }
    var total = 0;
    final files = <WanTransferFileState>[];
    for (final file in value.files) {
      if (selectedIds.contains(file.id)) {
        total += file.size;
        files.add(file.copyWith(transferredBytes: 0, phase: WanFilePhase.queued));
      } else {
        files.add(file.copyWith(transferredBytes: 0, phase: WanFilePhase.skipped));
      }
    }
    _samples.clear();
    _emit(
      value.copyWith(
        files: List.unmodifiable(files),
        totalBytes: total,
        transferredBytes: 0,
        clearSpeed: true,
        clearEta: true,
      ),
    );
  }

  /// Reports overall transfer progress.
  ///
  /// [currentFileId] marks the file currently being transferred; earlier files
  /// are marked completed automatically. [currentFileTransferredBytes] can be
  /// supplied when the caller tracks per-file bytes exactly, otherwise the
  /// value is derived from the cumulative byte count.
  void reportProgress(
    int transferredBytes, {
    String? currentFileId,
    int? currentFileTransferredBytes,
    bool force = false,
  }) {
    if (isTerminal) {
      return;
    }
    final current = value;
    final files = List<WanTransferFileState>.from(current.files);
    if (currentFileId != null) {
      final index = files.indexWhere((f) => f.id == currentFileId);
      if (index >= 0) {
        var base = 0;
        for (var i = 0; i < index; i++) {
          final earlier = files[i];
          if (earlier.phase == WanFilePhase.skipped) {
            continue;
          }
          base += earlier.size;
          if (earlier.phase != WanFilePhase.completed || earlier.transferredBytes != earlier.size) {
            files[i] = earlier.copyWith(phase: WanFilePhase.completed, transferredBytes: earlier.size);
          }
        }
        final file = files[index];
        final rawInFile = currentFileTransferredBytes ?? (transferredBytes - base);
        final inFile = rawInFile.clamp(0, file.size < 0 ? 0 : file.size);
        files[index] = file.copyWith(phase: WanFilePhase.transferring, transferredBytes: inFile);
      }
    }

    final now = _nowMs();
    _samples.add((ms: now, bytes: transferredBytes));
    while (_samples.length > 2 && now - _samples.first.ms > _speedWindowMs) {
      _samples.removeAt(0);
    }
    int? speed;
    int? eta;
    if (_samples.length >= 2) {
      final first = _samples.first;
      final dt = now - first.ms;
      final delta = transferredBytes - first.bytes;
      if (dt >= 300 && delta > 0) {
        speed = delta * 1000 ~/ dt;
        final remaining = current.totalBytes - transferredBytes;
        eta = remaining <= 0 ? 0 : remaining ~/ speed;
      }
    }

    _emit(
      current.copyWith(
        files: List.unmodifiable(files),
        transferredBytes: transferredBytes < 0 ? 0 : transferredBytes,
        speedBytesPerSec: speed,
        clearSpeed: speed == null,
        etaSeconds: eta,
        clearEta: eta == null,
      ),
      throttle: !force,
    );
  }

  /// Records where a received file was saved (for opening it from the list).
  void markFileSaved(String fileId, {required String savedPath, String? savedName}) {
    if (_disposed || isTerminal) {
      return;
    }
    final files = <WanTransferFileState>[
      for (final file in value.files)
        if (file.id == fileId) file.copyWith(savedPath: savedPath, name: savedName) else file,
    ];
    _emit(value.copyWith(files: List.unmodifiable(files)));
  }

  void complete() {
    if (isTerminal) {
      return;
    }
    final current = value;
    final files = <WanTransferFileState>[
      for (final file in current.files)
        if (file.phase == WanFilePhase.skipped) file else file.copyWith(phase: WanFilePhase.completed, transferredBytes: file.size),
    ];
    _emit(
      current.copyWith(
        phase: WanTransferPhase.completed,
        files: List.unmodifiable(files),
        transferredBytes: current.totalBytes,
        clearEta: true,
        clearError: true,
        canCancel: false,
        endedAtMs: _nowMs(),
      ),
    );
  }

  void fail(String reason) {
    if (isTerminal) {
      return;
    }
    final current = value;
    final files = <WanTransferFileState>[
      for (final file in current.files)
        if (file.phase == WanFilePhase.transferring) file.copyWith(phase: WanFilePhase.failed, errorText: reason) else file,
    ];
    _emit(
      current.copyWith(
        phase: WanTransferPhase.failed,
        files: List.unmodifiable(files),
        errorText: reason,
        clearSpeed: true,
        clearEta: true,
        canCancel: false,
        endedAtMs: _nowMs(),
      ),
    );
  }

  void markCancelled({String? reason}) {
    if (isTerminal) {
      return;
    }
    final current = value;
    final files = <WanTransferFileState>[
      for (final file in current.files)
        if (file.phase == WanFilePhase.transferring) file.copyWith(phase: WanFilePhase.skipped) else file,
    ];
    _emit(
      current.copyWith(
        phase: WanTransferPhase.cancelled,
        files: List.unmodifiable(files),
        errorText: reason,
        clearError: reason == null,
        clearSpeed: true,
        clearEta: true,
        canCancel: false,
        endedAtMs: _nowMs(),
      ),
    );
  }

  /// Requests cancellation: wakes pending awaits, marks the state cancelled and
  /// runs the owner-provided [onCancel] hook.
  void cancel() {
    if (isTerminal || isCancelled) {
      return;
    }
    _cancelCompleter.complete();
    markCancelled();
    final callback = onCancel;
    onCancel = null;
    if (callback != null) {
      try {
        callback();
      } catch (e) {
        _logger.warning('WAN cancel callback failed', e);
      }
    }
  }

  /// Called by the flow that owns this session once it fully unwound.
  void markFlowDone() {
    _flowDone = true;
    _maybeDispose();
  }

  /// Called when the UI is done with the session (page closed).
  void dismiss() {
    _dismissed = true;
    _maybeDispose();
  }

  void _maybeDispose() {
    if (!_disposed && _dismissed && _flowDone && _trackedListeners.isEmpty) {
      dispose();
    }
  }

  @override
  void dispose() {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _progressTimer?.cancel();
    _progressTimer = null;
    _pendingState = null;
    _trackedListeners.clear();
    super.dispose();
  }
}

/// Keeps all active/recent WAN sessions and drives the global pill + result
/// notifications.
class WanTransferService extends ChangeNotifier {
  final Map<String, WanTransferSession> _sessions = {};
  final Map<String, VoidCallback> _listeners = {};
  final Set<String> _reportedTerminal = {};
  String? _visibleSessionId;
  String? _lastPillSessionId;
  bool _pillNotifyScheduled = false;
  bool _disposed = false;

  String? get visibleSessionId => _visibleSessionId;

  WanTransferSession? byId(String id) => _sessions[id];

  /// The session the floating pill should present, if any.
  WanTransferSession? get pillSession {
    WanTransferSession? candidate;
    for (final session in _sessions.values) {
      final state = session.value;
      if (!state.isActive) {
        continue;
      }
      if (state.sessionId == _visibleSessionId) {
        continue;
      }
      if (candidate == null || (state.startedAtMs ?? 0) >= (candidate.value.startedAtMs ?? 0)) {
        candidate = session;
      }
    }
    return candidate;
  }

  WanTransferSession createSession({
    required WanTransferDirection direction,
    required String peerAlias,
    required String channelName,
    required List<WanTransferFileState> files,
    String? sessionId,
    String? routeLabel,
    WanTransferPhase phase = WanTransferPhase.preparing,
  }) {
    _pruneTerminal();
    final id = sessionId ?? _uuid.v4();
    final existing = _sessions.remove(id);
    if (existing != null) {
      _detach(existing);
      existing.dismiss();
    }
    _reportedTerminal.remove(id);
    final immutableFiles = List<WanTransferFileState>.unmodifiable(files);
    final totalBytes = immutableFiles.fold<int>(0, (sum, f) => sum + f.size);
    final session = WanTransferSession(
      initialState: WanTransferState(
        sessionId: id,
        direction: direction,
        peerAlias: peerAlias,
        channelName: channelName,
        routeLabel: routeLabel,
        phase: phase,
        files: immutableFiles,
        totalBytes: totalBytes,
        transferredBytes: 0,
        canCancel: true,
        startedAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    void listener() => _handleSessionChanged(session);
    _listeners[id] = listener;
    session.addListener(listener);
    _sessions[id] = session;
    _syncPill();
    return session;
  }

  void _handleSessionChanged(WanTransferSession session) {
    final state = session.value;
    if (state.isTerminal && _reportedTerminal.add(state.sessionId)) {
      if (_visibleSessionId != state.sessionId) {
        showWanResultSnackBar(state, onView: () => openWanProgressPage(state.sessionId));
      }
    }
    _syncPill();
  }

  void _syncPill() {
    final next = pillSession?.id;
    if (next != _lastPillSessionId) {
      _lastPillSessionId = next;
      // Page.dispose() calls clearVisibleSession() while the widget tree is
      // locked by the framework's finalizeTree(). Notifying listeners
      // synchronously there would make the pill host call setState while
      // locked, so coalesce pill notifications into a microtask that runs
      // right after the frame finishes.
      if (!_pillNotifyScheduled) {
        _pillNotifyScheduled = true;
        scheduleMicrotask(() {
          _pillNotifyScheduled = false;
          if (!_disposed) {
            notifyListeners();
          }
        });
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  /// Marks [id] as the session currently displayed at the top of the page
  /// stack; keeps the floating pill hidden for it.
  void setVisibleSession(String id) {
    if (_visibleSessionId == id) {
      return;
    }
    _visibleSessionId = id;
    _syncPill();
  }

  void clearVisibleSession(String id) {
    if (_visibleSessionId != id) {
      return;
    }
    _visibleSessionId = null;
    _syncPill();
  }

  /// Removes a finished session from the registry. The session disposes itself
  /// as soon as its flow is done and no listener is attached anymore.
  void dismiss(String id) {
    final session = _sessions.remove(id);
    if (session == null) {
      return;
    }
    _detach(session);
    session.dismiss();
    _syncPill();
  }

  void _detach(WanTransferSession session) {
    final listener = _listeners.remove(session.id);
    if (listener != null) {
      session.removeListener(listener);
    }
  }

  void _pruneTerminal() {
    const maxAgeMs = 5 * 60 * 1000;
    final now = DateTime.now().millisecondsSinceEpoch;
    final stale = <String>[];
    for (final entry in _sessions.entries) {
      final state = entry.value.value;
      final endedAt = state.endedAtMs;
      if (state.isTerminal && endedAt != null && now - endedAt > maxAgeMs) {
        stale.add(entry.key);
      }
    }
    for (final id in stale) {
      final session = _sessions.remove(id);
      if (session != null) {
        _detach(session);
        session.dismiss();
      }
      _reportedTerminal.remove(id);
    }
  }
}
