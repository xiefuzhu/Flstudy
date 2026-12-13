import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flstudy/features/library/library_sync_store.dart';
import 'package:flstudy/features/library/scanner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

typedef Json = Map<String, dynamic>;

String digest(String text) => sha256.convert(utf8.encode(text)).toString();

class TestCloud {
  late final HttpServer server;
  final blobs = <String, List<int>>{};
  final manifests = <String, Json>{};
  final committed = <String, Json>{};
  final attempts = <Json>[];
  final accountAttempts = <Json>[];
  final trashFiles = <String, List<Json>>{};
  final expiresAt = DateTime.utc(2026, 12, 1);
  final downloads = <String>[];
  final ranges = <String>[];
  final uploads = <String>[];
  final changes = <Json>[];
  String? refuseDownload;
  Future<void> Function()? beforePull;
  Future<void> Function()? beforeAccountAck;
  bool loseAck = false;
  bool offline = false;
  Duration latency = Duration.zero;
  int active = 0, peak = 0;
  Future<void> Function(String hash)? beforeDownload;

  String get url => 'http://127.0.0.1:${server.port}';

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) async {
      try {
        await handle(r);
      } finally {
        await r.response.close();
      }
    });
  }

  Json file(String id, String path, String data) {
    final bytes = utf8.encode(data);
    final hash = digest(data);
    blobs[hash] = bytes;
    return {'id': id, 'path': path, 'sha256': hash, 'size': bytes.length};
  }

  void publish(
    String id,
    List<Json> files, {
    bool deleted = false,
    String name = '资料库',
  }) {
    final version = (manifests[id]?['version'] as int? ?? 0) + 1;
    manifests[id] = {
      'library_id': id,
      'version': version,
      'name': name,
      'deleted': deleted,
      'expires_at': deleted ? expiresAt.toIso8601String() : null,
      'files': files,
    };
    changes.add({'library_id': id, 'version': version});
  }

  Future<void> handle(HttpRequest r) async {
    final path = r.uri.path;
    final res = r.response;
    void json(Object value, [int status = 200]) {
      res.statusCode = status;
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode(value));
    }

    if (offline) {
      json({'error': 'offline'}, 503);
      return;
    }
    if (path == '/v1/me') {
      final auth = r.headers.value('authorization');
      json({
        'account': {'id': auth == 'Bearer other' ? 'other-account' : 'account'},
      });
    } else if (path == '/v1/library/pull') {
      await beforePull?.call();
      final since = int.parse(r.uri.queryParameters['since']!);
      // 强制分页，验证当前库只需最新清单。
      final end = since < changes.length ? since + 1 : since;
      json({
        'cursor': end,
        'more': end < changes.length,
        'changes': changes.sublist(since, end),
      });
    } else if (path == '/v1/library/manifest') {
      final manifest = manifests[r.uri.queryParameters['library_id']];
      json(
        manifest ?? {'code': 'library_not_found'},
        manifest == null ? 404 : 200,
      );
    } else if (path == '/v1/library/trash' || path == '/v1/library/restore') {
      final request = jsonDecode(await utf8.decoder.bind(r).join()) as Json;
      accountAttempts.add({...request, 'path': path});
      final op = request['op_id'] as String;
      if (committed[op] case final Json old) {
        json(old);
        return;
      }
      final id = request['library_id'] as String;
      final current = manifests[id]!;
      if (current['version'] != request['base_version']) {
        json({'code': 'version_conflict', 'current': current}, 409);
        return;
      }
      final restore = path.endsWith('/restore');
      if (current['deleted'] != restore) {
        json({'code': 'state_conflict', 'current': current}, 409);
        return;
      }
      if (!restore) trashFiles[id] = (current['files'] as List).cast<Json>();
      publish(id, restore ? trashFiles[id]! : [], deleted: !restore);
      final ack = {...manifests[id]!, 'op_id': op, 'seq': changes.length}
        ..remove('files');
      committed[op] = ack;
      await beforeAccountAck?.call();
      if (loseAck) {
        loseAck = false;
        json({'error': '已提交，但客户端未取得确认'}, 502);
      } else {
        json(ack);
      }
    } else if (path == '/v1/library/commit') {
      final request = jsonDecode(await utf8.decoder.bind(r).join()) as Json;
      attempts.add(request);
      final op = request['op_id'] as String;
      if (committed[op] case final Json old) {
        json(old);
        return;
      }
      final id = request['library_id'] as String;
      final current = manifests[id];
      if ((current?['version'] ?? 0) != request['base_version']) {
        json({'code': 'version_conflict', 'current': current}, 409);
        return;
      }
      final files = (request['upserts'] as List).cast<Json>();
      final missing = {
        for (final f in files)
          if (!blobs.containsKey(f['sha256'])) f['sha256'],
      }.toList();
      if (missing.isNotEmpty) {
        json({'code': 'missing_blob', 'missing': missing}, 409);
        return;
      }
      final upserts = {
        for (final f in (current?['files'] as List? ?? []).cast<Json>())
          f['id']: f,
      };
      for (final f in files) {
        upserts[f['id']] = f;
      }
      publish(id, upserts.values.toList(), name: request['name'] as String);
      final ack = {...manifests[id]!, 'op_id': op, 'seq': changes.length};
      committed[op] = ack;
      if (loseAck) {
        loseAck = false;
        json({'error': '已提交，但客户端未取得确认'}, 502);
      } else {
        json(ack);
      }
    } else if (path.startsWith('/v1/library/blob/')) {
      final hash = path.split('/').last;
      active++;
      if (active > peak) peak = active;
      if (latency > Duration.zero) await Future<void>.delayed(latency);
      active--;
      if (r.method == 'PUT') {
        uploads.add(hash);
        blobs[hash] = await r.expand((chunk) => chunk).toList();
        json({'sha256': hash, 'size': blobs[hash]!.length});
      } else {
        downloads.add(hash);
        await beforeDownload?.call(hash);
        final bytes = blobs[hash];
        if (bytes == null || refuseDownload == hash) {
          res.statusCode = 503;
          return;
        }
        final range = r.headers.value('range');
        if (range != null) {
          ranges.add(range);
          final offset = int.parse(range.substring(6, range.length - 1));
          res.statusCode = HttpStatus.partialContent;
          res.headers.set(
            'content-range',
            'bytes $offset-${bytes.length - 1}/${bytes.length}',
          );
          res.contentLength = bytes.length - offset;
          res.add(bytes.skip(offset).toList());
        } else {
          res.contentLength = bytes.length;
          res.add(bytes);
        }
      }
    } else {
      res.statusCode = 404;
    }
  }
}

