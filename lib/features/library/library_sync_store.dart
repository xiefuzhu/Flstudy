import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import 'library_blob_client.dart';
import 'library_sync_coordinator.dart';
import 'library_transfer_queue.dart';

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
/// 同一库的发布有序，不同库并行。仅在主 Isolate 同步提交清单快照。
class LibrarySyncStore {
  LibrarySyncStore({required String directory, this.accountId})
    : _directory = p.normalize(p.absolute(directory));

  final String _directory;
  final String? accountId;
  static const _private = 'library_sync';
  static const ignoredExternalNames = {
    '.flstudy-recovery',
    '.git',
    '.hg',
    '.svn',
    '.ds_store',
    'thumbs.db',
    'desktop.ini',
  };
  static final _tails = <String, Future<void>>{};
  static final _random = Random.secure();
  static final _live = <String, ({_Json data, int users})>{};
  static final _active = <String, Set<LibrarySyncCoordinator>>{};
  static final _generation = <String, int>{};
  static final _jobKey = Object();
  String get _key => Platform.isWindows ? _base.toLowerCase() : _base;
  LibrarySyncCoordinator? get _job => Zone.current[_jobKey] as LibrarySyncCoordinator?;

  void cancelTransfers() {
    _generation[_key] = (_generation[_key] ?? 0) + 1;
    for (final task in _active[_key] ?? <LibrarySyncCoordinator>{}) {
      task.close();
    }
  }

  int get pendingCount => _rows(_load()).where((r) =>
      r['accountChange'] != null || r['outbox'] != null || r['conflict'] != null ||
      r['version'] == 0).length;
  bool get hasLocalSources => _rows(_load()).any((r) =>
      r['deleted'] != true && _resolvedDir(r) != null);

