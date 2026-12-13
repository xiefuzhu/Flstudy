import 'dart:io';

import 'library_file_worker_pool.dart';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

class LibraryBlobException implements Exception {
  const LibraryBlobException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => statusCode == null
      ? 'LibraryBlobException: $message'
      : 'LibraryBlobException (HTTP $statusCode): $message';
}

/// 一个实例绑定发起操作时的服务地址和凭据，不读取全局账号状态。
class LibraryBlobClient {
  LibraryBlobClient({
    required String serverUrl,
    required this._token,
    http.Client Function()? clientFactory,
    this.sharedClient,
    this.workers,
  }) : _server = _parseServer(serverUrl),
       _clientFactory = clientFactory ?? http.Client.new;

  final http.Client? sharedClient;
  final LibraryFileWorkerPool? workers;
  final Uri _server;
  final String _token;
  final http.Client Function() _clientFactory;

  static final _hashPattern = RegExp(r'^[0-9a-f]{64}$');
  static final _downloads = <String, Future<void>>{};

  /// 遍历本机资料时单次流式扫描即可取得清单需要的摘要和大小。
  static Future<({String hash, int size})> fingerprint(
    File file, {
    bool Function()? isCurrent,
  }) async {
    var size = 0;
    final bytes = _read(file, isCurrent).map((chunk) {
      size += chunk.length;
      return chunk;
    });
    final digest = await sha256.bind(bytes).single;
    _checkCurrent(isCurrent);
    return (hash: digest.toString(), size: size);
  }

  Future<bool> has(String hash, int size, {bool Function()? isCurrent}) async {
    final uri = _blobUri(hash, size);
    _checkCurrent(isCurrent);
    final client = sharedClient ?? _clientFactory();
    try {
      final response = await client.send(_request('HEAD', uri)).timeout(const Duration(seconds: 30));
      await response.stream.timeout(const Duration(seconds: 30)).drain<void>();
      _checkCurrent(isCurrent);
      if (response.statusCode == HttpStatus.notFound) return false;
      if (response.statusCode != HttpStatus.ok) _httpError(response);
      return _contentLength(response) == size;
    } finally {
      if (sharedClient == null) client.close();
    }
  }