void main() {
  late Directory temp;
  late TestCloud cloud;
  LibrarySyncStore store(String name) => LibrarySyncStore(
    directory: (Directory(p.join(temp.path, name))..createSync()).path,
  );
  Future<void> sync(
    LibrarySyncStore store, {
    String token = 'device',
    bool Function()? current,
  }) => store.sync(
    serverUrl: cloud.url,
    token: token,
    isCurrent: current ?? () => true,
  );
  String contentDir(String root) =>
      Directory(root)
          .listSync(followLinks: false)
          .whereType<Directory>()
          .single
          .path;
  String read(LibrarySyncStore store, String name) =>
      File(p.join(contentDir(store.roots.single), name)).readAsStringSync();
  String write(String dir, String path, String value) {
    final file = File(p.join(dir, path));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(value);
    return file.path;
  }

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('flstudy-sync-');
    cloud = TestCloud();
    await cloud.start();
  });
  tearDown(() async {
    await cloud.server.close(force: true);
    temp.deleteSync(recursive: true);
  });

  test('重启重放完整操作；增量上传、改名复用 ID、本地缺失不删除云端', () async {
    final device = store('first');
    final dir = p.join(temp.path, 'first', 'library', 'notes');
    write(dir, 'doc.md', 'first text');
    write(dir, 'img.png', 'image');
    await device.manage(libraryDir: dir, name: '资料库');
    cloud.loseAck = true;
    await expectLater(sync(device), throwsException);
    final original = cloud.attempts.last;
    final rebooted = LibrarySyncStore(directory: p.join(temp.path, 'first'));
    final docId = (original['upserts'] as List).cast<Json>().singleWhere(
      (f) => f['path'] == 'doc.md',
    )['id'];
    await sync(rebooted);
    expect(cloud.attempts.last, original);
    expect(cloud.committed, hasLength(1));
    expect(
      cloud.uploads,
      unorderedEquals([digest('first text'), digest('image')]),
    );
    cloud.uploads.clear();

    File(p.join(dir, 'doc.md')).renameSync(p.join(dir, 'renamed.md'));
    await sync(rebooted);
    expect(cloud.attempts.last['upserts'], [containsPair('id', docId)]);
    expect(cloud.attempts.last['upserts'], [
      containsPair('path', 'renamed.md'),
    ]);
    expect(cloud.uploads, isEmpty);

    write(dir, 'renamed.md', 'second text');
    File(p.join(dir, 'img.png')).deleteSync();
    await sync(rebooted);
    expect(cloud.attempts.last['deletes'], isEmpty);
    expect(cloud.uploads, [digest('second text')]);
    expect(cloud.downloads, isEmpty);
    expect(rebooted.hiddenRoots, [dir]);
    expect(read(rebooted, 'img.png'), 'image');
    expect(LibraryScanner.scan(rebooted.roots).libraries.single.name, '资料库');
  });

  test('同库正文附件完整后才发布；失败后复用摘要缓存并恢复本机缺失', () async {
    final device = store('second');
    final shared = cloud.file('stable', 'a.png', 'unchanged');
    cloud.publish('lib', [shared, cloud.file('document', 'doc.md', 'old')]);
    await sync(device);
    final previous = device.roots.single;
    cloud.downloads.clear();
    cloud.publish('lib', [shared, cloud.file('document', 'doc.md', 'skipped')]);
    cloud.publish('lib', [
      shared,
      cloud.file('document', 'doc.md', 'new'),
      cloud.file('newAttachment', 'z.png', 'added'),
    ]);
    cloud.refuseDownload = digest('added');
    await expectLater(sync(device), throwsException);
    expect(device.roots, [previous]);
    expect(read(device, 'doc.md'), 'old');
    cloud.refuseDownload = null;
    await sync(device);
    expect(device.roots, isNot([previous]));
    expect(read(device, 'doc.md'), 'new');
    expect(read(device, 'z.png'), 'added');
    expect(cloud.downloads, unorderedEquals([digest('new'), digest('added'), digest('added')]));
    Directory(device.roots.single).deleteSync(recursive: true);
    await sync(device);
    expect(read(device, 'doc.md'), 'new');
    expect(cloud.downloads, hasLength(3));
    expect(cloud.attempts, isEmpty);
  });

  test('并发提交保留本机并发布旁本，云端回收后不丢本机编辑', () async {
    final device = store('third');
    cloud.publish('lib', [cloud.file('doc', 'file.md', 'original')]);
    await sync(device);
    final local = device.roots.single;
    write(contentDir(local), 'file.md', 'local edit');
    cloud.publish('lib', [cloud.file('doc', 'file.md', 'remote edit')]);
    await sync(device);
    final conflict = device.conflicts.single;
    expect(conflict.code, 'version_conflict');
    expect(device.roots, [local]);
    expect(
      File(p.join(conflict.localRoot!, 'file.md')).readAsStringSync(),
      'local edit',
    );
    expect(
      File(p.join(conflict.cloudRoot!, 'file.md')).readAsStringSync(),
      'remote edit',
    );
    expect(cloud.uploads, isEmpty);

    cloud.publish('lib', [], deleted: true);
    await sync(device);
    expect(device.conflicts.single.cloudRoot, isNull);
    expect(read(device, 'file.md'), 'local edit');
  });

  test('禁止跨账号纳管与错误凭据；拒绝云端目录穿越', () async {
    final device = store('fourth');
    final another = p.join(temp.path, 'another');
    write(another, 'private.md', 'private data');
    await expectLater(
      device.manage(libraryDir: another, name: '资料'),
      throwsArgumentError,
    );
    await sync(device);
    final mine = p.join(temp.path, 'fourth', 'library');
    write(mine, 'my.md', 'private');
    await device.manage(libraryDir: mine, name: '资料');
    await expectLater(sync(device, token: 'other'), throwsStateError);
    expect(cloud.uploads, isEmpty);
    cloud.publish('bad', [cloud.file('doc', '../outside.md', 'traversal')]);
    await expectLater(sync(device), throwsFormatException);
    expect(cloud.downloads, isEmpty);
    expect(device.roots, isEmpty);
  });

  test('重启后续传附件；干净副本随云端回收和恢复', () async {
    final device = store('resume');
    final contents = 'large-attachment';
    final file = cloud.file('asset', 'image.png', contents);
    cloud.publish('lib', [file]);
    write(
      p.join(temp.path, 'resume', 'library_sync', 'blobs'),
      '${digest(contents)}.part',
      'large-',
    );
    await sync(device);
    expect(cloud.ranges, ['bytes=6-']);
    final original = device.roots.single;
    expect(read(device, 'image.png'), contents);
    cloud.publish('lib', [], deleted: true);
    await sync(device);
    expect(device.roots, isEmpty);
    expect(Directory(original).existsSync(), isTrue);
    cloud.publish('lib', [file]);
    await sync(device);
    expect(read(device, 'image.png'), contents);
    expect(cloud.downloads, [digest(contents)]);
  });

  Future<void> change(
    LibrarySyncStore device, {
    bool restore = false,
    bool Function()? current,
  }) => device.changeAccountLibrary(
    libraryId: 'lib',
    restore: restore,
    serverUrl: cloud.url,
    token: 'device',
    isCurrent: current ?? () => true,
  );

  test('主动回收和恢复；重启同步重放丢失确认的相同操作', () async {
    final device = store('trash');
    final other = store('trash-other');
    cloud.publish('lib', [cloud.file('doc', 'a.md', 'original')]);
    await sync(device);
    await sync(other);
    expect(device.items.single.localRoot, contentDir(device.roots.single));
    cloud.loseAck = true;
    await expectLater(change(device), throwsException);
    final original = cloud.accountAttempts.single;
    expect(device.items.single.deleted, isFalse);

    final rebooted = LibrarySyncStore(directory: p.join(temp.path, 'trash'));
    await sync(rebooted);
    await sync(other);
    expect(cloud.accountAttempts, [original, original]);
    expect(cloud.committed, hasLength(1));
    for (final store in [rebooted, other]) {
      expect(store.items.single.deleted, isTrue);
      expect(store.items.single.version, 2);
      expect(store.items.single.expiresAt, cloud.expiresAt);
      expect(store.items.single.localRoot, isNull);
      expect(store.roots, isEmpty);
    }

    await change(other, restore: true);
    await sync(rebooted);
    for (final store in [rebooted, other]) {
      expect(store.items.single.deleted, isFalse);
      expect(store.items.single.version, 3);
      expect(store.items.single.expiresAt, isNull);
      expect(read(store, 'a.md'), 'original');
    }
    expect(cloud.attempts, isEmpty);
  });

  test('回收遇到更新版本时刷新条目而不自动回收云端新版', () async {
    final device = store('trash-stale');
    cloud.publish('lib', [cloud.file('doc', 'a.md', 'original')]);
    await sync(device);
    cloud.publish('lib', [cloud.file('doc', 'a.md', 'newer')]);
    await expectLater(change(device), throwsException);
    await sync(device);
    expect(cloud.accountAttempts.single['base_version'], 1);
    expect(cloud.manifests['lib']!['deleted'], isFalse);
    expect(device.items.single.version, 2);
    expect(read(device, 'a.md'), 'newer');
  });

  test('主动回收遇断网先落盘，账号离开后旧确认不写回', () async {
    final device = store('trash-session');
    cloud.publish('lib', [cloud.file('doc', 'a.md', 'original')]);
    await sync(device);
    cloud.offline = true;
    await expectLater(change(device), throwsException);
    expect(cloud.accountAttempts, isEmpty);
    cloud.offline = false;

    final entered = Completer<void>();
    final release = Completer<void>();
    cloud.beforeAccountAck = () async {
      entered.complete();
      await release.future;
    };
    var current = true;
    final rebooted = LibrarySyncStore(
      directory: p.join(temp.path, 'trash-session'),
    );
    final old = sync(rebooted, current: () => current);
    await entered.future;
    current = false;
    release.complete();
    await old;
    expect(rebooted.items.single.deleted, isFalse);
    final original = cloud.accountAttempts.single;
    cloud.beforeAccountAck = null;
    await sync(rebooted);
    expect(cloud.accountAttempts, [original, original]);
    expect(rebooted.items.single.deleted, isTrue);
  });

  Future<void> resolve(
    LibrarySyncStore device, {
    required bool useCloud,
    String? localCopyName,
  }) => device.resolveConflict(
    libraryId: 'lib',
    useCloud: useCloud,
    localCopyName: localCopyName,
    serverUrl: cloud.url,
    token: 'device',
    isCurrent: () => true,
  );

  test('采用旁本前检查是否已有新版，不向原库上传本机修改', () async {
    final device = store('resolve-cloud');
    cloud.publish('lib', [cloud.file('doc', 'a.md', 'original')]);
    await sync(device);
    final local = write(contentDir(device.roots.single), 'a.md', 'local');
    cloud.publish('lib', [cloud.file('doc', 'a.md', 'remote')]);
    await sync(device);
    expect(device.items.single.hasConflict, isTrue);
    cloud.publish('lib', [cloud.file('doc', 'a.md', 'newer')]);
    await expectLater(resolve(device, useCloud: true), throwsStateError);
    expect(device.items.single.version, 3);
    expect(device.items.single.hasConflict, isTrue);
    expect(read(device, 'a.md'), 'local');

    await resolve(device, useCloud: true);
    expect(device.items.single.hasConflict, isFalse);
    expect(read(device, 'a.md'), 'newer');
    expect(File(local).readAsStringSync(), 'local');
    await sync(device);
    expect(cloud.committed, isEmpty);
  });

  for (final deleted in [false, true]) {
    test('云端${deleted ? '回收' : '修改'}后把本机编辑另存为独立库', () async {
      final device = store('resolve-local');
      cloud.publish('lib', [cloud.file('doc', 'a.md', 'original')]);
      await sync(device);
      final old = write(contentDir(device.roots.single), 'a.md', 'local');
      if (deleted) {
        await change(device);
      } else {
        cloud.publish('lib', [cloud.file('doc', 'a.md', 'remote')]);
        await sync(device);
      }
      final selected = device.items.single;
      expect(selected.deleted, deleted);
      expect(selected.hasConflict, isTrue);
      expect(selected.localRoot, p.dirname(old));
      expect(device.conflicts.single.cloudRoot == null, deleted);
      expect(read(device, 'a.md'), 'local');

      final attemptsBeforeFork = cloud.attempts.length;
      await resolve(device, useCloud: false, localCopyName: '个人副本');
      final original = device.items.firstWhere(
        (item) => item.libraryId == 'lib',
      );
      final copy = device.items.singleWhere((item) => item.libraryId != 'lib');
      expect(original.deleted, deleted);
      expect(original.hasConflict, isFalse);
      expect(copy.version, 0);
      expect(copy.name, '个人副本');
      expect(File(p.join(copy.localRoot!, 'a.md')).readAsStringSync(), 'local');
      expect(File(old).readAsStringSync(), 'local');
      if (!deleted) {
        expect(
          File(p.join(original.localRoot!, 'a.md')).readAsStringSync(),
          'remote',
        );
      }
      await sync(device);
      expect(cloud.attempts.skip(attemptsBeforeFork).map((entry) => entry['library_id']).toSet(), {
        copy.libraryId,
      });
      expect(cloud.manifests['lib']!['version'], 2);
      expect(cloud.manifests[copy.libraryId]!['version'], 1);
    });
  }

  test('不沿目录链接纳管或上传', () async {
    final device = store('links');
    final another = p.join(temp.path, 'another');
    write(another, 'private.md', 'private data');
    final dir = p.join(temp.path, 'links', 'library');
    Directory(dir).createSync();
    Link(p.join(dir, 'nested')).createSync(another);
    await expectLater(
      device.manage(libraryDir: dir, name: '资料'),
      throwsFormatException,
    );
    expect(cloud.uploads, isEmpty);
  });

  test('会话失效后旧拉取不写入，重入仍可同步', () async {
    final device = store('fifth');
    cloud.publish('lib', [cloud.file('doc', 'a.md', 'text')]);
    final entered = Completer<void>();
    final release = Completer<void>();
    cloud.beforePull = () async {
      entered.complete();
      await release.future;
    };
    var current = true;
    final old = sync(device, current: () => current);
    await entered.future;
    current = false;
    release.complete();
    await old;
    expect(device.roots, isEmpty);
    expect(cloud.downloads, isEmpty);
    cloud.beforePull = null;
    await sync(device);
    expect(read(device, 'a.md'), 'text');
  });

  Future<LibrarySyncStore> external(String dir) async {
    final space = Directory(p.join(temp.path, 'spaces', 'device'))..createSync(recursive: true);
    final device = LibrarySyncStore(directory: space.path);
    await device.bindLibraryById(libraryId: 'notes', libraryDir: dir, name: '笔记');
    await sync(device);
    return device;
  }

  for (final recycled in [true, false]) {
    test('外部目录${recycled ? "回收后恢复" : "下载过程中"}保留新增、修改和冲突旁本', () async {
      final dir = p.join(temp.path, 'documents', 'notes');
      final original = write(dir, 'original.md', 'first');
      final device = await external(dir);
      void change() {
        write(dir, 'original.md', 'local edits');
        write(dir, 'appendix.bin', 'local addition');
      }
      if (recycled) {
        final saved = (cloud.manifests['notes']!['files'] as List).cast<Json>();
        cloud.publish('notes', [], deleted: true);
        await sync(device);
        expect(device.items.single.deleted, isTrue);
        change();
        cloud.publish('notes', saved);
      } else {
        cloud.publish('notes', [cloud.file('doc', 'original.md', 'remote edits')]);
        cloud.beforeDownload = (_) async => change();
      }
      await sync(device);
      expect(File(original).readAsStringSync(), 'local edits');
      expect(File(p.join(dir, 'appendix.bin')).readAsStringSync(), 'local addition');
      expect(device.conflicts.single.localRoot, isNotNull);
      expect(device.conflicts.single.cloudRoot, isNotNull);
      await sync(device);
      expect(File(p.join(dir, 'appendix.bin')).existsSync(), isTrue);
    });
  }

  test('拒绝同 ID 另一个目录，移除上级目录解绑所有子库并保留磁盘及云端', () async {
    final parent = p.join(temp.path, 'documents');
    final dir = p.join(parent, 'notes');
    final other = p.join(parent, 'another');
    final original = write(dir, 'test.md', 'first');
    write(other, 'new.md', 'second');
    final device = await external(dir);
    await expectLater(device.bindLibraryById(libraryId: 'notes', libraryDir: other, name: '笔记'), throwsStateError);
    await device.bindLibraryById(libraryId: 'more', libraryDir: other, name: '其他');
    await sync(device);
    await device.detachLocalDirectory(parent);
    write(dir, 'test.md', 'detached');
    write(other, 'new.md', 'also detached');
    cloud.publish('notes', [cloud.file('doc', 'test.md', 'cloud')]);
    await sync(device);
    expect(File(original).readAsStringSync(), 'detached');
    expect(cloud.uploads, hasLength(2));
    expect(cloud.manifests.keys, unorderedEquals(['notes', 'more']));
  });

  test('并行多库共用相同附件，一库失败不影响其他库发布，重试不重复传输', () async {
    final device = store('parallel');
    final common = cloud.file('common', 'photo.bin', 'shared');
    cloud.publish('broken', [cloud.file('one', 'broken.md', 'fail')]);
    cloud.publish('a', [common]);
    cloud.publish('b', [common]);
    cloud.refuseDownload = digest('fail');
    await expectLater(sync(device), throwsA(anything));
    expect(device.items.map((r) => r.libraryId), containsAll(['a','b']));
    expect(cloud.downloads.where((h) => h == digest('shared')), hasLength(1));
    cloud.refuseDownload = null;
    await sync(device);
    expect(device.items, hasLength(3));
    expect(cloud.downloads.where((h) => h == digest('shared')), hasLength(1));
  });

  test('100 个混合大小文件串并行对照，传输受限且所有摘要一致', () async {
    cloud.latency = const Duration(milliseconds: 20);
    final bodies = List.generate(100, (i) => 'doc-$i-${"a" * (i * 95)}');
    cloud.publish('docs', [for (var i = 0; i < bodies.length; i++) cloud.file('f$i', '$i.md', bodies[i])]);
    for (final serial in [true, false]) {
      final device = store(serial ? 'serial' : 'parallel');
      cloud.peak = 0;
      cloud.downloads.clear();
      final sw = Stopwatch()..start();
      final before = ProcessInfo.currentRss;
      await device.sync(serverUrl: cloud.url, token: 'device', isCurrent: () => true, serial: serial);
      sw.stop();
      final after = ProcessInfo.currentRss;
      expect(cloud.downloads.toSet(), hasLength(100));
      expect(cloud.peak, serial ? equals(1) : inInclusiveRange(2, 8));
      for (var i = 0; i < bodies.length; i++) {
        expect(read(device, '$i.md'), bodies[i]);
      }
      // ignore: avoid_print
      print('100 文件 serial=$serial elapsedMs=${sw.elapsedMilliseconds} peak=${cloud.peak} rssBefore=$before rssAfter=$after');
    }
  });

  test('按文档库 ID 绑定外部文件夹：双端同 ID 双向同步、不重复挂载且双端同改触发冲突保护', () async {
    expect(LibrarySyncStore.canonicalSyncId('android-roadmap-v4'), 'android-roadmap-v4');
    final zhId1 = LibrarySyncStore.canonicalSyncId('Android 配套教程');
    final zhId2 = LibrarySyncStore.canonicalSyncId('Android 配套教程');
    expect(zhId1, zhId2);
    expect(zhId1, startsWith('lib-'));

    // 注意：两个设备的账号空间都在 temp/spaces/<dev> 下，外部目录在 temp/external_<dev> 下
    final dirA = Directory(p.join(temp.path, 'spaces', 'devA'))..createSync(recursive: true);
    final dirB = Directory(p.join(temp.path, 'spaces', 'devB'))..createSync(recursive: true);
    final spaceA = LibrarySyncStore(directory: dirA.path);
    final spaceB = LibrarySyncStore(directory: dirB.path);
    final extA = p.join(temp.path, 'external_A', 'android-roadmap-v4');
    final extB = p.join(temp.path, 'external_B', 'android-roadmap-v4');

    write(extA, '00.md', '# 总纲 v1');
    write(extA, '.git/config', 'ignored git metadata');
    write(extB, '00.md', '# 总纲 v1');

    // 1. 设备 A 绑定外部目录并推送到云端（v1）
    final idA = await spaceA.bindLibraryById(
      libraryId: 'android-roadmap-v4',
      libraryDir: extA,
      name: 'Android 路线',
    );
    expect(idA, 'android-roadmap-v4');
    await sync(spaceA);
    expect(cloud.manifests['android-roadmap-v4']?['version'], 1);

    // 2. 设备 B 绑定同 ID 外部目录（初始内容相同），首次同步应自动对齐到 v1，无冲突且不额外挂载重复库
    final idB = await spaceB.bindLibraryById(
      libraryId: 'android-roadmap-v4',
      libraryDir: extB,
      name: 'Android 路线',
    );
    expect(idB, 'android-roadmap-v4');
    await sync(spaceB);
    expect(spaceB.conflicts, isEmpty);
    expect(spaceB.roots, isEmpty);
    expect(spaceB.items.single.version, 1);

    // 3. 设备 A 在外部文件夹新增教程并修改 00.md，推送到云端（v2）
    write(extA, '00.md', '# 总纲 v2');
    write(extA, 'tutorials/w01.md', '# W01 教程');
    await sync(spaceA);
    expect(cloud.manifests['android-roadmap-v4']?['version'], 2);

    // 4. 设备 B 同步后，外部文件夹 extB 自动落盘收到新版 00.md 和 tutorials/w01.md
    await sync(spaceB);
    expect(spaceB.conflicts, isEmpty);
    expect(File(p.join(extB, '00.md')).readAsStringSync(), '# 总纲 v2');
    expect(File(p.join(extB, 'tutorials', 'w01.md')).readAsStringSync(), '# W01 教程');

    // 5. 双端同时修改 00.md：A 先推送到 v3，B 同步应检测到冲突并保留本地修改不静默覆盖
    write(extA, '00.md', '# A 端新版');
    write(extB, '00.md', '# B 端本地改动');
    await sync(spaceA);
    expect(cloud.manifests['android-roadmap-v4']?['version'], 3);

    await sync(spaceB);
    expect(spaceB.conflicts, hasLength(1));
    expect(spaceB.conflicts.single.libraryId, 'android-roadmap-v4');
    expect(File(p.join(extB, '00.md')).readAsStringSync(), '# B 端本地改动');
  });
}
