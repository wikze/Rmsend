import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/provider/network/webrtc/direct_relay_service.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('buildDirectRelayUri handles /rmsend prefix and legacy root path', () {
    expect(
      buildDirectRelayUri('ws://203.0.113.42:3000/rmsend/v1/ws', 'tid-1_0').toString(),
      'http://203.0.113.42:3000/rmsend/v1/relay/tid-1_0',
    );
    expect(
      buildDirectRelayUri('wss://rmsend.example.com/v1/ws', 'abc_1').toString(),
      'https://rmsend.example.com/v1/relay/abc_1',
    );
    expect(
      buildDirectRelayUri('ws://203.0.113.42:3000/rmsend/v1/ws/', 'x_2').toString(),
      'http://203.0.113.42:3000/rmsend/v1/relay/x_2',
    );
    expect(buildDirectRelayUri('http://invalid', 'x_0'), isNull);
  });

  test('wanDirectRelayMaxMb defaults to 32 and persists updates', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final persistence = PersistenceService.forTesting(prefs);
    expect(persistence.getWanDirectRelayMaxMb(), 32);
    await persistence.setWanDirectRelayMaxMb(25);
    expect(persistence.getWanDirectRelayMaxMb(), 25);
    await persistence.setWanDirectRelayMaxMb(-3);
    expect(persistence.getWanDirectRelayMaxMb(), 0);
  });

  group('relay wire framing helpers', () {
    test('buildRelayFrame prefixes a big-endian 4-byte length in one buffer', () {
      final cipher = Uint8List.fromList([0xDE, 0xAD, 0xBE, 0xEF]);
      final frame = buildRelayFrame(cipher);
      expect(frame, [0, 0, 0, 4, 0xDE, 0xAD, 0xBE, 0xEF]);
      expect(frame.buffer.lengthInBytes, 8);
    });

    test('relayEncodedLength counts headers, tags and EOF frame exactly', () {
      const chunk = 256 * 1024;
      expect(relayEncodedLength(0), 4); // EOF frame only
      expect(relayEncodedLength(1), 1 + 20 + 4);
      expect(relayEncodedLength(chunk - 1), (chunk - 1) + 20 + 4);
      expect(relayEncodedLength(chunk), chunk + 20 + 4);
      expect(relayEncodedLength(chunk + 1), (chunk + 1) + 2 * 20 + 4);
      expect(relayEncodedLength(4 * chunk), 4 * chunk + 4 * 20 + 4);
      // 45 MiB stays inside the server's 50 MiB encrypted relay limit.
      expect(relayEncodedLength(45 * 1024 * 1024), lessThan(50 * 1024 * 1024));
    });

    test('resolveExactRelayPlaintextLength trusts bytes length over reported size', () async {
      final file = CrossFile(
        name: 'mem.bin',
        fileType: FileType.other,
        size: 999,
        thumbnail: null,
        asset: null,
        path: null,
        bytes: List<int>.filled(17, 1),
        lastModified: null,
        lastAccessed: null,
      );
      expect(await resolveExactRelayPlaintextLength(file), 17);
    });

    test('resolveExactRelayPlaintextLength stats regular files and rejects content URIs', () async {
      final dir = await Directory.systemTemp.createTemp('rmsend_relay_size_');
      try {
        final f = File('${dir.path}/real.bin');
        await f.writeAsBytes(List<int>.filled(23, 7));
        final regular = CrossFile(
          name: 'real.bin',
          fileType: FileType.other,
          size: 5, // deliberately wrong: stat result must win
          thumbnail: null,
          asset: null,
          path: f.path,
          bytes: null,
          lastModified: null,
          lastAccessed: null,
        );
        expect(await resolveExactRelayPlaintextLength(regular), 23);

        final content = CrossFile(
          name: 'provider.bin',
          fileType: FileType.other,
          size: 5,
          thumbnail: null,
          asset: null,
          path: 'content://media/external/file/1',
          bytes: null,
          lastModified: null,
          lastAccessed: null,
        );
        expect(await resolveExactRelayPlaintextLength(content), isNull);

        final missing = CrossFile(
          name: 'missing.bin',
          fileType: FileType.other,
          size: 5,
          thumbnail: null,
          asset: null,
          path: '${dir.path}/missing.bin',
          bytes: null,
          lastModified: null,
          lastAccessed: null,
        );
        expect(await resolveExactRelayPlaintextLength(missing), isNull);
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  group('RelayFrameStreamReader', () {
    test('reassembles headers and frames across arbitrary network chunk boundaries', () async {
      final frame1 = buildRelayFrame(Uint8List.fromList(List<int>.generate(300, (i) => i & 0xff)));
      final frame2 = buildRelayFrame(Uint8List.fromList(List<int>.generate(70000, (i) => (i * 7) & 0xff)));
      final wire = <int>[...frame1, ...frame2, 0, 0, 0, 0];
      final chunks = <List<int>>[];
      var pos = 0;
      var step = 1;
      while (pos < wire.length) {
        final len = step.clamp(0, wire.length - pos);
        chunks.add(wire.sublist(pos, pos + len));
        pos += len;
        step = (step * 3 + 1) % 5000 + 1;
      }
      final reader = RelayFrameStreamReader(Stream<List<int>>.fromIterable(chunks));

      Future<List<int>> readFrame() async {
        final header = (await reader.readExact(4))!;
        final len = ByteData.sublistView(header).getUint32(0, Endian.big);
        if (len == 0) {
          return const [];
        }
        return List<int>.from((await reader.readExact(len))!);
      }

      expect(await readFrame(), List<int>.generate(300, (i) => i & 0xff));
      expect(reader.bufferedBytes, greaterThanOrEqualTo(0));
      expect(await readFrame(), List<int>.generate(70000, (i) => (i * 7) & 0xff));
      expect(await readFrame(), isEmpty);
      expect(await reader.readExact(4), isNull);
      expect(reader.bufferedBytes, 0);
    });

    test('reads a full 256 KiB ciphertext frame delivered as 64 KiB chunks exactly once', () async {
      const cipherLen = 256 * 1024 + 16;
      final payload = List<int>.generate(cipherLen, (i) => (i * 31 + 5) & 0xff);
      final frame = Uint8List(4 + cipherLen);
      ByteData.sublistView(frame).setUint32(0, cipherLen, Endian.big);
      frame.setRange(4, frame.length, payload);
      final chunks = <Uint8List>[
        for (var off = 0; off < frame.length; off += 65536)
          Uint8List.sublistView(frame, off, off + 65536 > frame.length ? frame.length : off + 65536),
      ];
      final reader = RelayFrameStreamReader(Stream<List<int>>.fromIterable(chunks));
      final header = await reader.readExact(4);
      expect(ByteData.sublistView(header!).getUint32(0, Endian.big), cipherLen);
      final cipher = await reader.readExact(cipherLen);
      expect(cipher!.length, cipherLen);
      expect(cipher, payload);
    });

    test('returns null and drops partial bytes when the stream ends mid-frame', () async {
      final reader = RelayFrameStreamReader(
        Stream<List<int>>.fromIterable([
          [0, 0, 0, 10, 1, 2, 3],
          [4, 5, 6],
        ]),
      );
      final header = await reader.readExact(4);
      expect(ByteData.sublistView(header!).getUint32(0, Endian.big), 10);
      expect(reader.bufferedBytes, 3);
      expect(await reader.readExact(10), isNull);
      expect(reader.bufferedBytes, 0);
      expect(await reader.readExact(1), isNull);
    });

    test('readExact(0) returns an empty list without consuming data; negative counts throw', () async {
      final reader = RelayFrameStreamReader(
        Stream<List<int>>.fromIterable([
          [1, 2, 3, 4],
        ]),
      );
      expect(await reader.readExact(0), isEmpty);
      expect(reader.bufferedBytes, 0);
      expect(reader.readExact(-1), throwsArgumentError);
      expect(await reader.readExact(4), [1, 2, 3, 4]);
    });

    test('cancel() cancels the upstream subscription and releases buffered bytes', () async {
      final controller = StreamController<List<int>>();
      var cancelled = 0;
      controller.onCancel = () => cancelled++;
      final reader = RelayFrameStreamReader(controller.stream);
      controller.add([0, 0, 0, 8, 1, 2, 3, 4, 5, 6, 7, 8]);
      final header = await reader.readExact(4);
      expect(ByteData.sublistView(header!).getUint32(0, Endian.big), 8);
      expect(reader.bufferedBytes, 8);
      await reader.cancel();
      expect(cancelled, 1);
      expect(reader.bufferedBytes, 0);
      expect(await reader.readExact(8), isNull);
      await reader.cancel(); // idempotent
      await controller.close();
    });
  });
}
