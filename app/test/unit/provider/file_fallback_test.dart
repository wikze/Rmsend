import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/persistence/channel_config.dart';
import 'package:localsend_app/provider/network/webrtc/file_fallback_service.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/rust/api/webrtc.dart';
import 'package:refena_flutter/refena_flutter.dart';

class _FakeSignalingConnection extends Fake implements LsSignalingConnection {}

void main() {
  test('maxSignalingFileFallbackBytes is strictly 2 MB', () {
    expect(maxSignalingFileFallbackBytes, 2 * 1024 * 1024);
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
        connection: _FakeSignalingConnection(),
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
