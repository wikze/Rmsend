import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/util/native/incoming_file_saver.dart';
import 'package:path/path.dart' as p;

void main() {
  test('Android SAF tree URI is preserved instead of converted to a raw path', () async {
    const treeUri = 'content://com.android.externalstorage.documents/tree/primary%3Awork%20space';

    final resolved = await resolveIncomingDestinationDirectory(treeUri, isAndroid: true);

    expect(resolved, treeUri);
  });

  test('ordinary writable directory is still used directly', () async {
    final tempDir = await Directory.systemTemp.createTemp('rmsend_destination_test_');
    addTearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final resolved = await resolveIncomingDestinationDirectory(tempDir.path);

    expect(resolved, tempDir.path);
  });

  test('raw destination streams chunks and avoids overwriting an existing file', () async {
    final tempDir = await Directory.systemTemp.createTemp('rmsend_incoming_test_');
    addTearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });
    final existing = File(p.join(tempDir.path, '报告 1.txt'));
    await existing.writeAsString('old');

    final target = await openIncomingFile(destinationDirectory: tempDir.path, fileName: '报告 1.txt');
    expect(target.fileName, '报告 1 (1).txt');
    expect(target.isContentUri, isFalse);
    await target.add([1, 2, 3]);
    await target.add([4, 5]);
    await target.finish();

    expect(await existing.readAsString(), 'old');
    expect(await File(target.displayPath).readAsBytes(), [1, 2, 3, 4, 5]);
    expect(target.displayPath, isNot(existing.path));
  });

  test('aborting a raw receive removes the partial file', () async {
    final tempDir = await Directory.systemTemp.createTemp('rmsend_incoming_abort_test_');
    addTearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final target = await openIncomingFile(destinationDirectory: tempDir.path, fileName: 'partial.pdf');
    await target.add([1, 2, 3]);
    await target.abort();

    expect(await File(target.displayPath).exists(), isFalse);
  });
}
