import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:logging/logging.dart';
import 'package:uri_content/uri_content.dart';

final _logger = Logger('CrossFileReader');

/// Default buffer size requested from `uri_content` when reading `content://` sources.
const int wanSourceBufferSize = 1024 * 1024; // 1 MiB

/// Opens the byte stream behind an Android `content://` URI.
///
/// Only used for dependency injection in tests; production code uses
/// [UriContent.getContentStream] directly.
typedef UriContentStreamOpener = Stream<Uint8List> Function(Uri uri, int bufferSize);

/// A local source file could not be read.
///
/// The [toString] message is user facing: it never contains the full
/// `content://` URI, only the display name and a readable reason.
class CrossFileReadException implements Exception {
  final String fileName;
  final String? uriScheme;
  final Object cause;

  const CrossFileReadException({
    required this.fileName,
    this.uriScheme,
    required this.cause,
  });

  @override
  String toString() => '无法读取文件「$fileName」：${_describeCrossFileCause(cause)}';
}

class _UnsupportedContentUriError {
  const _UnsupportedContentUriError();
}

class _FileTooLargeError {
  final int maxBytes;

  const _FileTooLargeError(this.maxBytes);
}

String? _schemeOf(String? path) {
  if (path == null) {
    return null;
  }
  final index = path.indexOf('://');
  if (index <= 0) {
    return null;
  }
  return path.substring(0, index).toLowerCase();
}

bool _looksLikePermissionOrMissing(String text) {
  const keys = [
    'security',
    'permission',
    'denial',
    'eacces',
    'eperm',
    'not found',
    'enoent',
    'filenotfound',
    'no such file',
    'does not exist',
  ];
  final lower = text.toLowerCase();
  return keys.any(lower.contains);
}

String _describeCrossFileCause(Object cause) {
  if (cause is _UnsupportedContentUriError) {
    return '当前平台不支持读取 content:// 文件';
  }
  if (cause is _FileTooLargeError) {
    return '文件超过大小上限（${cause.maxBytes} 字节）';
  }
  if (cause is FileSystemException) {
    return '文件不存在或没有读取权限';
  }
  if (cause is PathNotFoundException) {
    return '文件不存在或没有读取权限';
  }
  if (cause is ArgumentError || cause is FormatException) {
    return '文件地址无效';
  }
  if (cause is PlatformException) {
    final text = '${cause.code} ${cause.message ?? ''}';
    if (_looksLikePermissionOrMissing(text)) {
      return '文件不存在或没有读取权限';
    }
    return '系统读取失败（${cause.code}）';
  }
  if (cause is UriContentError) {
    if (_looksLikePermissionOrMissing(cause.error)) {
      return '文件不存在或没有读取权限';
    }
    return '内容提供方读取失败';
  }
  return '读取失败（${cause.runtimeType}）';
}

/// Unified byte source for files selected on any platform.
///
/// Supports in-memory bytes (clipboard / small messages), Android
/// `content://` URIs (streamed through `uri_content` on the main isolate) and
/// ordinary filesystem paths.
abstract final class CrossFileByteSource {
  /// Opens [file] as a stream of byte chunks no larger than [bufferSize].
  ///
  /// Throws [CrossFileReadException] synchronously when the file has neither
  /// bytes nor a path, or when a `content://` URI is opened outside Android.
  static Stream<Uint8List> open(
    CrossFile file, {
    int bufferSize = wanSourceBufferSize,
    @visibleForTesting bool? isAndroidOverride,
    @visibleForTesting UriContentStreamOpener? contentStreamOpener,
  }) {
    if (bufferSize <= 0) {
      throw ArgumentError.value(bufferSize, 'bufferSize');
    }

    final rawBytes = file.bytes;
    if (rawBytes != null) {
      return _openBytes(rawBytes, bufferSize);
    }

    final path = file.path;
    if (path == null || path.isEmpty) {
      throw _wrap(file, null, ArgumentError('文件没有可读取的路径或内容'));
    }
    final scheme = _schemeOf(path);

    if (path.startsWith('content://')) {
      final android = isAndroidOverride ?? Platform.isAndroid;
      if (!android) {
        throw _wrap(file, scheme, const _UnsupportedContentUriError());
      }
      final Uri uri;
      try {
        uri = Uri.parse(path);
      } catch (e) {
        throw _wrap(file, scheme, e);
      }
      Stream<Uint8List> source;
      try {
        source = contentStreamOpener != null
            ? contentStreamOpener(uri, bufferSize)
            // uri_content uses a platform channel / Pigeon messenger, so this
            // must run on the main isolate (initialize
            // BackgroundIsolateBinaryMessenger before moving it elsewhere).
            : UriContent().getContentStream(uri, bufferSize: bufferSize);
      } catch (e) {
        throw _wrap(file, scheme, e);
      }
      return _guardStream(file, scheme, source);
    }

    try {
      return _guardStream(file, scheme, File(path).openRead());
    } catch (e) {
      throw _wrap(file, scheme, e);
    }
  }

