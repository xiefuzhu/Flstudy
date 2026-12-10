import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import 'library_blob_client.dart';

typedef _Json = Map<String, dynamic>;

typedef LibrarySyncItem = ({
  String libraryId,
  String name,
  int version,
  bool deleted,
  DateTime? expiresAt,
  String? localRoot,
  bool hasConflict,
});

/// [directory] 是整个账号空间；受管资料必须已经复制到该空间内。
/// 同一账号目录的实例串行执行，调用方应把 isCurrent 绑定到会话代次。
class LibrarySyncStore {
  LibrarySyncStore({required String directory, this.accountId})
    : _directory = p.normalize(p.absolute(directory));

  final String _directory;
  final String? accountId;
  static const _private = 'library_sync';
  static const _ignoredExternalNames = {
    '.git',
    '.hg',
    '.svn',
    '.ds_store',
    'thumbs.db',
    'desktop.ini',
  };
  static final _tails = <String, Future<void>>{};
  static final _random = Random.secure();
  static final _id = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]{0,119}$');

  /// 将文档库自身 ID（如 manifest.json 的 `id` 或目录名）映射为服务端合法且跨端一致的同步 ID。
  static String canonicalSyncId(String rawId) {
    final trimmed = rawId.trim();
    if (trimmed.isNotEmpty &&
        !_invalidText.hasMatch(trimmed) &&
        _id.hasMatch(trimmed)) {
      return trimmed;
    }
    final digest = sha256.convert(utf8.encode(trimmed.isEmpty ? 'library' : trimmed)).toString();
    return 'lib-${digest.substring(0, 16)}';
  }
  static final _sha = RegExp(r'^[0-9a-f]{64}$');
  static final _invalidText = RegExp(
    r'[\x00-\x1f\x7f-\x9f\uD800-\uDFFF]',
    unicode: true,
  );
  static final _invalidSegment = RegExp(r'[<>:"|?*\\]');
  static final _device = RegExp(
    r'^(?:con|prn|aux|nul|conin\$|conout\$|(?:com|lpt)[1-9¹²³])(?:\.|$)',
    caseSensitive: false,
  );

  /// 云端下载且已完整发布的扫描根；已绑定本机外部文件夹的库直接由外部文件夹展示，不重复挂载。
  List<String> get roots => [
    for (final row in _rows(_load()))
      if (row['external'] == null)
        if (row['published'] case final String relative)
          if (_dir(_target(relative))) p.dirname(_display(relative)),
  ];

  /// 被下载版本替换或已在云端回收的原纳管目录。扫描时应排除；文件仍保留。
  List<String> get hiddenRoots => [
    for (final row in _rows(_load()))
      if (row['managed'] case final String relative)
        if (row['published'] != null || row['deleted'] == true || row['external'] != null)
          _display(relative),
  ];

  /// 账号状态以最近收到的云端清单为准；冲突时本机位置仍指向本机副本。
  List<LibrarySyncItem> get items => [
    for (final row in _rows(_load())) _item(row),
  ];

  List<({String libraryId, String libraryName, String fileId, String path})> documents({String? directory}) => [
    for (final row in _rows(_load()))
      if (row['deleted'] != true && row['conflict'] == null && _number(row['version']) > 0 &&
          (directory == null || (_resolvedDir(row) != null && p.equals(p.normalize(directory), _resolvedDir(row)!))))
        for (final file in _files(row))
          if (const {'.md', '.markdown', '.mdown', '.mdx'}.contains(p.extension(file.path).toLowerCase()))
            (libraryId: row['id'] as String, libraryName: row['name'] as String, fileId: file.id, path: file.path),
  ];

  ({String libraryId, String fileId})? documentAt(String absolutePath) {
    final normalized = p.normalize(absolutePath);
    for (final row in _rows(_load())) {
      final rootDir = _resolvedDir(row);
      if (rootDir == null || !p.isWithin(rootDir, normalized)) continue;
      final relative = p.split(p.relative(normalized, from: rootDir)).join('/');
      for (final file in _files(row)) {
        if (file.path == relative) return (libraryId: row['id'] as String, fileId: file.id);
      }
    }
    return null;
  }

  String? documentPath(String libraryId, String fileId) {
    final row = _libraries(_load())[libraryId] as _Json?;
    if (row == null) return null;
    final rootDir = _resolvedDir(row);
    if (rootDir == null) return null;
    for (final file in _files(row)) {
      final full = p.joinAll([rootDir, ...file.path.split('/')]);
      if (file.id == fileId && FileSystemEntity.typeSync(full, followLinks: false) == FileSystemEntityType.file) {
        return full;
      }
    }
    return null;
  }

  LibrarySyncItem _item(_Json row) {
    final cloud = _cloudState(row);
    final localDir = _resolvedDir(row);
    return (
      libraryId: row['id'] as String,
      name: cloud['name'] as String,
      version: _number(cloud['version']),
      deleted: cloud['deleted'] == true,
      expiresAt: _expiresAt(cloud),
      localRoot: localDir != null && Directory(localDir).existsSync() ? localDir : null,
      hasConflict: row['conflict'] != null,
    );
  }

  List<
    ({
      String libraryId,
      String name,
      String? localRoot,
      String? cloudRoot,
      String code,
    })
  >
  get conflicts => [
    for (final row in _rows(_load()))
      if (row['conflict'] case final _Json conflict)
        (
          libraryId: row['id'] as String,
          name: row['name'] as String,
          localRoot: _resolvedDir(row),
          cloudRoot: conflict['root'] == null
              ? null
              : _display(conflict['root'] as String),
          code: conflict['code'] as String,
        ),
  ];

  Future<void> manage({
    required String libraryDir,
    required String name,
    bool Function()? isCurrent,
  }) => _serial(() async {
    _check(isCurrent);
    final root = p.normalize(p.absolute(libraryDir));
    if (!p.isWithin(_directory, root)) throw ArgumentError('纳管资料不在当前账号目录内');
    final relative = p.split(p.relative(root, from: _directory)).join('/');
    _validatePath(relative);
    if (relative.split('/').first.toLowerCase() == _private ||
        !_dir(_target(relative))) {
      throw ArgumentError('纳管目录无效');
    }
    _validateName(name);
    final state = _load();
    for (final row in _rows(state)) {
      if (row['managed'] case final String existing) {
        final old = _display(existing);
        if (p.equals(old, root)) return;
        if (p.isWithin(old, root) || p.isWithin(root, old)) {
          throw ArgumentError('纳管的知识库目录不能嵌套');
        }
      }
    }
    await _scan(relative, isCurrent);
    final id = _newId();
    _libraries(state)[id] = <String, dynamic>{
      'id': id,
      'name': name,
      'managed': relative,
      'version': 0,
      'files': <dynamic>[],
    };
    _save(state, isCurrent);
  });

  /// 按确定性文档库 ID 绑定同步目录（支持账号内目录或用户指定的任意本机外部文件夹）。
  /// 只要两端文档库 ID 一致，即自动关联到同一云端知识库进行双向同步。
  Future<String> bindLibraryById({
    required String libraryId,
    required String libraryDir,
    required String name,
    bool Function()? isCurrent,
  }) async {
    var resolvedId = canonicalSyncId(libraryId);
    await _serial(() async {
      _check(isCurrent);
      final id = resolvedId;
      _validateName(name);
      final root = p.normalize(p.absolute(libraryDir));
      if (FileSystemEntity.typeSync(root, followLinks: false) !=
          FileSystemEntityType.directory) {
        throw ArgumentError('文档库目录不存在或不是普通目录：$root');
      }

      final insideOwn = p.isWithin(_directory, root);
      final accountsParent = p.normalize(p.dirname(_directory));
      // 严禁跨账号绑定其他账号私有空间目录
      if (!insideOwn &&
          (p.equals(root, accountsParent) ||
              p.equals(root, _directory) ||
              p.isWithin(accountsParent, root) ||
              p.isWithin(root, accountsParent))) {
        throw ArgumentError('禁止绑定其他账号空间目录');
      }

      String? relativeInside;
      if (insideOwn) {
        relativeInside = p.split(p.relative(root, from: _directory)).join('/');
        _validatePath(relativeInside);
        if (relativeInside.split('/').first.toLowerCase() == _private) {
          // 跳过云端发布缓存目录自身，避免把缓存目录重复当成独立来源绑定
          return;
        }
      }

      final state = _load();
      // 若该路径已被旧的随机 ID 纳管，保持原映射不重复新建
      for (final other in _rows(state)) {
        final otherId = other['id'] as String;
        if (otherId == id) continue;
        final otherDir = _resolvedDir(other);
        if (otherDir != null && p.equals(otherDir, root)) {
          resolvedId = otherId;
          return;
        }
      }

      final existing = _libraries(state)[id] as _Json?;
      if (existing != null) {
        var changed = false;
        if (insideOwn) {
          if (existing['managed'] != relativeInside) {
            existing['managed'] = relativeInside;
            changed = true;
          }
        } else {
          if (existing['external'] != root) {
            existing['external'] = root;
            changed = true;
          }
        }
        if (existing['name'] != name && _number(existing['version']) == 0) {
          existing['name'] = name;
          changed = true;
        }
        if (changed) _save(state, isCurrent);
        return;
      }

      _libraries(state)[id] = <String, dynamic>{
        'id': id,
        'name': name,
        if (insideOwn) 'managed': relativeInside else 'external': root,
        'version': 0,
        'files': <dynamic>[],
      };
      _save(state, isCurrent);
    });
    return resolvedId;
  }

  /// 解除本机目录与同步清单的绑定；若该条目尚未发布到云端（version == 0），直接移除该条目并清理未发布的本地缓存。
  Future<void> detachLocalDirectory(
    String libraryDir, {
    bool Function()? isCurrent,
  }) => _serial(() async {
    _check(isCurrent);
    final root = p.normalize(p.absolute(libraryDir));
    final state = _load();
    final libs = _libraries(state);
    final toRemove = <String>[];
    final unpublishedToDelete = <String>[];
    var changed = false;
    for (final entry in libs.entries) {
      final row = _object(entry.value);
      var matched = false;
      if (row['external'] case final String ext
          when p.equals(p.normalize(p.absolute(ext)), root)) {
        row.remove('external');
        matched = true;
        changed = true;
      }
      if (row['managed'] case final String rel
          when p.equals(p.normalize(p.absolute(_display(rel))), root)) {
        row.remove('managed');
        matched = true;
        changed = true;
      }
      if (row['published'] case final String rel
          when p.equals(p.normalize(p.absolute(_display(rel))), root)) {
        if (_number(row['version']) == 0) {
          row.remove('published');
          unpublishedToDelete.add(_target(rel));
          matched = true;
          changed = true;
        }
      }
      if (matched &&
          _number(row['version']) == 0 &&
          row['managed'] == null &&
          row['external'] == null &&
          row['published'] == null) {
        toRemove.add(entry.key);
      }
    }
    for (final id in toRemove) {
      libs.remove(id);
      changed = true;
    }
    if (changed) _save(state, isCurrent);
    for (final dirPath in unpublishedToDelete) {
      try {
        final dir = Directory(dirPath);
        if (dir.existsSync()) dir.deleteSync(recursive: true);
        final parent = dir.parent;
        if (parent.existsSync() &&
            p.isWithin(_target('$_private/versions'), parent.path) &&
            parent.listSync(followLinks: false).isEmpty) {
          parent.deleteSync();
        }
      } catch (_) {}
    }
  });

  Future<void> sync({
    required String serverUrl,
    required String token,
    required bool Function() isCurrent,
    void Function(String name, int completed, int total)? onDownload,
  }) => _serial(() async {
    if (!isCurrent()) return;
    final state = _load();
    final remote = _Remote(serverUrl, token, isCurrent, onDownload: onDownload);
    try {
      await _verifyOwner(state, remote);
      for (final row in _rows(state)) {
        if (row['accountChange'] != null) {
          await _replayAccountChange(state, row, remote);
        }
      }
      for (final row in _rows(state)) {
        await _push(state, row, remote);
      }
      await _pull(state, remote);
      // 本机缺失不是云端删除；即使没有新游标，也能从已保存的清单恢复。
      for (final row in _rows(state)) {
        if (row['deleted'] == true ||
            row['version'] == 0 ||
            row['conflict'] != null) {
          continue;
        }
        final scanned = await _scanRow(row, isCurrent);
        final files = _files(row);
        if (scanned != null &&
            (files.every((f) => scanned.containsKey(f.path)) ||
                _upserts(files, scanned).isNotEmpty)) {
          continue;
        }
        final repaired = await _materialize(
          files,
          scanned,
          remote,
          libraryId: row['id'] as String,
          name: row['name'] as String,
        );
        final latest = await _scanRow(row, isCurrent);
        if (latest != null && _upserts(files, latest).isNotEmpty) continue;
        row['published'] = repaired;
        if (row['external'] case final String extDir) {
          await _applyPublishedToExternal(repaired, extDir, files, isCurrent);
        }
        _save(state, isCurrent);
      }
    } catch (_) {
      if (isCurrent()) rethrow;
    } finally {
      remote.close();
    }
  });

  /// 回收或恢复已知云端版本；离线时保留原操作供下次同步重放。
  Future<void> changeAccountLibrary({
    required String libraryId,
    required bool restore,
    required String serverUrl,
    required String token,
    required bool Function() isCurrent,
    int? expectedVersion,
  }) async {
    _check(isCurrent);
    final selected = _requireLibrary(_load(), libraryId);
    final version =
        expectedVersion ?? _number(_cloudState(selected)['version']);
    final kind = restore ? 'restore' : 'trash';
    await _serial(() async {
      _check(isCurrent);
      final state = _load();
      final row = _requireLibrary(state, libraryId);
      final remote = _Remote(serverUrl, token, isCurrent);
      var created = false;
      try {
        // 已绑定的账号空间在断网时也先保存意图，但发送前仍须验证凭据。
        if (state['owner'] case final String owner) {
          _checkOwner(state, remote, (jsonDecode(owner) as List)[1]);
        } else {
          await _verifyOwner(state, remote);
        }
        final pending = row['accountChange'] as _Json?;
        if (pending != null) {
          if (pending['kind'] != kind) {
            throw StateError('请先同步尚未确认的回收或恢复操作');
          }
        } else {
          final cloud = _cloudState(row);
          if (version != _number(cloud['version'])) {
            throw StateError('知识库状态已更新，请重新确认操作');
          }
          if (version == 0) throw StateError('知识库尚未发布到账号');
          if ((cloud['deleted'] == true) != restore) return;
          row['accountChange'] = <String, dynamic>{
            'kind': kind,
            'request': <String, dynamic>{
              'op_id': _newId(),
              'library_id': libraryId,
              'base_version': version,
            },
          };
          _save(state, isCurrent);
          created = true;
        }
        try {
          await _verifyOwner(state, remote);
        } on _OwnerMismatch {
          if (created) {
            row.remove('accountChange');
            _save(state, isCurrent);
          }
          rethrow;
        }
        final rejected = await _replayAccountChange(state, row, remote);
        _check(isCurrent);
        if (rejected != null) throw rejected;
      } finally {
        remote.close();
      }
    });
  }

  Future<_RemoteError?> _replayAccountChange(
    _Json state,
    _Json row,
    _Remote remote,
  ) async {
    final change = _object(row['accountChange']);
    final request = _object(change['request']);
    final kind = change['kind'] as String;
    final id = row['id'] as String;
    _Json result;
    try {
      result = await remote.request('POST', '/v1/library/$kind', body: request);
    } on _RemoteError catch (e) {
      if (!(e.status == 409 &&
              (e.code == 'version_conflict' || e.code == 'state_conflict')) &&
          !(e.status == 410 && e.code == 'trash_expired') &&
          !(e.status == 404 && e.code == 'library_not_found')) {
        rethrow;
      }
      // 不基于服务端新版本自动重建操作；先更新可见状态，再由本人确认。
      if (e.body['current'] case final _Json current) {
        final version = _number(current['version']);
        if (version > 0) {
          await _fetchManifest(state, id, remote, minVersion: version);
        }
      }
      row.remove('accountChange');
      _save(state, remote.current);
      return e;
    }
    final version = _number(result['version']);
    if (result['op_id'] != request['op_id'] ||
        result['library_id'] != id ||
        result['deleted'] != (kind == 'trash') ||
        version != _number(request['base_version']) + 1) {
      throw const FormatException('回收或恢复确认与待处理操作不匹配');
    }
    // 确认可能来自重放；此时原确认之后还可能有更新，读取最新清单。
    await _fetchManifest(state, id, remote, minVersion: version);
    row.remove('accountChange');
    _save(state, remote.current);
    return null;
  }

  Future<void> _verifyOwner(_Json state, _Remote remote) async {
    final me = await remote.request('GET', '/v1/me');
    final owner = _checkOwner(state, remote, _object(me['account'])['id']);
    if (state['owner'] == null) {
      state['owner'] = owner;
      _save(state, remote.current);
    }
  }

  String _checkOwner(_Json state, _Remote remote, Object? id) {
    final key = p.basename(_directory);
    final owner = jsonEncode([remote.serverUrl, id]);
    if (id is! String ||
        id.isEmpty ||
        (accountId != null && accountId != id) ||
        (_sha.hasMatch(key) &&
            key != sha256.convert(utf8.encode(owner)).toString()) ||
        (state['owner'] != null && state['owner'] != owner)) {
      throw _OwnerMismatch();
    }
    return owner;
  }

  /// 采用云端旁本；选择本机时先另存独立新库，再让原库采用云端状态。
  /// 新库随下一轮同步上传，不对原云端库提交内容写入。
  Future<void> resolveConflict({
    required String libraryId,
    required bool useCloud,
    required String serverUrl,
    required String token,
    required bool Function() isCurrent,
    String? localCopyName,
    int? expectedVersion,
  }) async {
    _check(isCurrent);
    final selected = _requireLibrary(_load(), libraryId);
    final selectedCloud = _snapshot(selected['conflict'] as _Json?);
    if (selectedCloud == null) throw StateError('请先同步并下载云端冲突旁本');
    final version = expectedVersion ?? _number(selectedCloud['version']);
    await _serial(() async {
      _check(isCurrent);
      final state = _load();
      final row = _requireLibrary(state, libraryId);
      final conflict = row['conflict'] as _Json?;
      final cloud = _snapshot(conflict);
      if (cloud == null || cloud['version'] != version) {
        throw StateError('知识库冲突状态已更新，请重新确认');
      }
      if (row['accountChange'] != null) throw StateError('请先同步待确认的账号操作');
      final remote = _Remote(serverUrl, token, isCurrent);
      try {
        await _verifyOwner(state, remote);
        Future<void> checkRemoteVersion() async {
          final latest = await remote.request(
            'GET',
            '/v1/library/manifest',
            query: {'library_id': libraryId},
          );
          final remoteVersion = _number(latest['version']);
          if (latest['library_id'] != libraryId || remoteVersion < version) {
            throw const FormatException('云端冲突版本无效');
          }
          if (remoteVersion != version) {
            await _fetchManifest(state, libraryId, remote, fetched: latest);
            throw StateError('云端知识库已更新，请查看新版后重新解决冲突');
          }
        }

        await checkRemoteVersion();
        final cloudRoot = conflict!['root'] as String?;
        if (cloud['deleted'] != true) {
          final files = _files(cloud);
          final downloaded = await _scan(cloudRoot, isCurrent);
          if (downloaded == null ||
              downloaded.length != files.length ||
              files.any((file) {
                final local = downloaded[file.path];
                return local?.hash != file.hash || local?.size != file.size;
              })) {
            await _fetchManifest(state, libraryId, remote, minVersion: version);
            throw StateError('云端冲突旁本已重新下载，请确认后重试');
          }
        }
        final fork = useCloud
            ? null
            : await _copyConflict(state, row, localCopyName, isCurrent);
        if (fork != null) await checkRemoteVersion();
        _check(isCurrent);
        _adoptCloud(row, cloud, cloudRoot);
        if (cloudRoot != null) {
          if (row['external'] case final String extDir) {
            await _applyPublishedToExternal(cloudRoot, extDir, _files(cloud), isCurrent);
          }
        }
        if (fork != null) _libraries(state)[fork['id'] as String] = fork;
        // 发布旁本和登记新库一起落盘；旧本机目录留在磁盘，不再加入索引。
        _save(state, isCurrent);
      } finally {
        remote.close();
      }
    });
  }

  Future<_Json> _copyConflict(
    _Json state,
    _Json row,
    String? localCopyName,
    bool Function() current,
  ) async {
    final local = await _scanRow(row, current);
    if (local == null) throw StateError('本机冲突副本已不存在');
    final id = _newId();
    final name = localCopyName?.trim() ?? '本机副本 ${id.substring(0, 8)}';
    _validateName(name);
    final folder = _folderName(name, id);
    if (_rows(state).any((other) {
      final existing = _resolvedDir(other);
      return _cloudState(other)['name'].toString().toLowerCase() ==
              name.toLowerCase() ||
          (existing != null &&
              p.basename(existing).toLowerCase() ==
                  folder.toLowerCase());
    })) {
      throw StateError('本机副本需要使用不同的知识库名称');
    }
    final relative = '$_private/versions/$id/$folder';
    _ensureDir(_target(relative), current);
    for (final entry in local.entries) {
      final path = entry.key;
      final source = entry.value;
      final target = _target('$relative/$path');
      _ensureDir(p.dirname(target), current);
      final file = _Entry(id, path, source.hash, source.size);
      if (!await _copy(source.absolute, target, file, current)) {
        throw StateError('本机副本在复制时发生变化，请重试');
      }
      if (path.toLowerCase() == 'manifest.json') {
        // 契约库的扫描身份来自清单，不来自目录名。
        _check(current);
        final manifest = File(target);
        final json = _object(jsonDecode(manifest.readAsStringSync()));
        manifest.writeAsStringSync(
          jsonEncode({...json, 'id': id, 'name': name}),
          flush: true,
        );
      }
    }
    return <String, dynamic>{
      'id': id,
      'name': name,
      'version': 0,
      'published': relative,
      'files': <dynamic>[],
    };
  }

  Future<void> _push(_Json state, _Json row, _Remote remote) async {
    while (row['conflict'] == null && row['deleted'] != true) {
      var request = row['outbox'] as _Json?;
      if (request == null) {
        final scanned = await _scanRow(row, remote.current);
        if (scanned == null) return;
        final diff = _upserts(_files(row), scanned);
        final base = _number(row['version']);
        // 外部空文件夹尚未产生任何文件时不发起空提交
        if (diff.isEmpty && base == 0 && row['external'] != null && scanned.isEmpty) {
          return;
        }
        if (diff.length > 2000) {
          throw StateError('本次资料变更超过服务器单次发布上限，待同步文件仍保存在本机');
        }
        if (diff.isEmpty && base != 0) return;
        for (final f in diff) {
          if (!await _cache(f, scanned[f.path]!, remote.current)) {
            throw StateError('资料在扫描后发生变化，请重试');
          }
        }
        request = {
          'op_id': _newId(),
          'library_id': row['id'],
          'base_version': base,
          'name': row['name'],
          'upserts': diff.map((f) => f.json).toList(),
          'deletes': <String>[],
        };
        row['outbox'] = request;
        _save(state, remote.current);
      }
      final files = _files(request, key: 'upserts');
      _Json result;
      try {
        // 先重放完整请求：已提交但响应丢失时不依赖本地源文件或 Blob 仍存在。
        try {
          result = await remote.request(
            'POST',
            '/v1/library/commit',
            body: request,
          );
        } on _RemoteError catch (e) {
          if (e.status != 409 || e.code != 'missing_blob') rethrow;
          final missing = (e.body['missing'] as List).map(_hash).toSet();
          for (final f in files) {
            if (!missing.remove(f.hash)) continue;
            final blob = File(_target('$_private/blobs/${f.hash}'));
            if (!_file(blob.path)) throw StateError('待上传的暂存文件丢失');
            await remote.blobs.upload(
              blob,
              hash: f.hash,
              size: f.size,
              isCurrent: remote.current,
            );
          }
          if (missing.isNotEmpty) {
            throw const FormatException('服务端返回了不属于本次操作的 Blob');
          }
          result = await remote.request(
            'POST',
            '/v1/library/commit',
            body: request,
          );
        }
      } on _RemoteError catch (e) {
        if (e.status != 409 || e.code == 'missing_blob') rethrow;
        row['conflict'] = <String, dynamic>{'code': e.code};
        _save(state, remote.current);
        await _retryConflict(state, row, remote);
        return;
      }
      final version = _number(result['version']);
      if (result['op_id'] != request['op_id'] ||
          result['library_id'] != row['id'] ||
          result['deleted'] != false ||
          version != _number(request['base_version']) + 1) {
        throw const FormatException('提交确认与待上传操作不匹配');
      }
      final next = {for (final f in _files(row)) f.id: f};
      for (final f in files) {
        next[f.id] = f;
      }
      row['files'] = next.values.map((f) => f.json).toList();
      row['version'] = version;
      row.remove('outbox');
      _save(state, remote.current);
    }
  }

  Future<void> _pull(_Json state, _Remote remote) async {
    var cursor = _number(state['cursor']);
    final changed = <String, int>{};
    while (true) {
      final page = await remote.request(
        'GET',
        '/v1/library/pull',
        query: {'since': '$cursor'},
      );
      final next = _number(page['cursor']);
      if (next < cursor ||
          (page['more'] == true && next == cursor) ||
          page['more'] is! bool) {
        throw const FormatException('知识库游标无效');
      }
      for (final entry in page['changes'] as List) {
        final change = _object(entry);
        final id = _entityId(change['library_id']);
        final version = _number(change['version']);
        if (version > (changed[id] ?? 0)) changed[id] = version;
      }
      cursor = next;
      if (page['more'] == false) break;
    }
    for (final entry in changed.entries) {
      final row = _libraries(state)[entry.key] as _Json?;
      final conflict = row?['conflict'] as _Json?;
      final snapshot = conflict == null ? row : _snapshot(conflict);
      final known = _number(snapshot?['version'] ?? 0);
      if (known < entry.value) {
        await _fetchManifest(state, entry.key, remote, minVersion: entry.value);
      }
    }
    for (final row in _rows(state)) {
      if (row['conflict'] != null) await _retryConflict(state, row, remote);
    }
    state['cursor'] = cursor;
    _save(state, remote.current);
  }

  Future<void> _retryConflict(_Json state, _Json row, _Remote remote) async {
    final conflict = row['conflict'] as _Json;
    if (_snapshot(conflict) != null) return;
    try {
      await _fetchManifest(state, row['id'] as String, remote);
    } on _RemoteError catch (e) {
      if (e.status != 404) rethrow;
      // 例如首个提交的路径冲突：目前没有可下载的云端旁本。
    }
  }

  Future<void> _fetchManifest(
    _Json state,
    String id,
    _Remote remote, {
    int minVersion = 1,
    _Json? fetched,
  }) async {
    final manifest =
        fetched ??
        await remote.request(
          'GET',
          '/v1/library/manifest',
          query: {'library_id': id},
        );
    final version = _number(manifest['version']);
    if (manifest['library_id'] != id ||
        version < minVersion ||
        manifest['deleted'] is! bool) {
      throw const FormatException('云端清单状态无效');
    }
    final name = manifest['name'] as String;
    _validateName(name);
    final files = _files(manifest);
    final deleted = manifest['deleted'] == true;
    _expiresAt(manifest);
    final row =
        _libraries(state)[id] as _Json? ??
        <String, dynamic>{
          'id': id,
          'name': name,
          'version': 0,
          'files': <dynamic>[],
        };
    final scanned = await _scanRow(row, remote.current);
    final baseline = _files(row);
    // 同 ID 首次建立同步连接且本地文件与云端内容完全一致时，直接对齐基线版本，不误报冲突
    bool matchesCloud(Map<String, _LocalFile>? local) {
      if (local == null || deleted) return false;
      if (local.length != files.length) return false;
      for (final f in files) {
        final lf = local[f.path];
        if (lf == null || lf.hash != f.hash || lf.size != f.size) return false;
      }
      return true;
    }

    bool dirty(Map<String, _LocalFile>? local) {
      if (local == null) return false;
      if (_number(row['version']) == 0 && matchesCloud(local)) return false;
      return _upserts(baseline, local).isNotEmpty;
    }

    // 若之前因首次推送同 ID 冲突标记为 conflict，但拉回云端清单后发现两边内容完全一致，自动解除冲突
    if (row['conflict'] != null && _number(row['version']) == 0 && matchesCloud(scanned)) {
      row.remove('conflict');
      row.remove('outbox');
    }

    // 先记录冲突：旁本传输失败时，本机仍有可查询的冲突提示。
    if (row['conflict'] == null && dirty(scanned)) {
      row['conflict'] = <String, dynamic>{
        'code': deleted ? 'cloud_deleted' : 'version_conflict',
      };
      _libraries(state)[id] = row;
      _save(state, remote.current);
    }
    final published = deleted
        ? null
        : await _materialize(files, scanned, remote, libraryId: id, name: name);
    if (row['conflict'] == null &&
        dirty(await _scanRow(row, remote.current))) {
      row['conflict'] = <String, dynamic>{
        'code': deleted ? 'cloud_deleted' : 'version_conflict',
      };
    }
    if (row['conflict'] case final _Json conflict) {
      if (deleted) conflict['code'] = 'cloud_deleted';
      if (!deleted && conflict['code'] == 'cloud_deleted') {
        conflict['code'] = 'version_conflict';
      }
      conflict['root'] = published;
      conflict['manifest'] = manifest;
    } else {
      _adoptCloud(row, manifest, published);
      if (published != null) {
        if (row['external'] case final String extDir) {
          await _applyPublishedToExternal(published, extDir, files, remote.current);
        }
      }
    }
    _libraries(state)[id] = row;
    _save(state, remote.current);
  }

  Future<String> _materialize(
    List<_Entry> files,
    Map<String, _LocalFile>? local,
    _Remote remote, {
    required String libraryId,
    required String name,
  }) async {
    final candidates = <String, _LocalFile>{
      for (final f in local?.values ?? <_LocalFile>[]) f.hash: f,
    };
    final cache = _target('$_private/blobs');
    _ensureDir(cache, remote.current);
    final verified = <String, File>{};
    final total = files.map((file) => file.hash).toSet().length;
    if (total > 0) remote.onDownload?.call(name, 0, total);
    for (final f in files) {
      if (verified.containsKey(f.hash)) continue;
      final cached = candidates[f.hash];
      if (cached != null) await _cache(f, cached, remote.current);
      verified[f.hash] = await remote.blobs.download(
        hash: f.hash,
        size: f.size,
        storage: Directory(cache),
        isCurrent: remote.current,
      );
      if (remote.current()) remote.onDownload?.call(name, verified.length, total);
    }
    // 标准扫描器读取根目录下的一级子目录；版本变化不改变普通库的目录名。
    final relative =
        '$_private/versions/${_newId()}/${_folderName(name, libraryId)}';
    _ensureDir(_target(relative), remote.current);
    for (final f in files) {
      final target = _target('$relative/${f.path}');
      _ensureDir(p.dirname(target), remote.current);
      if (_file(target)) throw const FormatException('云端清单包含重复文件路径');
      if (!await _copy(verified[f.hash]!.path, target, f, remote.current)) {
        throw StateError('待发布的 Blob 内容发生变化');
      }
    }
    return relative;
  }

  String? _resolvedDir(_Json row) {
    if (row['deleted'] == true) return null;
    if (row['external'] case final String extDir) {
      return p.normalize(extDir);
    }
    final rel = _root(row);
    return rel == null ? null : _display(rel);
  }

  Future<Map<String, _LocalFile>?> _scanRow(
    _Json row,
    bool Function()? current,
  ) async {
    if (row['deleted'] == true) return null;
    if (row['external'] case final String extDir) {
      return _scanExternal(extDir, current);
    }
    return _scan(_root(row), current);
  }

  Future<Map<String, _LocalFile>?> _scanExternal(
    String externalDir,
    bool Function()? current,
  ) async {
    _check(current);
    final root = p.normalize(p.absolute(externalDir));
    if (FileSystemEntity.typeSync(root, followLinks: false) !=
        FileSystemEntityType.directory) {
      return null;
    }
    final result = <String, _LocalFile>{};
    Future<void> walk(String from) async {
      _check(current);
      final children = Directory(from).listSync(followLinks: false)
        ..sort((a, b) => a.path.compareTo(b.path));
      for (final child in children) {
        final baseName = p.basename(child.path);
        if (_ignoredExternalNames.contains(baseName.toLowerCase())) continue;
        final type = FileSystemEntity.typeSync(child.path, followLinks: false);
        if (type == FileSystemEntityType.link) continue;
        final relPath = p.split(p.relative(child.path, from: root)).join('/');
        _validatePath(relPath);
        if (type == FileSystemEntityType.directory) {
          await walk(child.path);
        } else if (type == FileSystemEntityType.file) {
          final file = File(child.path);
          final fp = await LibraryBlobClient.fingerprint(
            file,
            isCurrent: () {
              _check(current);
              return FileSystemEntity.typeSync(file.path, followLinks: false) ==
                  FileSystemEntityType.file;
            },
          );
          result[relPath] = _LocalFile(file.path, fp.hash, fp.size);
        }
      }
    }

    await walk(root);
    _validatePaths(result.keys);
    return result;
  }

  /// 将已校验落盘的云端版本增量同步写入用户指定的本机外部文件夹。
  Future<void> _applyPublishedToExternal(
    String publishedRelative,
    String externalDir,
    List<_Entry> cloudFiles,
    bool Function()? current,
  ) async {
    _check(current);
    final srcRoot = _target(publishedRelative);
    final dstRoot = p.normalize(p.absolute(externalDir));
    Directory(dstRoot).createSync(recursive: true);

    final cloudPaths = <String>{};
    for (final f in cloudFiles) {
      _check(current);
      cloudPaths.add(f.path);
      final srcFile = File(p.joinAll([srcRoot, ...f.path.split('/')]));
      final dstFile = File(p.joinAll([dstRoot, ...f.path.split('/')]));
      if (!srcFile.existsSync()) continue;
      if (dstFile.existsSync()) {
        final fp = await LibraryBlobClient.fingerprint(
          dstFile,
          isCurrent: () {
            _check(current);
            return dstFile.existsSync();
          },
        );
        if (fp.hash == f.hash && fp.size == f.size) continue;
      }
      dstFile.parent.createSync(recursive: true);
      final tempFile = File('${dstFile.path}.${_newId()}.tmp');
      try {
        await srcFile.copy(tempFile.path);
        if (dstFile.existsSync()) dstFile.deleteSync();
        tempFile.renameSync(dstFile.path);
      } finally {
        if (tempFile.existsSync()) tempFile.deleteSync();
      }
    }

    // 清理云端已删除的文件（跳过 .git 等系统元数据）
    final existing = await _scanExternal(dstRoot, current);
    if (existing != null) {
      for (final entry in existing.entries) {
        if (!cloudPaths.contains(entry.key)) {
          final f = File(entry.value.absolute);
          if (f.existsSync()) f.deleteSync();
        }
      }
    }
  }

  Future<Map<String, _LocalFile>?> _scan(
    String? relative,
    bool Function()? current,
  ) async {
    _check(current);
    if (relative == null) return null;
    final root = _target(relative);
    if (!_dir(root)) return null;
    final result = <String, _LocalFile>{};
    Future<void> walk(String from) async {
      _check(current);
      if (!_dir(from)) throw StateError('资料目录在扫描时发生变化');
      final children = Directory(from).listSync(followLinks: false)
        ..sort((a, b) => a.path.compareTo(b.path));
      for (final child in children) {
        final path = p.split(p.relative(child.path, from: root)).join('/');
        _validatePath(path);
        final type = FileSystemEntity.typeSync(child.path, followLinks: false);
        if (type == FileSystemEntityType.directory) {
          await walk(child.path);
        } else if (type == FileSystemEntityType.file) {
          final file = File(child.path);
          final fp = await LibraryBlobClient.fingerprint(
            file,
            isCurrent: () {
              _check(current);
              return _file(file.path);
            },
          );
          result[path] = _LocalFile(file.path, fp.hash, fp.size);
        } else {
          throw const FormatException('资料包含链接或非常规文件');
        }
      }
    }

    await walk(root);
    _validatePaths(result.keys);
    return result;
  }

  List<_Entry> _upserts(List<_Entry> base, Map<String, _LocalFile> local) {
    final byPath = {for (final f in base) f.path: f};
    final byHash = <String, List<_Entry>>{};
    final localCounts = <String, int>{};
    for (final f in base) {
      (byHash[f.hash] ??= []).add(f);
    }
    for (final f in local.values) {
      localCounts.update(f.hash, (n) => n + 1, ifAbsent: () => 1);
    }
    final updates = <_Entry>[];
    for (final e in local.entries) {
      final f = e.value;
      final old = byPath[e.key];
      if (old != null && old.hash == f.hash && old.size == f.size) continue;
      final matches = byHash[f.hash];
      final renamed =
          matches?.length == 1 &&
              localCounts[f.hash] == 1 &&
              !local.containsKey(matches!.single.path)
          ? matches.single
          : null;
      updates.add(
        _Entry(old?.id ?? renamed?.id ?? _newId(), e.key, f.hash, f.size),
      );
    }
    return updates;
  }

  Future<bool> _cache(
    _Entry f,
    _LocalFile local,
    bool Function() current,
  ) async {
    final directory = _target('$_private/blobs');
    _ensureDir(directory, current);
    final target = p.join(directory, f.hash);
    if (_file(target)) {
      final actual = await LibraryBlobClient.fingerprint(
        File(target),
        isCurrent: current,
      );
      if (actual.hash == f.hash && actual.size == f.size) return true;
    }
    final temp = '$target.${_newId()}.tmp';
    try {
      if (!await _copy(local.absolute, temp, f, current)) return false;
      _check(current);
      _file(target);
      File(temp).renameSync(target);
      return true;
    } finally {
      if (current() && _file(temp)) File(temp).deleteSync();
    }
  }

  Future<bool> _copy(
    String from,
    String to,
    _Entry expected,
    bool Function() current,
  ) async {
    _check(current);
    // 源文件可能位于用户显式绑定的外部文档库目录，仅校验其为真实普通文件（非软链）
    if (FileSystemEntity.typeSync(from, followLinks: false) !=
        FileSystemEntityType.file) {
      return false;
    }
    if (_file(to)) throw StateError('暂存目标已存在');
    final destination = File(to)..createSync(exclusive: true);
    final output = destination.openSync(mode: FileMode.write);
    try {
      var size = 0;
      final input = File(from).openSync();
      Stream<List<int>> read() async* {
        try {
          while (true) {
            _check(current);
            final chunk = input.readSync(64 * 1024);
            if (chunk.isEmpty) break;
            yield chunk;
          }
        } finally {
          input.closeSync();
        }
      }

      final bytes = read().map((chunk) {
        _check(current);
        size += chunk.length;
        if (size > expected.size) throw const FormatException('资料超过预期长度');
        output.writeFromSync(chunk);
        return chunk;
      });
      final digest = await sha256.bind(bytes).single;
      _check(current);
      output.flushSync();
      return size == expected.size && digest.toString() == expected.hash;
    } finally {
      output.closeSync();
    }
  }

  Future<void> _serial(Future<void> Function() action) async {
    final path = _base;
    final key = Platform.isWindows ? path.toLowerCase() : path;
    final previous = _tails[key];
    final operation = () async {
      if (previous != null) await previous;
      await action();
    }();
    final tail = operation.then<void>((_) {}, onError: (Object _) {});
    _tails[key] = tail;
    try {
      await operation;
    } finally {
      if (identical(_tails[key], tail)) _tails.remove(key);
    }
  }

  // 账号空间的父目录由应用配置；容许操作系统在该边界外提供目录别名。
  String? _canonicalBase;
  String get _base => _canonicalBase ??= () {
    final parent = Directory(p.dirname(_directory));
    var path = parent.path;
    if (parent.existsSync()) path = parent.resolveSymbolicLinksSync();
    return p.join(path, p.basename(_directory));
  }();

  String _display(String path) => p.joinAll([_directory, ...path.split('/')]);
  String _target(String path) {
    _validatePath(path, maxBytes: 1500);
    return p.joinAll([_base, ...path.split('/')]);
  }

  FileSystemEntityType _type(String path) {
    if (!p.equals(_base, path) && !p.isWithin(_base, path)) {
      throw ArgumentError('路径越过账号边界');
    }
    if (!p.equals(_base, path) && !_dir(p.dirname(path))) {
      return FileSystemEntityType.notFound;
    }
    return FileSystemEntity.typeSync(path, followLinks: false);
  }

  bool _dir(String path) {
    final type = _type(path);
    if (type == FileSystemEntityType.notFound) return false;
    if (type == FileSystemEntityType.directory) return true;
    throw const FormatException('账号路径不是普通目录');
  }

  bool _file(String path) {
    final type = _type(path);
    if (type == FileSystemEntityType.notFound) return false;
    if (type == FileSystemEntityType.file) return true;
    throw const FormatException('账号路径不是普通文件');
  }

  void _ensureDir(String path, bool Function()? current) {
    _check(current);
    if (_dir(path)) return;
    if (!p.equals(_base, path)) _ensureDir(p.dirname(path), current);
    Directory(path).createSync();
  }

  _Json _load() {
    final file = File(_target('$_private/state.json'));
    if (!_file(file.path)) {
      return {'cursor': 0, 'libraries': <String, dynamic>{}};
    }
    return _object(jsonDecode(file.readAsStringSync()));
  }

  void _save(_Json state, bool Function()? current) {
    _check(current);
    final target = _target('$_private/state.json');
    _ensureDir(p.dirname(target), current);
    _file(target);
    final temp = File('$target.${_newId()}.tmp')..createSync(exclusive: true);
    try {
      temp.writeAsStringSync(jsonEncode(state), flush: true);
      temp.renameSync(target);
    } finally {
      if (_file(temp.path)) temp.deleteSync();
    }
  }

  static _Json _libraries(_Json state) => _object(state['libraries']);
  static List<_Json> _rows(_Json state) =>
      _libraries(state).values.map(_object).toList();
  static _Json _requireLibrary(_Json state, String id) =>
      _libraries(state)[_entityId(id)] as _Json? ??
      (throw StateError('当前账号没有此知识库'));
  static _Json? _snapshot(_Json? conflict) => conflict?['manifest'] as _Json?;
  static _Json _cloudState(_Json row) =>
      _snapshot(row['conflict'] as _Json?) ?? row;
  static DateTime? _expiresAt(_Json cloud) => switch (cloud['expires_at']) {
    null => null,
    final String value => DateTime.parse(value),
    _ => throw const FormatException('知识库恢复期限无效'),
  };
  static String? _root(_Json row) => row['deleted'] == true
      ? null
      : (row['published'] ?? row['managed']) as String?;

  static void _adoptCloud(_Json row, _Json manifest, String? published) {
    row.addAll({
      'name': manifest['name'],
      'version': manifest['version'],
      'deleted': manifest['deleted'],
      'expires_at': manifest['expires_at'],
      'published': published,
      'files': manifest['files'],
    });
    row.remove('conflict');
    row.remove('outbox');
  }

  static void _check(bool Function()? current) {
    if (current != null && !current()) throw StateError('知识库同步会话已失效');
  }

  static String _newId() => List.generate(
    16,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  static _Json _object(Object? value) =>
      value is _Json ? value : throw const FormatException('预期 JSON 对象');
  static int _number(Object? value) =>
      value is int && value >= 0 && value <= 9007199254740991
      ? value
      : throw const FormatException('无效的清单数字');
  static String _entityId(Object? value) =>
      value is String && !_invalidText.hasMatch(value) && _id.hasMatch(value)
      ? value
      : throw const FormatException('无效的清单 ID');
  static String _hash(Object? value) =>
      value is String && value.length == 64 && _sha.hasMatch(value)
      ? value
      : throw const FormatException('无效的文件摘要');
  static void _validateName(String name) {
    if (name.trim().isEmpty ||
        utf8.encode(name).length > 240 ||
        _invalidText.hasMatch(name)) {
      throw const FormatException('知识库名称无效');
    }
  }

  static void _validatePath(String path, {int maxBytes = 1024}) {
    if (_invalidText.hasMatch(path) ||
        utf8.encode(path).length > maxBytes ||
        path
            .split('/')
            .any(
              (part) =>
                  part.isEmpty ||
                  part.endsWith('.') ||
                  part.endsWith(' ') ||
                  _invalidSegment.hasMatch(part) ||
                  _device.hasMatch(part.replaceAll(RegExp(r' +(?=\.)'), '')) ||
                  utf8.encode(part).length > 255,
            )) {
      throw const FormatException('清单路径无效');
    }
  }

  static String _folderName(String name, String libraryId) {
    final trimmed = name.trim();
    if (trimmed.startsWith('.') || trimmed.contains('/')) return libraryId;
    try {
      _validatePath(trimmed);
      return trimmed;
    } on FormatException {
      return libraryId;
    }
  }

  static void _validatePaths(Iterable<String> paths) {
    final keys = <String>{};
    for (final path in paths) {
      _validatePath(path);
      if (!keys.add(path.toLowerCase())) {
        throw const FormatException('清单包含重复路径');
      }
    }
    for (final key in keys) {
      for (
        var slash = key.indexOf('/');
        slash >= 0;
        slash = key.indexOf('/', slash + 1)
      ) {
        if (keys.contains(key.substring(0, slash))) {
          throw const FormatException('清单路径同时是文件和目录');
        }
      }
    }
  }

  static List<_Entry> _files(_Json row, {String key = 'files'}) {
    final ids = <String>{};
    final files = [
      for (final json in row[key] as List) _Entry.fromJson(_object(json)),
    ];
    for (final f in files) {
      if (!ids.add(f.id)) throw const FormatException('清单包含重复文件 ID');
    }
    _validatePaths(files.map((f) => f.path));
    return files;
  }
}

