import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as dart_crypto;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/model/persistence/receive_history_entry.dart';
import 'package:localsend_app/provider/network/webrtc/file_fallback_service.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/receive_history_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/rust/api/model.dart' as rust;
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:mockito/mockito.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';
import 'package:uuid/uuid.dart';

import '../../mocks.mocks.dart';

class _RecordingSignalingConnection extends Fake implements LsSignalingConnection {
  final List<WsClientRelayTextMessage> sentMessages = [];

  @override
  Future<void> sendRelayText({required WsClientRelayTextMessage message}) async {
    sentMessages.add(message);
  }
}

void main() {
  test('maxSignalingFileFallbackBytes is strictly 2 MB and stays within 100 chunks', () {
    expect(maxSignalingFileFallbackBytes, 2 * 1024 * 1024);
    final chunksFor2Mb = (maxSignalingFileFallbackBytes + fallbackChunkSizeBytes - 1) ~/ fallbackChunkSizeBytes;
    expect(chunksFor2Mb, lessThanOrEqualTo(maxFallbackChunkCount));
    expect(maxFallbackChunkCount, 100);
  });

  test('maxWsFastPathFileBytes is 512 KiB and stays within 22 chunks', () {
    expect(maxWsFastPathFileBytes, 512 * 1024);
    final chunksFor512Kb = (maxWsFastPathFileBytes + fallbackChunkSizeBytes - 1) ~/ fallbackChunkSizeBytes;
    expect(chunksFor512Kb, lessThanOrEqualTo(22));
  });

  test('sendFilesViaSignalingFallback rejects payloads larger than 2 MB', () async {
    final container = RefenaContainer();
    final service = container.read(fileFallbackProvider);
    final oversized = CrossFile(
      name: 'big.bin',
      fileType: FileType.other,
      size: maxSignalingFileFallbackBytes + 1,
      thumbnail: null,
      asset: null,
      path: null,
      bytes: Uint8List(maxSignalingFileFallbackBytes + 1),
      lastModified: null,
      lastAccessed: null,
    );

    await expectLater(
      service.sendFilesViaSignalingFallback(
        connection: _RecordingSignalingConnection(),
        channelConfig: const ChannelConfig(
          id: 'ch-1',
          name: 'Public',
          serverUrl: 'wss://broker.emqx.io:8084/mqtt',
          channelId: 'room-1',
          password: 'pw',
          transport: 'mqtt',
        ),
        e2eKey: List<int>.filled(32, 1),
        targetSignalingId: '00000000-0000-0000-0000-000000000001',
        files: [oversized],
        onProgress: (_, _, _) {},
        isCancelled: () => false,
      ),
      throwsA(isA<ArgumentError>()),
    );
  });

  testWidgets('handleIncomingFrame reassembles chunks, saves file, and sends ack', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: Routerino.navigatorKey,
        home: const Scaffold(),
      ),
    );

    final tempDir = Directory.systemTemp.createTempSync('rmsend_fallback_test_');
    addTearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    final persistence = MockPersistenceService();
    when(persistence.getDestination()).thenReturn(tempDir.path);
    when(persistence.isSaveToGallery()).thenReturn(false);
    when(persistence.isSaveToHistory()).thenReturn(true);
    when(persistence.getReceiveHistory()).thenReturn(const <ReceiveHistoryEntry>[]);
    when(persistence.setReceiveHistory(any)).thenAnswer((_) async {});

    final container = RefenaContainer(
      overrides: [
        persistenceProvider.overrideWithValue(persistence),
        settingsProvider.overrideWithNotifier((ref) => SettingsService(persistence)),
        receiveHistoryProvider.overrideWithNotifier((ref) => ReceiveHistoryService(persistence)),
      ],
    );

    final service = container.read(fileFallbackProvider);
    final connection = _RecordingSignalingConnection();
    const config = ChannelConfig(
      id: 'ch-ws',
      name: 'WS Test',
      serverUrl: 'wss://example.com/v1/ws',
      channelId: 'room-ws',
      password: '',
      transport: 'ws',
    );

    final payloadBytes = Uint8List.fromList(List<int>.generate(fallbackChunkSizeBytes + 123, (i) => i % 251));
    final shaHex = dart_crypto.sha256.convert(payloadBytes).toString();
    const tid = 'transfer-test-1';

    WsServerRelayTextMessage makeFrame(Map<String, dynamic> body) {
      return WsServerRelayTextMessage(
        messageId: UuidValue.fromString('22222222-2222-2222-2222-222222222222'),
        sender: ClientInfo(
          id: UuidValue.fromString('11111111-1111-1111-1111-111111111111'),
          alias: 'Sender',
          version: '2.3',
          deviceModel: 'PC',
          deviceType: rust.DeviceType.desktop,
          token: 'SENDER_FP',
        ),
        kind: ChannelMessageKind.fileFallback,
        encrypted: false,
        nonce: '',
        payload: jsonEncode(body),
        createdAt: BigInt.from(1700000000000),
        offline: false,
      );
    }

    await tester.runAsync(() async {
      await service.handleIncomingFrame(
        config: config,
        connection: connection,
        e2eKey: null,
        relayed: makeFrame({
          't': 'meta',
          'tid': tid,
          'name': 'hello.bin',
          'size': payloadBytes.length,
          'sha256': shaHex,
          'chunks': 2,
        }),
      );

      await service.handleIncomingFrame(
        config: config,
        connection: connection,
        e2eKey: null,
        relayed: makeFrame({
          't': 'chunk',
          'tid': tid,
          'idx': 0,
          'data': base64Encode(Uint8List.sublistView(payloadBytes, 0, fallbackChunkSizeBytes)),
        }),
      );
      expect(connection.sentMessages, isEmpty);

      await service.handleIncomingFrame(
        config: config,
        connection: connection,
        e2eKey: null,
        relayed: makeFrame({
          't': 'chunk',
          'tid': tid,
          'idx': 1,
          'data': base64Encode(Uint8List.sublistView(payloadBytes, fallbackChunkSizeBytes)),
        }),
      );
    });

    final savedFile = File('${tempDir.path}${Platform.pathSeparator}hello.bin');
    expect(savedFile.existsSync(), isTrue);
    expect(savedFile.readAsBytesSync(), payloadBytes);

    expect(connection.sentMessages.length, 1);
    final ackBody = jsonDecode(connection.sentMessages.single.payload) as Map<String, dynamic>;
    expect(ackBody['t'], 'ack');
    expect(ackBody['tid'], tid);
    expect(ackBody['ok'], isTrue);
  });

  test('ChannelConfig preserves mqtt transport in share URI round-trip', () {
    const config = ChannelConfig(
      id: 'ch-mqtt',
      name: 'Zero Server',
      serverUrl: 'wss://broker.emqx.io:8084/mqtt',
      channelId: 'zroom-1',
      password: 'strong-password',
      transport: 'mqtt',
    );
    final uri = config.toShareUri(includePersonalFlag: false, includeTurn: false);
    final parsed = ChannelConfig.tryParseShareUri(uri)!;
    expect(parsed.transport, 'mqtt');
    expect(parsed.serverUrl, 'wss://broker.emqx.io:8084/mqtt');
    expect(parsed.serverProfileId, isNull);
  });
}
