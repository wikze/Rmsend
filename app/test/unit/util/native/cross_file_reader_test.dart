import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/util/native/cross_file_reader.dart';
import 'package:localsend_isolates/model/file_type.dart';

CrossFile _file({
  String name = 'sample.bin',
  String? path,
  List<int>? bytes,
  int? size,
}) {
  return CrossFile(
    name: name,
    fileType: FileType.other,
    size: size ?? (bytes?.length ?? 0),
    thumbnail: null,
    asset: null,
    path: path,
    bytes: bytes,
    lastModified: null,
    lastAccessed: null,
  );
}

Uint8List _pattern(int length) => Uint8List.fromList(List<int>.generate(length, (i) => (i * 31 + 7) & 0xff));

Future<Uint8List> _readAllChunks(CrossFileChunkReader reader, int maxBytes) async {
  final builder = BytesBuilder(copy: false);
  while (true) {
    final chunk = await reader.nextChunk(maxBytes);
    if (chunk == null) {
      break;
    }
    builder.add(chunk);
  }
  return builder.takeBytes();
}

void main() {
  const chunk = 256 * 1024;

  group('CrossFileByteSource.open (bytes fast path)', () {
    test('slices in-memory bytes by bufferSize', () async {
      final bytes = Uint8List.fromList(List<int>.generate(10, (i) => i));
      final chunks = await CrossFileByteSource.open(_file(bytes: bytes), bufferSize: 4).toList();
      expect(chunks.map((c) => c.length).toList(), [4, 4, 2]);
      expect(chunks.expand((c) => c).toList(), bytes);
    });

    test('empty in-memory bytes emit nothing', () async {
      final chunks = await CrossFileByteSource.open(_file(bytes: Uint8List(0))).toList();
      expect(chunks, isEmpty);
    });
  });

  group('CrossFileChunkReader', () {
    test('splits 1 MiB + odd tail into exact 256 KiB chunks', () async {
      final source = _pattern(4 * chunk + 12345);
      final reader = CrossFileChunkReader.open(_file(bytes: source), bufferSize: 64 * 1024);
      final sizes = <int>[];
      final builder = BytesBuilder(copy: false);
      while (true) {
        final next = await reader.nextChunk(chunk);
        if (next == null) {
          break;
        }
        sizes.add(next.length);
        builder.add(next);
      }
      await reader.cancel();
      expect(sizes, [chunk, chunk, chunk, chunk, 12345]);
      expect(builder.takeBytes(), source);
      expect(await reader.nextChunk(chunk), isNull);
    });

    test('reassembles a stream that yields one byte at a time into 256 KiB chunks', () async {
      final source = _pattern(chunk + 5);
      var position = 0;
      Stream<Uint8List> singleByteStream() async* {
        while (position < source.length) {
          yield Uint8List.fromList([source[position]]);
          position++;
        }
      }

      final reader = CrossFileChunkReader.open(_file(name: 'one-byte.bin'), streamOverride: singleByteStream);
      final first = await reader.nextChunk(chunk);
      expect(first, isNotNull);
      expect(first!.length, chunk);
      final second = await reader.nextChunk(chunk);
      expect(second, isNotNull);
      expect(second!.length, 5);
      expect(await reader.nextChunk(chunk), isNull);
      await reader.cancel();

      final builder = BytesBuilder(copy: false)
        ..add(first)
        ..add(second);
      expect(builder.takeBytes(), source);
    });

    test('reads chunked files from disk and reaches EOF', () async {
      final dir = Directory.systemTemp.createTempSync('rmsend_reader_test_');
      addTearDown(() {
        if (dir.existsSync()) {
          dir.deleteSync(recursive: true);
        }
      });
      final source = _pattern(2 * chunk + 77);
      final file = File('${dir.path}${Platform.pathSeparator}disk.bin')..writeAsBytesSync(source);
      final crossFile = _file(name: 'disk.bin', path: file.path, size: source.length);
      final reader = CrossFileChunkReader.open(crossFile, bufferSize: 32 * 1024);
      final out = await _readAllChunks(reader, chunk);
      await reader.cancel();
      expect(out, source);
    });

    test('empty file reaches EOF immediately', () async {
      final dir = Directory.systemTemp.createTempSync('rmsend_reader_empty_');
      addTearDown(() {
        if (dir.existsSync()) {
          dir.deleteSync(recursive: true);
        }
      });
      final file = File('${dir.path}${Platform.pathSeparator}empty.bin')..writeAsBytesSync(const []);
      final reader = CrossFileChunkReader.open(_file(name: 'empty.bin', path: file.path, size: 0));
      expect(await reader.nextChunk(chunk), isNull);
      await reader.cancel();

      final bytesReader = CrossFileChunkReader.open(_file(name: 'empty-bytes.bin', bytes: Uint8List(0)));
      expect(await bytesReader.nextChunk(chunk), isNull);
      await bytesReader.cancel();
    });

    test('wraps mid-stream PlatformException as CrossFileReadException without leaking the URI', () async {
      Stream<Uint8List> failingStream() async* {
        yield Uint8List.fromList([1, 2, 3]);
        throw PlatformException(
          code: 'SecurityException',
          message: 'Permission Denial: opening provider content://com.example.secret/doc/1',
        );
      }

      final reader = CrossFileChunkReader.open(_file(name: 'Screenshot_0001.jpg'), streamOverride: failingStream);
      await expectLater(
        reader.nextChunk(1024),
        throwsA(
          isA<CrossFileReadException>()
              .having((e) => e.fileName, 'fileName', 'Screenshot_0001.jpg')
              .having((e) => e.toString(), 'message', contains('无法读取文件「Screenshot_0001.jpg」'))
              .having((e) => e.toString(), 'reason', contains('文件不存在或没有读取权限'))
              .having((e) => e.toString(), 'no uri leak', isNot(contains('content://')))
              .having((e) => e.cause, 'cause', isA<PlatformException>()),
        ),
      );
      await reader.cancel();
    });

    test('wraps FileSystemException as CrossFileReadException', () async {
      Stream<Uint8List> failingStream() async* {
        yield Uint8List.fromList([1]);
        throw const FileSystemException('No such file or directory', '/tmp/missing.bin');
      }

      final reader = CrossFileChunkReader.open(_file(name: 'missing.bin'), streamOverride: failingStream);
      await expectLater(
        reader.nextChunk(16),
        throwsA(isA<CrossFileReadException>().having((e) => e.toString(), 'message', contains('文件不存在或没有读取权限'))),
      );
      await reader.cancel();
    });

    test('missing regular file reports a readable error', () async {
      final dir = Directory.systemTemp.createTempSync('rmsend_reader_missing_');
      addTearDown(() {
        if (dir.existsSync()) {
          dir.deleteSync(recursive: true);
        }
      });
      final missing = '${dir.path}${Platform.pathSeparator}does_not_exist.bin';
      final reader = CrossFileChunkReader.open(_file(name: 'does_not_exist.bin', path: missing));
      await expectLater(
        reader.nextChunk(64),
        throwsA(isA<CrossFileReadException>().having((e) => e.toString(), 'message', '无法读取文件「does_not_exist.bin」：文件不存在或没有读取权限')),
      );
      await reader.cancel();
    });

    test('cancel() triggers the underlying stream onCancel', () async {
      var cancelled = false;
      final controller = StreamController<Uint8List>(
        onCancel: () {
          cancelled = true;
        },
      );
      addTearDown(() async {
        if (!controller.isClosed) {
          await controller.close();
        }
      });
      final reader = CrossFileChunkReader.open(_file(name: 'live.bin'), streamOverride: () => controller.stream);
      controller.add(Uint8List.fromList(List<int>.filled(16, 1)));
      final first = await reader.nextChunk(16);
      expect(first!.length, 16);
      expect(cancelled, isFalse);
      await reader.cancel();
      expect(cancelled, isTrue);
      expect(await reader.nextChunk(16), isNull);
    });

    test('cancel() during a pending read returns null and cancels', () async {
      var cancelled = false;
      final controller = StreamController<Uint8List>(
        onCancel: () {
          cancelled = true;
        },
      );
      addTearDown(() async {
        if (!controller.isClosed) {
          await controller.close();
        }
      });
      final reader = CrossFileChunkReader.open(_file(name: 'pending.bin'), streamOverride: () => controller.stream);
      final pending = reader.nextChunk(16);
      await Future<void>.delayed(Duration.zero);
      await reader.cancel();
      final result = await pending.timeout(const Duration(seconds: 2));
      expect(result, isNull);
      expect(cancelled, isTrue);
    });
  });

  group('CrossFileByteSource.readAllCapped', () {
    test('accepts exactly the cap and rejects one byte more (bytes and file)', () async {
      final exact = _pattern(128);
      final bytesFile = _file(bytes: exact, size: exact.length);
      final result = await CrossFileByteSource.readAllCapped(bytesFile, maxBytes: 128);
      expect(result, exact);

      await expectLater(
        CrossFileByteSource.readAllCapped(_file(bytes: Uint8List(129), size: 129), maxBytes: 128),
        throwsA(isA<CrossFileReadException>()),
      );

      final dir = Directory.systemTemp.createTempSync('rmsend_reader_cap_');
      addTearDown(() {
        if (dir.existsSync()) {
          dir.deleteSync(recursive: true);
        }
      });
      final okFile = File('${dir.path}${Platform.pathSeparator}ok.bin')..writeAsBytesSync(exact);
      expect(await CrossFileByteSource.readAllCapped(_file(name: 'ok.bin', path: okFile.path, size: exact.length), maxBytes: 128), exact);

      final bigFile = File('${dir.path}${Platform.pathSeparator}big.bin')..writeAsBytesSync(_pattern(129));
      await expectLater(
        CrossFileByteSource.readAllCapped(_file(name: 'big.bin', path: bigFile.path, size: 129), maxBytes: 128),
        throwsA(isA<CrossFileReadException>().having((e) => e.toString(), 'message', contains('超过大小上限'))),
      );
    });

    test('stops reading as soon as the cap is exceeded', () async {
      var cancelled = false;
      final controller = StreamController<Uint8List>(
        onCancel: () {
          cancelled = true;
        },
      );
      addTearDown(() async {
        if (!controller.isClosed) {
          await controller.close();
        }
      });
      final file = _file(name: 'stream.bin', path: 'content://com.example/doc/1');
      final future = CrossFileByteSource.readAllCapped(
        file,
        maxBytes: 10,
        isAndroidOverride: true,
        contentStreamOpener: (uri, bufferSize) => controller.stream,
      );
      controller.add(Uint8List.fromList(List<int>.filled(6, 1)));
      await Future<void>.delayed(Duration.zero);
      controller.add(Uint8List.fromList(List<int>.filled(6, 2)));
      await expectLater(future, throwsA(isA<CrossFileReadException>()));
      expect(cancelled, isTrue);
    });

    test('rejects files without bytes or path', () async {
      final empty = _file(name: 'nothing.bin');
      expect(() => CrossFileByteSource.open(empty), throwsA(isA<CrossFileReadException>()));
      await expectLater(CrossFileByteSource.readAllCapped(empty, maxBytes: 1024), throwsA(isA<CrossFileReadException>()));
    });

    test('content:// on non-Android is rejected without exposing the URI', () async {
      final file = _file(name: 'photo.jpg', path: 'content://com.example.provider/user/0/photo.jpg');
      expect(
        () => CrossFileByteSource.open(file, isAndroidOverride: false),
        throwsA(
          isA<CrossFileReadException>()
              .having((e) => e.uriScheme, 'uriScheme', 'content')
              .having((e) => e.toString(), 'message', contains('当前平台不支持读取 content:// 文件'))
              .having((e) => e.toString(), 'no uri leak', isNot(contains('com.example.provider'))),
        ),
      );
    });

    test('content:// on Android uses uri_content stream with the requested buffer size', () async {
      Uri? seenUri;
      int? seenBuffer;
      final file = _file(name: 'photo.jpg', path: 'content://com.android.fileexplorer.documents/document/primary%3ADownload%2Fphoto.jpg');
      Stream<Uint8List> fakeOpener(Uri uri, int bufferSize) async* {
        seenUri = uri;
        seenBuffer = bufferSize;
        yield Uint8List.fromList([1, 2, 3, 4]);
        yield Uint8List.fromList([5, 6]);
      }

      final reader = CrossFileChunkReader.open(
        file,
        bufferSize: 4096,
        isAndroidOverride: true,
        contentStreamOpener: fakeOpener,
      );
      final out = await _readAllChunks(reader, 4);
      await reader.cancel();
      expect(seenUri.toString(), file.path);
      expect(seenBuffer, 4096);
      expect(out, [1, 2, 3, 4, 5, 6]);
    });
  });
}