  /// Reads the whole file into memory, refusing to exceed [maxBytes].
  ///
  /// Intended for the small signaling fallback (bounded by
  /// `maxSignalingFileFallbackBytes`). The stream is cancelled as soon as the
  /// accumulated size exceeds the cap.
  static Future<Uint8List> readAllCapped(
    CrossFile file, {
    required int maxBytes,
    @visibleForTesting bool? isAndroidOverride,
    @visibleForTesting UriContentStreamOpener? contentStreamOpener,
  }) async {
    if (maxBytes < 0) {
      throw ArgumentError.value(maxBytes, 'maxBytes');
    }

    final rawBytes = file.bytes;
    if (rawBytes != null) {
      if (rawBytes.length > maxBytes) {
        throw _tooLarge(file, maxBytes);
      }
      return rawBytes is Uint8List ? rawBytes : Uint8List.fromList(rawBytes);
    }

    final scheme = _schemeOf(file.path);
    final iterator = StreamIterator<Uint8List>(
      open(
        file,
        isAndroidOverride: isAndroidOverride,
        contentStreamOpener: contentStreamOpener,
      ),
    );
    final builder = BytesBuilder(copy: false);
    var total = 0;
    var cancelled = false;

    Future<void> cancelIterator() async {
      if (cancelled) {
        return;
      }
      cancelled = true;
      try {
        await iterator.cancel();
      } catch (e) {
        _logger.fine('Failed cancelling capped read of ${file.name}: $e');
      }
    }

    try {
      while (true) {
        final bool hasNext;
        try {
          hasNext = await iterator.moveNext();
        } catch (e) {
          throw _wrap(file, scheme, e);
        }
        if (!hasNext) {
          break;
        }
        final chunk = iterator.current;
        total += chunk.length;
        if (total > maxBytes) {
          throw _tooLarge(file, maxBytes);
        }
        builder.add(chunk);
      }
    } finally {
      await cancelIterator();
    }
    return builder.takeBytes();
  }

  static Stream<Uint8List> _openBytes(List<int> rawBytes, int bufferSize) async* {
    if (rawBytes.isEmpty) {
      return;
    }
    final bytes = rawBytes is Uint8List ? rawBytes : Uint8List.fromList(rawBytes);
    for (var offset = 0; offset < bytes.length; offset += bufferSize) {
      final end = offset + bufferSize < bytes.length ? offset + bufferSize : bytes.length;
      yield Uint8List.sublistView(bytes, offset, end);
    }
  }

  static Stream<Uint8List> _guardStream(CrossFile file, String? scheme, Stream<List<int>> source) {
    final normalized = source.map<Uint8List>((chunk) => chunk is Uint8List ? chunk : Uint8List.fromList(chunk));
    return normalized.handleError((Object error, StackTrace stackTrace) {
      final wrapped = _wrap(file, scheme, error);
      if (identical(wrapped, error)) {
        Error.throwWithStackTrace(error, stackTrace);
      }
      Error.throwWithStackTrace(wrapped, stackTrace);
    });
  }

  static CrossFileReadException _wrap(CrossFile file, String? scheme, Object error) {
    if (error is CrossFileReadException) {
      return error;
    }
    final wrapped = CrossFileReadException(fileName: file.name, uriScheme: scheme, cause: error);
    // Never write the raw provider exception (it may embed the full content URI).
    _logger.warning('Cross-file read failed: fileName=${file.name} scheme=${scheme ?? 'file'} cause=${error.runtimeType}');
    return wrapped;
  }