  Future<void> upload(
    File file, {
    required String hash,
    required int size,
    bool Function()? isCurrent,
    void Function(int)? onBytes,
  }) async {
    final uri = _blobUri(hash, size);
    if (!await _matches(file, hash, size, isCurrent)) {
      throw const LibraryBlobException('待上传文件的大小或摘要不匹配');
    }
    _checkCurrent(isCurrent);
    final client = sharedClient ?? _clientFactory();
    try {
      final request = _UploadRequest(uri, size, _read(file, isCurrent).map((chunk) {
        onBytes?.call(chunk.length);
        return chunk;
      }));
      _prepare(request);
      request.headers['content-type'] = 'application/octet-stream';
      final response = await client.send(request).timeout(const Duration(minutes: 5));
      await response.stream.timeout(const Duration(seconds: 30)).drain<void>();
      _checkCurrent(isCurrent);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        _httpError(response);
      }
    } finally {
      if (sharedClient == null) client.close();
    }
  }

  /// [storage] 必须是发起同步时捕获的专用账号 Blob 目录。
  /// [isCurrent] 应绑定会话代次，而非只比较账号 ID；提交清单前调用方仍需复核会话。
  Future<File> download({
    required String hash,
    required int size,
    required Directory storage,
    bool Function()? isCurrent,
    void Function(int)? onBytes,
  }) async {
    final uri = _blobUri(hash, size);
    _checkCurrent(isCurrent);
    final directory = Directory(p.normalize(p.absolute(storage.path)));
    final type = FileSystemEntity.typeSync(directory.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      directory.createSync(recursive: true);
    } else if (type != FileSystemEntityType.directory) {
      throw const LibraryBlobException('Blob 目录不是普通目录');
    }
    final root = directory.resolveSymbolicLinksSync();
    final file = File(p.join(root, hash));
    final partial = File('${file.path}.part');

    // 同一进程对同一账号文件串行下载，避免不同请求共同追加暂存文件。
    final key = Platform.isWindows ? file.path.toLowerCase() : file.path;
    final previous = _downloads[key];
    final operation = () async {
      if (previous != null) await previous;
      _checkCurrent(isCurrent);
      return _download(uri, hash, size, file, partial, isCurrent, onBytes);
    }();
    final tail = operation.then<void>((_) {}, onError: (Object _) {});
    _downloads[key] = tail;
    try {
      final downloaded = await operation;
      _checkCurrent(isCurrent);
      return downloaded;
    } finally {
      if (identical(_downloads[key], tail)) _downloads.remove(key);
    }
  }

  Future<File> _download(
    Uri uri,
    String hash,
    int size,
    File file,
    File partial,
    bool Function()? isCurrent,
    void Function(int)? onBytes,
  ) async {
    if (_isRegularFile(file)) {
      final valid = await _matches(file, hash, size, isCurrent);
      _checkCurrent(isCurrent);
      if (valid) return file;
      if (_isRegularFile(file)) file.deleteSync();
    }

    var offset = 0;
    if (_isRegularFile(partial)) {
      offset = partial.lengthSync();
      if (offset == size && await _matches(partial, hash, size, isCurrent)) {
        return _publish(partial, file, isCurrent);
      }
      _checkCurrent(isCurrent);
      if (offset >= size) {
        if (_isRegularFile(partial)) partial.deleteSync();
        offset = 0;
      }
    }

    final client = sharedClient ?? _clientFactory();
    try {
      final request = _request('GET', uri);
      if (offset > 0) request.headers['range'] = 'bytes=$offset-';
      final response = await client.send(request).timeout(const Duration(seconds: 30));
      _checkCurrent(isCurrent);
      switch (response.statusCode) {
        case HttpStatus.ok:
          offset = 0;
        case HttpStatus.partialContent:
          if (offset == 0 ||
              response.headers['content-range'] !=
                  'bytes $offset-${size - 1}/$size') {
            throw const LibraryBlobException('续传 Content-Range 不匹配');
          }
        default:
          _httpError(response);
      }
      final encoding = response.headers['content-encoding'];
      if (encoding != null && encoding.toLowerCase() != 'identity') {
        throw const LibraryBlobException('Blob 响应不应压缩');
      }
      if (response.headers.containsKey('content-length') &&
          _contentLength(response) != size - offset) {
        throw const LibraryBlobException('下载 Content-Length 不匹配');
      }
      await _receive(response.stream.timeout(const Duration(seconds: 45)).map((chunk) {
        onBytes?.call(chunk.length);
        return chunk;
      }), partial, offset, size, isCurrent);
    } finally {
      if (sharedClient == null) client.close();
    }

    if (!await _matches(partial, hash, size, isCurrent)) {
      _checkCurrent(isCurrent);
      if (_isRegularFile(partial)) partial.deleteSync();
      throw const LibraryBlobException('下载文件的大小或摘要不匹配');
    }
    return _publish(partial, file, isCurrent);
  }

  static Future<void> _receive(
    Stream<List<int>> bytes,
    File partial,
    int offset,
    int size,
    bool Function()? isCurrent,
  ) async {
    _checkCurrent(isCurrent);
    final exists = _isRegularFile(partial);
    if (offset > 0 && (!exists || partial.lengthSync() != offset)) {
      throw const LibraryBlobException('续传暂存文件已变化');
    }
    final output = partial.openSync(
      mode: offset == 0 ? FileMode.write : FileMode.append,
    );
    var written = offset;
    var overflow = false;
    try {
      await for (final chunk in bytes) {
        _checkCurrent(isCurrent);
        if (chunk.length > size - written) {
          overflow = true;
          throw const LibraryBlobException('下载数据超过约定长度');
        }
        // 校验会话与写入之间不让出执行权，避免切换后仍提交新字节。
        output.writeFromSync(chunk);
        written += chunk.length;
      }
      _checkCurrent(isCurrent);
      if (written != size) {
        throw const LibraryBlobException('下载数据未达到约定长度');
      }
    } finally {
      output.closeSync();
      // 截断或断网保留已收字节；超长响应不作为可信续传来源。
      if (overflow && (isCurrent?.call() ?? true) && _isRegularFile(partial)) {
        partial.deleteSync();
      }
    }
  }

  static File _publish(File partial, File file, bool Function()? isCurrent) {
    _checkCurrent(isCurrent);
    if (!_isRegularFile(partial)) {
      throw const LibraryBlobException('待发布的暂存文件已不存在');
    }
    _isRegularFile(file); // 不覆盖链接或目录。
    return partial.renameSync(file.path);
  }

  static bool _isRegularFile(File file) {
    final type = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return false;
    if (type == FileSystemEntityType.file) return true;
    throw const LibraryBlobException('Blob 路径不是普通文件');
  }

  Future<bool> _matches(
    File file,
    String hash,
    int size,
    bool Function()? isCurrent,
  ) async {
    _checkCurrent(isCurrent);
    if (file.lengthSync() != size) return false;
    final actual = await (workers?.digest(file.path, isCurrent) ?? fingerprint(file, isCurrent: isCurrent));
    return actual.hash == hash && actual.size == size;
  }

  static Stream<List<int>> _read(File file, bool Function()? isCurrent) async* {
    _checkCurrent(isCurrent);
    await for (final chunk in file.openRead()) {
      _checkCurrent(isCurrent);
      yield chunk;
    }
    _checkCurrent(isCurrent);
  }

  static void _checkCurrent(bool Function()? isCurrent) {
    if (isCurrent != null && !isCurrent()) {
      throw StateError('Blob 同步会话已失效');
    }
  }

  static Uri _parseServer(String serverUrl) {
    final uri = Uri.tryParse(serverUrl.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw ArgumentError('无效的 Blob 服务地址');
    }
    return uri;
  }

  Uri _blobUri(String hash, int size) {
    if (hash.length != 64 || !_hashPattern.hasMatch(hash)) {
      throw ArgumentError('Blob 摘要必须是 64 位小写 SHA-256');
    }
    if (size < 0) throw ArgumentError('Blob 大小不能为负数');
    return _server.replace(
      path:
          '${_server.path.replaceFirst(RegExp(r'/+$'), '')}/v1/library/blob/$hash',
    );
  }

  http.Request _request(String method, Uri uri) {
    final request = http.Request(method, uri);
    _prepare(request);
    return request;
  }

  void _prepare(http.BaseRequest request) {
    request.followRedirects = false;
    request.headers['authorization'] = 'Bearer $_token';
    request.headers['accept-encoding'] = 'identity';
  }

  static int? _contentLength(http.StreamedResponse response) {
    final value = response.headers['content-length'];
    if (value == null || !RegExp(r'^[0-9]+$').hasMatch(value)) return null;
    return int.tryParse(value);
  }

  static Never _httpError(http.StreamedResponse response) {
    throw LibraryBlobException('Blob 请求失败', statusCode: response.statusCode);
  }
}

class _UploadRequest extends http.BaseRequest {
  _UploadRequest(Uri uri, int size, this._bytes) : super('PUT', uri) {
    contentLength = size;
  }

  final Stream<List<int>> _bytes;

  @override
  http.ByteStream finalize() {
    super.finalize();
    return http.ByteStream(_bytes);
  }
}
