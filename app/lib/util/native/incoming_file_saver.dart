import 'dart:io';

import 'package:localsend_app/util/native/directories.dart';
import 'package:localsend_isolates/rust/api/webrtc.dart' as rust;
import 'package:localsend_isolates/util/android_channel.dart' as android_saf;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

final _logger = Logger('IncomingFileSaver');

/// Keeps Android SAF tree URIs intact and falls back to the default download
/// directory only for ordinary filesystem destinations that cannot be used.
Future<String> resolveIncomingDestinationDirectory(
  String? configured, {
  bool? isAndroid,
}) async {
  final android = isAndroid ?? Platform.isAndroid;
  if (configured != null && configured.isNotEmpty) {
    if (configured.startsWith('content://')) {
      if (android) {
        // ContentResolver is the only way to write through this grant; its
        // corresponding /storage path is not writable under scoped storage.
        return configured;
      }
      _logger.warning('Ignoring content URI destination outside Android ($configured).');
    } else {
      try {
        await Directory(configured).create(recursive: true);
        return configured;
      } catch (e) {
        _logger.warning('Configured destination directory is not writable ($configured); falling back to default directory.', e);
      }
    }
  }
  final fallback = await getDefaultDestinationDirectory();
  await Directory(fallback).create(recursive: true);
  return fallback;
}

/// A destination opened for an incoming WebRTC/fallback file.
///
/// On Android, a SAF `content://` destination is written through the owned
/// file descriptor returned by `createFile`, never through a raw filesystem
/// path. Other destinations keep using `dart:io`.
class IncomingFileHandle {
  /// The location to record in history: a content URI on SAF, otherwise a path.
  final String displayPath;

  /// The name assigned by the provider or filesystem.
  final String fileName;

  final bool isContentUri;
  final IOSink? _sink;
  final rust.RtcFileWriter? _writer;
  bool _closed = false;

  IncomingFileHandle._({
    required this.displayPath,
    required this.fileName,
    required this.isContentUri,
    IOSink? sink,
    rust.RtcFileWriter? writer,
  }) : _sink = sink,
       _writer = writer;

  Future<void> add(List<int> data) async {
    if (_closed) {
      throw StateError('File destination is already closed');
    }
    if (_writer != null) {
      await _writer.write(data: data);
    } else {
      _sink!.add(data);
    }
  }

  /// Flushes and closes the destination, making the received file visible.
  Future<void> finish() async {
    if (_closed) {
      return;
    }
    if (_writer != null) {
      await _writer.finish();
      _closed = true;
      return;
    }

    final sink = _sink!;
    try {
      await sink.flush();
      await sink.close();
      _closed = true;
    } catch (_) {
      try {
        await sink.close();
      } catch (_) {}
      rethrow;
    }
  }

  /// Closes the destination and removes a partial file when possible.
  Future<void> abort({bool deletePartial = true}) async {
    if (_closed) {
      return;
    }
    _closed = true;

    if (_writer != null) {
      try {
        await _writer.abort();
      } catch (e) {
        _logger.warning('Failed to close file descriptor for $displayPath', e);
      }
      if (deletePartial && isContentUri) {
        try {
          await android_saf.deleteContentUriAndroid(uri: displayPath);
        } catch (e) {
          _logger.warning('Failed to delete partial SAF document $displayPath', e);
        }
      }
      return;
    }

    try {
      await _sink!.close();
    } catch (e) {
      _logger.warning('Failed to close partial file $displayPath', e);
    }
    if (deletePartial && !isContentUri) {
      try {
        final file = File(displayPath);
        if (await file.exists()) {
          await file.delete();
        }
      } catch (e) {
        _logger.warning('Failed to delete partial file $displayPath', e);
      }
    }
  }
}

/// Opens a destination for [fileName] inside [destinationDirectory].
///
/// A `content://` tree is kept as a SAF URI on Android. Raw paths are only
/// opened with `dart:io` after the platform's normal writable-directory check.
Future<IncomingFileHandle> openIncomingFile({
  required String destinationDirectory,
  required String fileName,
}) async {
  if (destinationDirectory.startsWith('content://')) {
    if (!Platform.isAndroid) {
      throw UnsupportedError('content:// destinations are only supported on Android');
    }

    final created = await android_saf.createFileAndroid(
      parentUri: destinationDirectory,
      fileName: fileName,
    );
    try {
      final writer = await rust.createFileWriter(fileDescriptor: created.fileDescriptor);
      return IncomingFileHandle._(
        displayPath: created.uri,
        fileName: created.displayName,
        isContentUri: true,
        writer: writer,
      );
    } catch (_) {
      // The native side already handed over ownership of the descriptor. It is
      // closed when the failed call drops its Rust argument; clean up the empty
      // document so a retry does not leave a collision behind.
      try {
        await android_saf.deleteContentUriAndroid(uri: created.uri);
      } catch (e) {
        _logger.warning('Failed to delete empty SAF document ${created.uri}', e);
      }
      rethrow;
    }
  }

  await Directory(destinationDirectory).create(recursive: true);
  final path = await _findAvailablePath(destinationDirectory, fileName);
  final sink = File(path).openWrite();
  return IncomingFileHandle._(
    displayPath: path,
    fileName: p.basename(path),
    isContentUri: false,
    sink: sink,
  );
}

Future<String> _findAvailablePath(String directory, String fileName) async {
  final candidate = p.join(directory, fileName);
  if (!await File(candidate).exists()) {
    return candidate;
  }
  final ext = p.extension(fileName);
  final base = p.basenameWithoutExtension(fileName);
  for (var i = 1; i < 10000; i++) {
    final next = p.join(directory, '$base ($i)$ext');
    if (!await File(next).exists()) {
      return next;
    }
  }
  return p.join(directory, '${DateTime.now().millisecondsSinceEpoch}_$fileName');
}
