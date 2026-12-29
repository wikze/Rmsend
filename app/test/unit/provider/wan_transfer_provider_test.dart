import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/state/wan_transfer_state.dart';
import 'package:localsend_app/provider/network/wan_transfer_provider.dart';

WanTransferFileState _file(String id, {String? name, int size = 1000}) {
  return WanTransferFileState(id: id, name: name ?? '$id.bin', size: size);
}

void main() {
  group('WanTransferState text helpers', () {
    test('statusText and titles cover send phases', () {
      const base = WanTransferState(
        sessionId: 's',
        direction: WanTransferDirection.send,
        peerAlias: '测试电脑',
        channelName: '我的频道',
        phase: WanTransferPhase.preparing,
        files: [],
        totalBytes: 0,
        transferredBytes: 0,
      );
      expect(base.title, '正在发送文件');
      expect(base.statusText, '正在准备文件…');
      expect(base.isIndeterminate, isTrue);
      expect(base.copyWith(phase: WanTransferPhase.waitingAccept).statusText, '正在等待对方确认接收…');
      expect(base.copyWith(phase: WanTransferPhase.connecting).statusText, '正在建立 P2P 连接…');
      expect(base.copyWith(phase: WanTransferPhase.verifying).statusText, '正在确认对方接收完成…');
      expect(base.copyWith(phase: WanTransferPhase.verifying).progress, 1.0);
      expect(base.copyWith(phase: WanTransferPhase.completed).statusText, '发送完成');
      expect(base.copyWith(phase: WanTransferPhase.failed, errorText: '网络中断').statusText, '发送失败：网络中断');
      expect(base.copyWith(phase: WanTransferPhase.cancelled).statusText, '已取消发送');
    });

    test('receiver texts use receive wording', () {
      const base = WanTransferState(
        sessionId: 's',
        direction: WanTransferDirection.receive,
        peerAlias: '手机',
        channelName: '我的频道',
        phase: WanTransferPhase.completed,
        files: [],
        totalBytes: 0,
        transferredBytes: 0,
      );
      expect(base.title, '文件接收完成');
      expect(base.statusText, '文件接收完成');
      expect(base.copyWith(phase: WanTransferPhase.failed, errorText: '磁盘已满').statusText, '文件接收失败：磁盘已满');
      expect(base.copyWith(phase: WanTransferPhase.cancelled, errorText: '对方已取消发送').statusText, '对方已取消发送');
      expect(base.copyWith(phase: WanTransferPhase.cancelled).statusText, '已取消接收');
    });

    test('formatWanEta renders m:ss and h:mm:ss', () {
      expect(formatWanEta(0), '0:00');
      expect(formatWanEta(2), '0:02');
      expect(formatWanEta(65), '1:05');
      expect(formatWanEta(3725), '1:02:05');
    });
  });

  group('WanTransferSession', () {
    WanTransferSession makeSession() {
      final service = WanTransferService();
      return service.createSession(
        sessionId: 'sid',
        direction: WanTransferDirection.send,
        peerAlias: 'peer',
        channelName: 'chan',
        files: [
          _file('a', name: 'a.bin', size: 1000),
          _file('b', name: 'b.bin', size: 2000),
        ],
      );
    }

    test('reports progress, completes previous files and finishes', () async {
      final session = makeSession();
      expect(session.value.totalBytes, 3000);
      session.setPhase(WanTransferPhase.transferring);
      session.reportProgress(400, currentFileId: 'a', currentFileTransferredBytes: 400, force: true);
      var state = session.value;
      expect(state.files[0].phase, WanFilePhase.transferring);
      expect(state.files[0].transferredBytes, 400);
      expect(state.files[1].phase, WanFilePhase.queued);
      expect(state.progress, closeTo(400 / 3000, 0.0001));
      expect(state.statusText, '正在发送：a.bin');

      session.reportProgress(1200, currentFileId: 'b', currentFileTransferredBytes: 200, force: true);
      state = session.value;
      expect(state.files[0].phase, WanFilePhase.completed);
      expect(state.files[0].transferredBytes, 1000);
      expect(state.files[1].phase, WanFilePhase.transferring);
      expect(state.files[1].transferredBytes, 200);
      expect(state.currentFile?.name, 'b.bin');

      session.complete();
      state = session.value;
      expect(state.phase, WanTransferPhase.completed);
      expect(state.progress, 1.0);
      expect(state.files.every((f) => f.phase == WanFilePhase.completed), isTrue);
      expect(state.transferredBytes, 3000);
      expect(state.canCancel, isFalse);
      expect(state.endedAtMs, isNotNull);
      session.markFlowDone();
      session.dispose();
    });

    test('restrictToFiles drops unselected files from totals', () {
      final session = makeSession();
      session.restrictToFiles({'b'});
      expect(session.value.files[0].phase, WanFilePhase.skipped);
      expect(session.value.files[1].phase, WanFilePhase.queued);
      expect(session.value.totalBytes, 2000);
      session.markFlowDone();
      session.dispose();
    });

    test('throttles progress notifications to 150 ms but emits phase changes immediately', () async {
      final session = makeSession();
      session.setPhase(WanTransferPhase.transferring);
      var notifications = 0;
      void listener() => notifications++;
      session.addListener(listener);
      session.reportProgress(100, currentFileId: 'a', currentFileTransferredBytes: 100, force: true);
      expect(notifications, 1);
      session.reportProgress(200, currentFileId: 'a', currentFileTransferredBytes: 200);
      expect(notifications, 1, reason: 'second update within 150 ms must be throttled');
      expect(session.value.transferredBytes, 100);
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(notifications, 2);
      expect(session.value.transferredBytes, 200);
      session.setRoute('P2P 直连');
      expect(session.value.routeLabel, 'P2P 直连');
      expect(notifications, 3, reason: 'phase/route changes are not throttled');
      session.removeListener(listener);
      session.markFlowDone();
      session.dispose();
    });

    test('computes speed and ETA over the sliding window', () async {
      final session = makeSession();
      session.setPhase(WanTransferPhase.transferring);
      session.reportProgress(100, currentFileId: 'a', currentFileTransferredBytes: 100, force: true);
      await Future<void>.delayed(const Duration(milliseconds: 360));
      session.reportProgress(1100, currentFileId: 'b', currentFileTransferredBytes: 100, force: true);
      final state = session.value;
      expect(state.speedBytesPerSec, isNotNull);
      expect(state.speedBytesPerSec!, greaterThan(0));
      expect(state.etaSeconds, isNotNull);
      expect(state.statsText, contains('/s'));
      expect(state.statsText, contains('剩余 '));
      session.markFlowDone();
      session.dispose();
    });

    test('fail marks the active file failed and ignores later updates', () {
      final session = makeSession();
      session.setPhase(WanTransferPhase.transferring);
      session.reportProgress(100, currentFileId: 'a', currentFileTransferredBytes: 100, force: true);
      session.fail('无法读取文件「a.bin」：文件不存在或没有读取权限');
      expect(session.value.phase, WanTransferPhase.failed);
      expect(session.value.files[0].phase, WanFilePhase.failed);
      expect(session.value.files[0].errorText, contains('无法读取文件'));
      expect(session.value.statusText, '发送失败：无法读取文件「a.bin」：文件不存在或没有读取权限');
      session.complete();
      expect(session.value.phase, WanTransferPhase.failed);
      session.markFlowDone();
      session.dispose();
    });

    test('cancel completes cancelFuture, runs onCancel once and freezes state', () async {
      final session = makeSession();
      var callbacks = 0;
      session.onCancel = () => callbacks++;
      var completed = false;
      final cancelDone = session.cancelFuture.then((_) => completed = true);
      session.cancel();
      await cancelDone;
      expect(completed, isTrue);
      expect(callbacks, 1);
      expect(session.isCancelled, isTrue);
      expect(session.value.phase, WanTransferPhase.cancelled);
      expect(session.value.statusText, '已取消发送');
      session.cancel();
      session.fail('ignored');
      expect(callbacks, 1);
      expect(session.value.phase, WanTransferPhase.cancelled);
      session.markFlowDone();
      session.dispose();
    });

    test('markCancelled with a peer reason is shown verbatim', () async {
      final service = WanTransferService();
      final session = service.createSession(
        sessionId: 'recv-sid',
        direction: WanTransferDirection.receive,
        peerAlias: '手机',
        channelName: 'chan',
        files: [_file('a')],
      );
      session.markCancelled(reason: '对方已取消发送');
      expect(session.value.phase, WanTransferPhase.cancelled);
      expect(session.value.statusText, '对方已取消发送');
      expect(session.value.resultSnackText, '对方已取消发送');
      session.markFlowDone();
      service.dismiss('recv-sid');
    });
  });

  group('WanTransferService', () {
    test('pill hides the visible session and prefers the newest active one', () {
      final service = WanTransferService();
      final first = service.createSession(
        sessionId: 'first',
        direction: WanTransferDirection.receive,
        peerAlias: 'a',
        channelName: 'c',
        files: [_file('1')],
      );
      final second = service.createSession(
        sessionId: 'second',
        direction: WanTransferDirection.send,
        peerAlias: 'b',
        channelName: 'c',
        files: [_file('2')],
      );
      expect(service.pillSession?.id, isNotNull);
      service.setVisibleSession(first.id);
      expect(service.pillSession?.id, second.id);
      service.setVisibleSession(second.id);
      expect(service.pillSession?.id, first.id, reason: 'the other active session still gets a pill');
      service.clearVisibleSession(second.id);
      expect(service.pillSession?.id, second.id);

      first.complete();
      expect(service.pillSession?.id, second.id);
      first.markFlowDone();
      service.dismiss(first.id);
      expect(service.byId(first.id), isNull);
      second.complete();
      expect(service.pillSession, isNull);
      second.markFlowDone();
      service.dismiss(second.id);
    });
  });
}