class _Entry {
  const _Entry(this.id, this.path, this.hash, this.size);
  factory _Entry.fromJson(_Json json) => _Entry(
    LibrarySyncStore._entityId(json['id']),
    json['path'] as String,
    LibrarySyncStore._hash(json['sha256']),
    LibrarySyncStore._number(json['size']),
  );
  final String id, path, hash;
  final int size;
  _Json get json => {'id': id, 'path': path, 'sha256': hash, 'size': size};
}

class _LocalFile {
  const _LocalFile(this.absolute, this.hash, this.size);
  final String absolute, hash;
  final int size;
}

class _OwnerMismatch extends StateError {
  _OwnerMismatch() : super('知识库同步凭据不属于此账号空间');
}

class _RemoteError implements Exception {
  const _RemoteError(this.status, this.body);
  final int status;
  final _Json body;
  String get code => body['code'] as String? ?? 'commit_conflict';
  @override
  String toString() => '知识库同步请求失败（HTTP $status，$code）';
}

class _Remote {
  _Remote(String url, this.token, this.current, {this.onDownload})
    : serverUrl = url.trim().replaceFirst(RegExp(r'/+$'), '') {
    blobs = LibraryBlobClient(serverUrl: serverUrl, token: token);
    _server = Uri.parse(serverUrl);
  }