  static CrossFileReadException _tooLarge(CrossFile file, int maxBytes) {
    final error = CrossFileReadException(
      fileName: file.name,
      uriScheme: _schemeOf(file.path),
      cause: _FileTooLargeError(maxBytes),
    );
    _logger.warning('Cross-file read exceeded cap: fileName=${file.name} maxBytes=$maxBytes');
    return error;
  }
}

/// Pull-based chunk reader that always returns chunks of exactly [maxBytes]
/// (except for the final chunk at EOF).
///
/// `uri_content` may yield any number of bytes per event, so raw stream events
/// must never be treated as protocol frames directly.
class CrossFileChunkReader {
  final CrossFile _file;
  final StreamIterator<Uint8List> _iterator;
  final BytesBuilder _buffer = BytesBuilder(copy: false);
  int _buffered = 0;
  Uint8List? _leftover;
  bool _eof = false;
  bool _cancelled = false;
  bool _iteratorClosed = false;

  CrossFileChunkReader._(this._file, this._iterator);

  factory CrossFileChunkReader.open(
    CrossFile file, {
    int bufferSize = wanSourceBufferSize,
    @visibleForTesting bool? isAndroidOverride,
    @visibleForTesting UriContentStreamOpener? contentStreamOpener,
    @visibleForTesting Stream<Uint8List> Function()? streamOverride,
  }) {
    final stream = streamOverride != null
        ? CrossFileByteSource._guardStream(file, _schemeOf(file.path), streamOverride())
        : CrossFileByteSource.open(
            file,
            bufferSize: bufferSize,
            isAndroidOverride: isAndroidOverride,
            contentStreamOpener: contentStreamOpener,
          );
    return CrossFileChunkReader._(file, StreamIterator<Uint8List>(stream));
  }

  /// Returns the next chunk with at most [maxBytes] bytes, or `null` at EOF.
  ///
  /// The returned chunk has exactly [maxBytes] bytes unless the source reached
  /// EOF. The slice may be a view into a larger buffer and is only valid while
  /// the caller keeps it; it is never mutated by the reader.
  Future<Uint8List?> nextChunk(int maxBytes) async {
    if (maxBytes <= 0) {
      throw ArgumentError.value(maxBytes, 'maxBytes');
    }
    if (_cancelled) {
      return null;
    }

    final leftover = _leftover;
    if (leftover != null) {
      _leftover = null;
      if (leftover.length > maxBytes) {
        _leftover = Uint8List.sublistView(leftover, maxBytes);
        return Uint8List.sublistView(leftover, 0, maxBytes);
      }
      if (leftover.length == maxBytes) {
        return leftover;
      }
      _buffer.add(leftover);
      _buffered = leftover.length;
    }

    while (_buffered < maxBytes && !_eof) {
      final bool hasNext;
      try {
        hasNext = await _iterator.moveNext();
      } catch (e) {
        await _closeIterator();
        if (e is CrossFileReadException) {
          rethrow;
        }
        throw CrossFileByteSource._wrap(_file, _schemeOf(_file.path), e);
      }
      if (_cancelled) {
        return null;
      }
      if (!hasNext) {
        _eof = true;
        break;
      }
      final data = _iterator.current;
      if (data.isNotEmpty) {
        _buffer.add(data);
        _buffered += data.length;
      }
    }

    if (_buffered == 0) {
      return null;
    }
    final all = _buffer.takeBytes();
    _buffered = 0;
    if (all.length <= maxBytes) {
      return all;
    }
    _leftover = Uint8List.sublistView(all, maxBytes);
    return Uint8List.sublistView(all, 0, maxBytes);
  }

  /// Cancels reading early. Triggers `uri_content`'s `cancelRequest` through
  /// the stream's `onCancel`, closing the Kotlin input stream.
  Future<void> cancel() async {
    if (_cancelled) {
      return;
    }
    _cancelled = true;
    _leftover = null;
    _buffer.clear();
    _buffered = 0;
    await _closeIterator();
  }

  Future<void> _closeIterator() async {
    if (_iteratorClosed) {
      return;
    }
    _iteratorClosed = true;
    try {
      await _iterator.cancel();
    } catch (e) {
      _logger.fine('Failed cancelling reader for ${_file.name}: $e');
    }
  }
}