  Future<void> reconcileRoots(List<String> roots, bool Function() current) async {
    final stale = _rows(_load()).map((r) => r['external']).whereType<String>()
        .where((dir) => !roots.any((root) => p.equals(root, dir) || p.isWithin(root, dir))).toSet();
    for (final dir in stale) {
      await detachLocalDirectory(dir, isCurrent: current);
    }
  }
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
    final localDir = _resolvedDir(row) ?? (row['conflict'] == null ? null : row['external'] as String?);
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
          localRoot: _resolvedDir(row) ?? row['external'] as String?,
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
        final prior = existing['external'] as String? ??
            (existing['managed'] == null ? null : _display(existing['managed'] as String));
        if (prior != null && !p.equals(prior, root)) {
          throw StateError('知识库「$name」已有同 ID 的目录，请先移除原绑定或为另一个库设置不同 ID');
        }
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
  }) async {
    _check(isCurrent);
    cancelTransfers();
    await _serial(() async {
    _check(isCurrent);
    final root = p.normalize(p.absolute(libraryDir));
    final state = _load();
    final libs = _libraries(state);
    final toRemove = <String>[];
    var changed = false;
    for (final entry in libs.entries) {
      final row = _object(entry.value);
      var matched = false;
      if (row['external'] case final String ext
          when p.equals(p.normalize(p.absolute(ext)), root) || p.isWithin(root, ext)) {
        row.remove('external');
        // 用户移除来源后不再重放从该路径生成的待传清单。
        row.remove('outbox');
        matched = true;
        changed = true;
      }
      if (row['managed'] case final String rel
          when p.equals(p.normalize(p.absolute(_display(rel))), root) || p.isWithin(root, _display(rel))) {
        row.remove('managed');
        row.remove('outbox');
        matched = true;
        changed = true;
      }
      if (row['published'] case final String rel
          when p.equals(p.normalize(p.absolute(_display(rel))), root)) {
        if (_number(row['version']) == 0) {
          row.remove('published');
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
    }, lane: 'sync');
  }

  Future<void> sync({
    required String serverUrl,
    required String token,
    required bool Function() isCurrent,
    void Function(String name, int completed, int total)? onDownload,
    void Function(Map<String, LibraryTransferProgress>)? onProgress,
    Set<String>? changedDirs,
    Set<String>? onlyIds,
    bool pullOnly = false,
    bool tablet = false,
    bool serial = false,
  }) {
    final generation = _generation[_key] ?? 0;
    return _serial(() async {
      final job = _job!;
      bool current() => !job.cancelled && generation == (_generation[_key] ?? 0) && isCurrent();
      if (!current()) return;
      final state = _load();
      final remote = _Remote(serverUrl, token, current, onDownload: onDownload, job: job);
      try {
        await _verifyOwner(state, remote);
        final local = _rows(state).where((row) {
          if (onlyIds != null) return onlyIds.contains(row['id']);
          if (row['accountChange'] != null || row['outbox'] != null) return true;
          if (pullOnly) return false;
          final dir = _resolvedDir(row);
          return changedDirs == null || (dir != null && changedDirs.any((item) =>
              p.equals(item, dir) || p.isWithin(dir, item) || p.isWithin(item, dir)));
        }).map((row) => row['id'] as String).toList();
        await job.libraries(local, (id) => _name(state, id), (id) => _serial(() async {
          final row = _libraries(state)[id] as _Json?;
          if (row == null) return;
          if (row['accountChange'] != null) await _replayAccountChange(state, row, remote);
          await _push(state, row, remote);
        }, lane: 'lib:$id'));
        _check(current);
        await _pull(state, remote);
        _check(current);
        if (job.errors.isNotEmpty) throw job.errors.values.first;
      } catch (_) {
        if (current()) rethrow;
      } finally {
        remote.close();
      }
    }, lane: 'sync', tablet: tablet, serial: serial, onProgress: onProgress);
  }

  String _name(_Json state, String id) =>
      (_libraries(state)[id] as _Json?)?['name'] as String? ?? id;

  Future<void> _repair(_Json state, _Json row, _Remote remote,
      Map<String, _LocalFile>? scanned, List<_Entry> files) async {
    if (scanned != null && files.every((f) => scanned.containsKey(f.path))) return;
    final repaired = await _materialize(files, scanned, remote,
        libraryId: row['id'] as String, name: row['name'] as String);
    final latest = await _scanRow(row, remote.current);
    if (latest != null && _upserts(files, latest).isNotEmpty) return;
    if (row['external'] case final String extDir) {
      await _applyPublishedToExternal(repaired, extDir, files, remote.current, files);
    }
    _check(remote.current);
    row['published'] = repaired;
    _save(state, remote.current);
  }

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
      final remote = _Remote(serverUrl, token, () => !_job!.cancelled && isCurrent(), job: _job!);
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
    }, lane: 'lib:$libraryId');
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
    remote.staged = (me['capabilities'] as Map?)?['staged_library_commit'] == true;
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
      final remote = _Remote(serverUrl, token, () => !_job!.cancelled && isCurrent(), job: _job!);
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
        final baseline = _files(row);
        if (cloudRoot != null) {
          if (row['external'] case final String extDir) {
            final approved = await _scanExternal(extDir, isCurrent);
            await _applyPublishedToExternal(cloudRoot, extDir, _files(cloud), isCurrent, baseline, approved: approved);
          }
        }
        _check(isCurrent);
        _adoptCloud(row, cloud, cloudRoot);
        if (fork != null) _libraries(state)[fork['id'] as String] = fork;
        // 发布旁本和登记新库一起落盘；旧本机目录留在磁盘，不再加入索引。
        _save(state, isCurrent);
      } finally {
        remote.close();
      }
    }, lane: 'lib:$libraryId');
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
        final existing = _files(row);
        if (scanned == null) {
          if (_number(row['version']) > 0) await _repair(state, row, remote, scanned, existing);
          return;
        }
        final diff = await _calculateDiff(existing, scanned, remote.current);
        final base = _number(row['version']);
        // 外部空文件夹尚未产生任何文件时不发起空提交
        if (diff.isEmpty && base == 0 && row['external'] != null && scanned.isEmpty) {
          return;
        }
        if (diff.length > 2000 && !remote.staged) {
          throw StateError('本次变更超过 2000 个文件，请升级服务端，待同步文件仍保存在本机');
        }
        if (diff.isEmpty && base != 0) {
          await _repair(state, row, remote, scanned, existing);
          return;
        }
        final unique = {for (final f in diff) f.hash: f};
        await parallelFiles(unique.values, remote.job.workers.size, (f) async {
          if (!await remote.job.cache(f.hash, () => _cache(f, scanned[f.path]!, remote.current))) {
            throw StateError('资料在扫描后发生变化，请重试');
          }
        });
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
          result = await remote.commit(request);
        } on _RemoteError catch (e) {
          if (e.status != 409 || e.code != 'missing_blob') rethrow;
          final missing = (e.body['missing'] as List).map(_hash).toSet();
          final needed = [for (final f in files) if (missing.remove(f.hash)) f];
          final id = row['id'] as String;
          var completed = 0, bytes = 0;
          remote.job.report(id, row['name'] as String, '上传中', total: needed.length);
          await parallelFiles(needed, remote.job.uploads.limit, (f) async {
            final blob = File(_target('$_private/blobs/${f.hash}'));
            if (!_file(blob.path)) throw StateError('待上传的暂存文件丢失');
            await remote.job.upload(f.hash, remote.current, () => remote.blobs.upload(
              blob, hash: f.hash, size: f.size, isCurrent: remote.current,
              onBytes: (n) {
                bytes += n;
                remote.job.report(id, row['name'] as String, '上传中', completed: completed, total: needed.length, bytes: bytes);
              },
            ));
            remote.job.report(id, row['name'] as String, '上传中',
                completed: ++completed, total: needed.length, bytes: bytes);
          });
          if (missing.isNotEmpty) {
            throw const FormatException('服务端返回了不属于本次操作的 Blob');
          }
          result = await remote.commit(request);
        }
      } on _RemoteError catch (e) {
        if (e.status != 409 || {'missing_blob', 'missing_parts'}.contains(e.code)) rethrow;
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
    final ids = {...changed.keys, for (final row in _rows(state)) if (row['conflict'] != null) row['id'] as String};
    await remote.job.libraries(ids, (id) => _name(state, id), (id) => _serial(() async {
      final row = _libraries(state)[id] as _Json?;
      final conflict = row?['conflict'] as _Json?;
      final snapshot = conflict == null ? row : _snapshot(conflict);
      final known = _number(snapshot?['version'] ?? 0);
      final version = changed[id] ?? 0;
      if (known < version) {
        await _fetchManifest(state, id, remote, minVersion: version);
      } else if (row != null && conflict != null) {
        await _retryConflict(state, row, remote);
      }
    }, lane: 'lib:$id'));
    // 失败时保留原游标，已完成的库由各自版本去重。
    if (remote.job.errors.isEmpty) {
      _check(remote.current);
      state['cursor'] = cursor;
      _save(state, remote.current);
    }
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
      if (published != null) {
        if (row['external'] case final String extDir) {
          await _applyPublishedToExternal(published, extDir, files, remote.current, baseline);
        }
      }
      _check(remote.current);
      _adoptCloud(row, manifest, published);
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
    final unique = {for (final file in files) file.hash: file};
    var bytes = 0;
    remote.job.report(libraryId, name, '下载中', total: total);
    await parallelFiles(unique.values, remote.job.downloads.limit, (f) async {
      verified[f.hash] = await remote.job.downloads.transfer<File>(f.hash, remote.current, () =>
          remote.job.cache(f.hash, () async {
            final cached = candidates[f.hash];
            if (cached != null) await _cache(f, cached, remote.current);
            return remote.blobs.download(hash: f.hash, size: f.size, storage: Directory(cache),
                isCurrent: remote.current, onBytes: (n) {
                  bytes += n;
                  remote.job.report(libraryId, name, '下载中', completed: verified.length, total: total, bytes: bytes);
                });
          }));
      _check(remote.current);
      remote.job.report(libraryId, name, '下载中', completed: verified.length, total: total, bytes: bytes);
      remote.onDownload?.call(name, verified.length, total);
    });
    // 标准扫描器读取根目录下的一级子目录；版本变化不改变普通库的目录名。
    final relative =
        '$_private/versions/${_newId()}/${_folderName(name, libraryId)}';
    _ensureDir(_target(relative), remote.current);
    await parallelFiles(files, remote.job.workers.size, (f) async {
      final target = _target('$relative/${f.path}');
      _ensureDir(p.dirname(target), remote.current);
      if (_file(target)) throw const FormatException('云端清单包含重复文件路径');
      if (!await _copy(verified[f.hash]!.path, target, f, remote.current)) {
        throw StateError('待发布的 Blob 内容发生变化');
      }
    });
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
    if (row['external'] case final String extDir) {
      return _scanExternal(extDir, current);
    }
    return _scan(_root(row), current);
  }

  Future<Map<String, _LocalFile>?> _scanExternal(String directory, bool Function()? current) =>
      _scanFiles(p.normalize(p.absolute(directory)), current, external: true);

  Future<Map<String, _LocalFile>?> _scan(String? relative, bool Function()? current) async {
    if (relative == null || !_dir(_target(relative))) return null;
    return _scanFiles(_target(relative), current, external: false);
  }

  Future<Map<String, _LocalFile>?> _scanFiles(String root, bool Function()? current, {required bool external}) async {
    _check(current);
    if (FileSystemEntity.typeSync(root, followLinks: false) != FileSystemEntityType.directory) return null;
    final workers = _job!.workers;
    final paths = await workers.list(root, ignoredExternalNames, external, current);
    _validatePaths(paths.map((file) => file.name));
    final files = <String, _LocalFile>{};
    await parallelFiles(paths, workers.size, (entry) async {
      if (!external && !_file(entry.path)) throw StateError('资料在扫描期间发生变化');
      final fp = await workers.digest(entry.path, current);
      files[entry.name] = _LocalFile(entry.path, fp.hash, fp.size);
    });
    return {for (final file in paths) file.name: files[file.name]!};
  }

  /// 只允许普通文件和普通目录，不能沿用户目录中的链接发布文件。
  static void _ensureExternalParent(String root, String path) {
    if (!p.isWithin(root, path)) throw StateError('写入路径超出绑定范围');
    var dir = root;
    for (final segment in ['', ...(p.split(p.relative(path, from: root))..removeLast())]) {
      if (segment.isNotEmpty) dir = p.join(dir, segment);
      final type = FileSystemEntity.typeSync(dir, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        Directory(dir).createSync();
      } else if (type != FileSystemEntityType.directory) {
        throw StateError('本机目录已变化，请确认目录绑定');
      }
    }
  }

  /// 在同卷的排除目录内准备新文件，旧版本保留可恢复副本。未知文件绝不批量清理。
  Future<void> _applyPublishedToExternal(
    String publishedRelative, String externalDir, List<_Entry> cloudFiles,
    bool Function()? current, List<_Entry> baseline, {Map<String, _LocalFile>? approved}
  ) async {
    final root = p.normalize(p.absolute(externalDir));
    final previous = {for (final file in baseline) file.path: file};
    final cloud = {for (final file in cloudFiles) file.path: file};
    final backup = p.join(root, '.flstudy-recovery', _newId());
    final workers = _job!.workers;
    for (final path in {...cloud.keys, ...previous.keys}) {
      _check(current);
      if (path.split('/').any((part) => ignoredExternalNames.contains(part.toLowerCase()))) {
        throw StateError('云端文件与本机保留目录冲突');
      }
      final segments = path.split('/');
      final file = File(p.joinAll([root, ...segments]));
      final incoming = cloud[path];
      final prior = previous[path];
      final local = approved?[path];
      final expected = approved == null || incoming == null ? prior?.hash : local?.hash;
      _ensureExternalParent(root, file.path);
      final type = FileSystemEntity.typeSync(file.path, followLinks: false);
      if (type != FileSystemEntityType.notFound && type != FileSystemEntityType.file) {
        throw StateError('本机存在同名目录或链接，请保留本机修改后重试');
      }
      final exists = type == FileSystemEntityType.file;
      if (!exists && incoming == null) continue;
      if (exists) {
        final actual = await workers.digest(file.path, current);
        if (actual.hash == incoming?.hash) continue;
        if (actual.hash != expected) {
          if (incoming == null) continue;
          throw StateError('本机文件已改变，已保留修改，请重新同步');
        }
      }
      final history = File(p.joinAll([backup, 'original', ...segments]));
      final staged = File(p.join(backup, 'next', _newId()));
      _ensureExternalParent(root, history.path);
      if (incoming != null) {
        _ensureExternalParent(root, staged.path);
        final copied = await workers.digest(_target('$publishedRelative/$path'), current, copyTo: staged.path);
        if (copied.hash != incoming.hash || copied.size != incoming.size) throw StateError('暂存文件校验失败');
      }
      _check(current);
      _ensureExternalParent(root, file.path);
      if (exists) {
        final checked = await workers.digest(file.path, current);
        if (checked.hash != expected) throw StateError('写入前发现本机修改，请重试');
      }
      _check(current);
      _ensureExternalParent(root, file.path);
      _ensureExternalParent(root, history.path);
      if (FileSystemEntity.typeSync(file.path, followLinks: false) != type) throw StateError('写入前本机路径已变化');
      if (exists) file.renameSync(history.path);
      var reserved = false;
      try {
        if (incoming != null) {
          // 独占创建可防止检查和替换之间产生的新文件被覆盖。
          file.createSync(exclusive: true);
          reserved = true;
          staged.renameSync(file.path);
        }
      } catch (_) {
        if (reserved && FileSystemEntity.typeSync(file.path, followLinks: false) == FileSystemEntityType.file &&
            file.lengthSync() == 0) {
          file.deleteSync();
        }
        if (exists && FileSystemEntity.typeSync(file.path, followLinks: false) == FileSystemEntityType.notFound) {
          history.renameSync(file.path);
        }
        rethrow;
      }
    }
  }

  Future<List<_Entry>> _calculateDiff(List<_Entry> base, Map<String, _LocalFile> files, bool Function() current) =>
      _job!.workers.calculate(() => _upserts(base, files), current);

  static List<_Entry> _upserts(List<_Entry> base, Map<String, _LocalFile> local) {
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
      final actual = await _job!.workers.digest(target, current);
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
    final actual = await _job!.workers.digest(from, current, copyTo: to);
    return actual.hash == expected.hash && actual.size == expected.size;
  }

  Future<void> _serial(Future<void> Function() action, {
    String lane = 'bindings', bool tablet = false, bool serial = false,
    void Function(Map<String, LibraryTransferProgress>)? onProgress,
  }) async {
    final root = _key;
    final key = '$root\u0000$lane';
    final previous = _tails[key];
    final finished = Completer<void>();
    _tails[key] = finished.future;
    try {
      if (previous != null) await previous;
      if (_job != null) return await action();
      final job = LibrarySyncCoordinator(tablet: tablet, serial: serial, onProgress: onProgress);
      final holder = _live[root];
      _live[root] = (data: holder?.data ?? _load(), users: (holder?.users ?? 0) + 1);
      (_active[root] ??= {}).add(job);
      try {
        await runZoned(action, zoneValues: {_jobKey: job});
      } finally {
        final active = _live[root]!;
        if (active.users == 1) {
          _live.remove(root);
        } else {
          _live[root] = (data: active.data, users: active.users - 1);
        }
        _active[root]!.remove(job);
        if (_active[root]!.isEmpty) _active.remove(root);
        job.close();
      }
    } finally {
      finished.complete();
      if (identical(_tails[key], finished.future)) _tails.remove(key);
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
    final shared = _live[_key];
    if (_job != null && shared != null) return shared.data;
    final file = File(_target('$_private/state.json'));
    if (!_file(file.path)) {
      return {'cursor': 0, 'libraries': <String, dynamic>{}};
    }
    return _object(jsonDecode(file.readAsStringSync()));
  }

  void _save(_Json state, bool Function()? current) {
    _check(current);
    if (_job?.cancelled == true) throw StateError('资料同步任务已取消');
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
      // 回收期内云端只返回空清单，保留最后一次可读版本用于恢复时的三方比较。
      'files': manifest['deleted'] == true ? row['files'] : manifest['files'],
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
  _Remote(String url, this.token, this.current, {this.onDownload, required this.job})
    : serverUrl = url.trim().replaceFirst(RegExp(r'/+$'), '') {
    blobs = LibraryBlobClient(serverUrl: serverUrl, token: token, workers: job.workers, sharedClient: _http);
    job.abortNetwork = _http.close;
    _server = Uri.parse(serverUrl);
  }

  final LibrarySyncCoordinator job;
  bool staged = false;
  final String serverUrl, token;
  final bool Function() current;
  final void Function(String name, int completed, int total)? onDownload;
  late final LibraryBlobClient blobs;
  late final Uri _server;
  final _http = http.Client();

  Future<_Json> commit(_Json operation) async {
    final files = (operation['upserts'] as List).cast<_Json>();
    if (files.length <= 2000 && utf8.encode(jsonEncode(operation)).length < 2 * 1024 * 1024) {
      return request('POST', '/v1/library/commit', body: operation);
    }
    if (!staged) throw StateError('请升级同步服务后发布大型清单，已保留本机改动');
    final chunks = <List<_Json>>[];
    var chunk = <_Json>[];
    var bytes = 0;
    for (final file in files) {
      final size = utf8.encode(jsonEncode(file)).length + 1;
      if (chunk.length == 1000 || bytes + size > 1900 * 1024) {
        chunks.add(chunk);
        chunk = [];
        bytes = 0;
      }
      chunk.add(file);
      bytes += size;
    }
    chunks.add(chunk);
    final count = chunks.length;
    final header = <String, dynamic>{
      'op_id': operation['op_id'], 'library_id': operation['library_id'],
      'base_version': operation['base_version'], 'part_count': count,
    };
    for (var i = 0; i < count; i++) {
      final result = await request('POST', '/v1/library/stage', body: {
        ...header, 'part_index': i, 'name': operation['name'], 'deletes': <String>[],
        'upserts': chunks[i],
      });
      if (result['op_id'] != operation['op_id'] || result['part_index'] != i ||
          result['part_count'] != count || result['staged'] != true) {
        throw const FormatException('分批清单确认不一致');
      }
    }
    return request('POST', '/v1/library/publish', body: header);
  }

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

  void close() {
    job.abortNetwork = null;
    _http.close();
  }
}