  final String serverUrl, token;
  final bool Function() current;
  final void Function(String name, int completed, int total)? onDownload;
  late final LibraryBlobClient blobs;
  late final Uri _server;
  final _http = http.Client();

  Future<_Json> request(
    String method,
    String path, {
    Map<String, String>? query,
    _Json? body,
  }) async {
    LibrarySyncStore._check(current);
    final request = http.Request(
      method,
      _server.replace(path: '${_server.path}$path', queryParameters: query),
    );
    request.followRedirects = false;
    request.headers['authorization'] = 'Bearer $token';
    if (body != null) {
      request.headers['content-type'] = 'application/json';
      request.body = jsonEncode(body);
    }
    final response = await _http
        .send(request)
        .then(http.Response.fromStream)
        .timeout(const Duration(seconds: 30));
    LibrarySyncStore._check(current);
    if (response.statusCode != 200) {
      _Json detail = {};
      try {
        detail = LibrarySyncStore._object(
          jsonDecode(utf8.decode(response.bodyBytes)),
        );
      } on FormatException {
        // 代理生成的错误页可能不是 JSON。
      }
      throw _RemoteError(response.statusCode, detail);
    }
    return LibrarySyncStore._object(
      jsonDecode(utf8.decode(response.bodyBytes)),
    );
  }

  void close() => _http.close();
}
