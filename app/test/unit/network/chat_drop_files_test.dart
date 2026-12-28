import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/pages/tabs/chat_tab.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('collectCrossFilesFromDroppedItems', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('rmsend_chat_drop_test_');
    });

    tearDown(() async {
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('expands directories recursively, converts files, and deduplicates by path', () async {
      final rootFile = File(p.join(tempDir.path, 'note.txt'))..writeAsStringSync('hello');
      final subDir = Directory(p.join(tempDir.path, 'folder'))..createSync();
      final nestedDir = Directory(p.join(subDir.path, 'nested'))..createSync();
      final fileA = File(p.join(subDir.path, 'a.bin'))..writeAsBytesSync([1, 2, 3]);
      final fileB = File(p.join(nestedDir.path, 'b.png'))..writeAsBytesSync([4, 5, 6, 7]);

      final result = await collectCrossFilesFromDroppedItems(
        [
          XFile(rootFile.path),
          XFile(subDir.path),
          XFile(fileA.path), // duplicate of folder/a.bin
        ],
        metadataReader: (_) async => null,
        fileConverter: (xFile) async => CrossFile(
          name: p.basename(xFile.path),
          fileType: FileType.text,
          size: File(xFile.path).lengthSync(),
          thumbnail: null,
          asset: null,
          path: xFile.path,
          bytes: null,
          lastModified: null,
          lastAccessed: null,
        ),
      );

      final names = result.map((f) => f.name).toSet();
      expect(names, {'note.txt', 'folder/a.bin', 'folder/nested/b.png'});
      expect(result.length, 3);
      expect(result.firstWhere((f) => f.path == fileB.path).size, 4);
      expect(result.firstWhere((f) => f.path == fileA.path).size, 3);
    });

    test('returns empty list for an empty directory', () async {
      final emptyDir = Directory(p.join(tempDir.path, 'empty'))..createSync();
      final result = await collectCrossFilesFromDroppedItems(
        [XFile(emptyDir.path)],
        metadataReader: (_) async => null,
      );
      expect(result, isEmpty);
    });
  });
}
