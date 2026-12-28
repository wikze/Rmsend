import 'dart:io';

import 'package:localsend_app/provider/network/webrtc/webrtc_sender.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:test/test.dart';

void main() {
  Device makeDevice({required String? ip, required int port}) {
    return Device(
      signalingId: 'sig-1',
      ip: ip,
      version: '2.3',
      port: port,
      https: true,
      fingerprint: 'FP-TEST',
      alias: 'Peer',
      deviceModel: 'Android',
      deviceType: DeviceType.mobile,
      download: false,
      channels: const [],
    );
  }

  group('isDeviceLanReachable', () {
    test('returns false when ip is null or port is invalid', () async {
      expect(await isDeviceLanReachable(makeDevice(ip: null, port: 53317)), isFalse);
      expect(await isDeviceLanReachable(makeDevice(ip: '127.0.0.1', port: 0)), isFalse);
    });

    test('returns true for a reachable local TCP port and false after closing', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = server.port;
      try {
        expect(await isDeviceLanReachable(makeDevice(ip: '127.0.0.1', port: port)), isTrue);
      } finally {
        await server.close();
      }
      expect(
        await isDeviceLanReachable(
          makeDevice(ip: '127.0.0.1', port: port),
          timeout: const Duration(milliseconds: 300),
        ),
        isFalse,
      );
    });
  });
}
