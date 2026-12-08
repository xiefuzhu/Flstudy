import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flstudy/features/library/library_blob_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

class _Client extends http.BaseClient {
  _Client(this._send);

  final Future<http.StreamedResponse> Function(http.BaseRequest) _send;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _send(request);
}

http.StreamedResponse _response(
  int status, {
  String body = '',
  Map<String, String> headers = const {},
}) => http.StreamedResponse(
  Stream.value(utf8.encode(body)),
  status,
  headers: headers,
);

void main() {
  const content = 'hello world';
  const size = 11;
  final hash = sha256.convert(utf8.encode(content)).toString();
  late Directory temp;
  late Directory storage;
  late File partial;
  late File finalFile;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('library_blob_');
    storage = await Directory(p.join(temp.path, 'account-a')).create();
    finalFile = File(p.join(storage.path, hash));
    partial = File('${finalFile.path}.part');
  });

  tearDown(() => temp.delete(recursive: true));

  LibraryBlobClient client(
    Future<http.StreamedResponse> Function(http.BaseRequest) send,
  ) => LibraryBlobClient(
    serverUrl: 'http://server.test/base/',
    token: 'account-token',
    clientFactory: () => _Client(send),
  );

  test('HEAD 校验大小；404 表示缺失，鉴权错误只保留状态', () async {
    var status = 200;
    final blobs = client((request) async {
      expect(request.method, 'HEAD');
      expect(request.url.path, '/base/v1/library/blob/$hash');
      expect(request.headers['Authorization'], 'Bearer account-token');
      expect(request.followRedirects, isFalse);
      return _response(
        status,
        body: '服务端私有错误正文',
        headers: {'content-length': '$size'},
      );
    });
    expect(await blobs.has(hash, size), isTrue);
    expect(await blobs.has(hash, size + 1), isFalse);
    status = 404;
    expect(await blobs.has(hash, size), isFalse);
    status = 401;
    await expectLater(
      blobs.has(hash, size),
      throwsA(
        isA<LibraryBlobException>()
            .having((e) => e.statusCode, 'status', 401)
            .having((e) => e.toString(), 'message', isNot(contains('私有'))),
      ),
    );
  });

  test('扫描并通过真实 HTTP 流式上传正确内容；摘要错误不发请求', () async {
    final source = await File(p.join(temp.path, 'source'))
        .writeAsString(content);
    expect(await LibraryBlobClient.fingerprint(source), (
      hash: hash,
      size: size,
    ));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final received =
        Completer<
          ({String method, String path, String? auth, int length, String body})
        >();
    server.listen((request) async {
      received.complete((
        method: request.method,
        path: request.uri.path,
        auth: request.headers.value('authorization'),
        length: request.contentLength,
        body: await utf8.decoder.bind(request).join(),
      ));
      request.response.statusCode = HttpStatus.created;
      await request.response.close();
    });
    final blobs = LibraryBlobClient(
      serverUrl: 'http://127.0.0.1:${server.port}',
      token: 'account-token',
    );
    final wrongHash = sha256.convert(utf8.encode('wrong')).toString();
    await expectLater(
      blobs.upload(source, hash: wrongHash, size: size),
      throwsA(isA<LibraryBlobException>()),
    );
    expect(received.isCompleted, isFalse);
    await blobs.upload(source, hash: hash, size: size);
    expect(await received.future, (
      method: 'PUT',
      path: '/v1/library/blob/$hash',
      auth: 'Bearer account-token',
      length: size,
      body: content,
    ));
  });

  test('真实 HTTP HEAD / Range GET 与并发下载复用同一文件', () async {
    await partial.writeAsString('hello ');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var gets = 0;
    server.listen((request) async {
      expect(request.uri.path, '/v1/library/blob/$hash');
      expect(request.headers.value('authorization'), 'Bearer account-token');
      final response = request.response;
      if (request.method == 'HEAD') {
        response.contentLength = size;
      } else {
        gets++;
        expect(request.method, 'GET');
        expect(request.headers.value('range'), 'bytes=6-');
        response.statusCode = HttpStatus.partialContent;
        response.headers.set('content-range', 'bytes 6-10/11');
        response.contentLength = 5;
        response.add(utf8.encode('world'));
      }
      await response.close();
    });
    final blobs = LibraryBlobClient(
      serverUrl: 'http://127.0.0.1:${server.port}',
      token: 'account-token',
    );
    expect(await blobs.has(hash, size), isTrue);
    final results = await Future.wait([
      blobs.download(hash: hash, size: size, storage: storage),
      blobs.download(hash: hash, size: size, storage: storage),
    ]);
    for (final result in results) {
      expect(await result.readAsString(), content);
    }
    expect(gets, 1);
  });

  test('中断保留 partial，重试用 Range，已校验文件无需再下载', () async {
    var requests = 0;
    final blobs = client((request) async {
      expect(request.method, 'GET');
      expect(finalFile.existsSync(), isFalse);
      if (requests++ == 0) {
        expect(request.headers['range'], isNull);
        Stream<List<int>> interrupted() async* {
          yield utf8.encode('hello ');
          throw const SocketException('断开');
        }

        return http.StreamedResponse(interrupted(), 200);
      }
      expect(request.headers['range'], 'bytes=6-');
      return _response(
        206,
        body: 'world',
        headers: {'content-range': 'bytes 6-10/11', 'content-length': '5'},
      );
    });
    await expectLater(
      blobs.download(hash: hash, size: size, storage: storage),
      throwsA(isA<SocketException>()),
    );
    expect(await partial.readAsString(), 'hello ');
    expect(finalFile.existsSync(), isFalse);
    final downloaded = await blobs.download(
      hash: hash,
      size: size,
      storage: storage,
    );
    expect(await downloaded.readAsString(), content);
    expect(partial.existsSync(), isFalse);
    await blobs.download(hash: hash, size: size, storage: storage);
    expect(requests, 2);
  });

  test('忽略 Range 的 200 覆盖而不是追加；同长度坏缓存不复用', () async {
    await partial.writeAsString('wrong ');
    await finalFile.writeAsString('hello worm!');
    final blobs = client((request) async {
      expect(request.headers['range'], 'bytes=6-');
      return _response(
        200,
        body: content,
        headers: {'content-length': '$size'},
      );
    });
    final file = await blobs.download(hash: hash, size: size, storage: storage);
    expect(await file.readAsString(), content);
    expect(partial.existsSync(), isFalse);
  });

  test('完整且已校验的 partial 可离线发布', () async {
    await partial.writeAsString(content);
    final blobs = client((_) async => throw StateError('不应访问网络'));
    final file = await blobs.download(hash: hash, size: size, storage: storage);
    expect(await file.readAsString(), content);
    expect(partial.existsSync(), isFalse);
  });

  test('错误 Content-Range 或 Content-Length 不污染已有 partial', () async {
    await partial.writeAsString('hello ');
    for (final headers in [
      {'content-range': 'bytes 5-10/11'},
      {'content-range': 'bytes 6-10/12'},
      {'content-range': 'bytes 6-10/11', 'content-length': '6'},
    ]) {
      final blobs = client(
        (_) async => _response(206, body: 'world', headers: headers),
      );
      await expectLater(
        blobs.download(hash: hash, size: size, storage: storage),
        throwsA(isA<LibraryBlobException>()),
      );
      expect(await partial.readAsString(), 'hello ');
      expect(finalFile.existsSync(), isFalse);
    }
  });

  test('短读不能发布，超长或同长度错误摘要不能复用', () async {
    final blobs = client((_) async => _response(200, body: 'hello '));
    await expectLater(
      blobs.download(hash: hash, size: size, storage: storage),
      throwsA(isA<LibraryBlobException>()),
    );
    expect(await partial.readAsString(), 'hello ');
    expect(finalFile.existsSync(), isFalse);
    for (final body in ['hello world!', 'hello worm!']) {
      final retry = client((_) async => _response(200, body: body));
      await expectLater(
        retry.download(hash: hash, size: size, storage: storage),
        throwsA(isA<LibraryBlobException>()),
      );
      expect(partial.existsSync(), isFalse);
      expect(finalFile.existsSync(), isFalse);
    }
  });

  test('账号切换后旧响应不再写入，其他账号不复用该 partial', () async {
    var current = true;
    final oldStarted = Completer<void>();
    final nextChunk = Completer<void>();
    final old = client((_) async {
      Stream<List<int>> bytes() async* {
        yield utf8.encode('hello ');
        oldStarted.complete();
        await nextChunk.future;
        yield utf8.encode('world');
      }

      return http.StreamedResponse(bytes(), 200);
    });
    final oldDownload = expectLater(
      old.download(
        hash: hash,
        size: size,
        storage: storage,
        isCurrent: () => current,
      ),
      throwsA(isA<StateError>()),
    );
    await oldStarted.future;
    current = false;
    final other = Directory(p.join(temp.path, 'account-b'));
    final currentClient = client((request) async {
      expect(request.headers['range'], isNull);
      return _response(200, body: content);
    });
    final result = await currentClient.download(
      hash: hash,
      size: size,
      storage: other,
    );
    nextChunk.complete();
    await oldDownload;
    expect(await partial.readAsString(), 'hello ');
    expect(finalFile.existsSync(), isFalse);
    expect(p.dirname(result.path), await other.resolveSymbolicLinks());
    expect(await result.readAsString(), content);
  });

  test('响应到达前解绑，不创建 .part；拒绝含路径的摘要', () async {
    var current = true;
    final pending = Completer<http.StreamedResponse>();
    var requests = 0;
    final blobs = client((_) {
      requests++;
      return pending.future;
    });
    final download = expectLater(
      blobs.download(
        hash: hash,
        size: size,
        storage: storage,
        isCurrent: () => current,
      ),
      throwsA(isA<StateError>()),
    );
    current = false;
    pending.complete(_response(200, body: content));
    await download;
    expect(storage.listSync(), isEmpty);
    await expectLater(
      blobs.download(
        hash: '../${hash.substring(3)}',
        size: size,
        storage: storage,
      ),
      throwsArgumentError,
    );
    expect(requests, 1);
  });
}
