import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../../core/atomic_file.dart';
import '../../core/learning_database.dart';
import '../../core/paths.dart';
import '../library/library_sync_store.dart';
import '../settings/credential_store.dart';
import 'sync_client.dart';
import 'sync_controller.dart' show legacySyncTokenTarget, syncTokenTarget;

/// 本地资料的归属。每次激活都会创建新对象，可用引用区分会话。
class AccountSpace {
  AccountSpace._(
    AppPaths paths, {
    this.serverUrl = '',
    this.accountId,
    this.accountName,
  }) : key = accountId == null
           ? 'offline'
           : sha256
                 .convert(utf8.encode(jsonEncode([serverUrl, accountId])))
                 .toString() {
    directory = p.join(paths.accountSpacesDir, key);
  }

  final String key;
  late final String directory;
  final String serverUrl;
  final String? accountId;
  final String? accountName;

  bool get isBound => accountId != null;
  String get learningDbFile => p.join(directory, 'learning.db');
  String get dbFile => p.join(directory, 'fldoc.db');
  String get libraryDir => p.join(directory, 'library');
  String get packageDir => p.join(directory, 'imported_packages');
  String get uiStateFile => p.join(directory, 'state.json');
}

class AccountSpaces extends ChangeNotifier {
  AccountSpaces._(this._paths, this._credentials);

  final AppPaths _paths;
  final CredentialStore _credentials;
  final _saved = <String, AccountSpace>{};
  late AccountSpace _active;

  AccountSpace get active => _active;
  AccountSpace get offline => AccountSpace._(_paths);
  List<AccountSpace> get savedAccounts => List.unmodifiable(_saved.values);

  /// 更换 active 引用前同步停止旧会话；回调不得再次切换空间。
  VoidCallback? onDeactivate;

  bool isCurrent(AccountSpace space) => identical(_active, space);

  static AccountSpaces open(AppPaths paths, CredentialStore credentials) {
    final spaces = AccountSpaces._(paths, credentials);
    Directory(paths.accountSpacesDir).createSync(recursive: true);
    spaces._active = AccountSpace._(paths);
    spaces._ensureDirectories(spaces._active);
    final file = paths.accountSpacesFile;
    final loaded = AtomicFile.readWithBackupFallback(
      file,
      isValid: _validRegistry,
    );
    if (loaded != null ||
        File(file).existsSync() ||
        File('$file.bak').existsSync()) {
      if (loaded == null || !_validRegistry(loaded.text)) {
        throw const FormatException('账号空间清单损坏');
      }
      final registry = jsonDecode(loaded.text) as Map<String, dynamic>;
      for (final row in registry['accounts'] as List) {
        final space = AccountSpace._(
          paths,
          serverUrl: row['serverUrl'] as String,
          accountId: row['accountId'] as String,
          accountName: row['accountName'] as String?,
        );
        final interrupted = Directory(p.join(paths.accountSpacesDir, '.remove-${space.key}'));
        if (!Directory(space.directory).existsSync() && interrupted.existsSync()) {
          interrupted.renameSync(space.directory);
        }
        if (File(space.learningDbFile).existsSync()) {
          spaces._saved[space.key] = space;
        }
      }
      final selected = spaces._saved[registry['active']];
      if (selected != null) spaces._active = spaces._newSession(selected);
      spaces._ensureDirectories(spaces._active);
    } else {
      spaces._migrateLegacy();
      spaces._persist(spaces.active, spaces._saved);
    }
    return spaces;
  }

  bool _pairing = false;

  Future<void> pair(SyncClient client, String url, String code, String name) async {
    if (_pairing) throw StateError('另一个配对请求正在进行');
    _pairing = true;
    final origin = active;
    try {
      final result = await client.pair(serverUrl: url, code: code, deviceName: name);
      // 配对码已消费，界面销毁也必须保存结果。期间若用户已切换账号，保留当前选择。
      addOrUpdateBinding(url, result, deviceName: name, activate: isCurrent(origin));
    } finally {
      _pairing = false;
    }
  }

  void addOrUpdateBinding(
    String normalizedUrl,
    PairResult result, {
    required String deviceName,
    bool activate = true,
  }) {
    if (normalizeServerUrl(normalizedUrl).isEmpty ||
        result.accountId.trim().isEmpty ||
        result.deviceId.trim().isEmpty ||
        result.token.isEmpty) {
      throw ArgumentError('同步服务地址或配对结果无效');
    }
    final space = AccountSpace._(
      _paths,
      serverUrl: normalizeServerUrl(normalizedUrl),
      accountId: result.accountId,
      accountName: result.accountName,
    );
    _ensureDirectories(space);
    final db = LearningDatabase.open(space.learningDbFile);
    try {
      db.transaction(() {
        final previous = _readBinding(db.db);
        if (previous != null && previous.key != space.key) {
          throw StateError('学习库不属于该账号');
        }
        db.setMeta('server_url', space.serverUrl);
        db.setMeta('account_id', result.accountId);
        db.setMeta('account_name', result.accountName);
        db.setMeta('device_id', result.deviceId);
        db.setMeta('device_name', deviceName);
        if (db.meta('cursor') == null) db.setMeta('cursor', '0');
        _credentials.write(
          syncTokenTarget(space.serverUrl, result.accountId),
          result.token,
        );
      });
    } finally {
      db.close();
    }
    final saved = {..._saved, space.key: space};
    if (activate || space.key == _active.key) {
      _select(space, saved);
    } else {
      _persist(_active, saved);
      _saved[space.key] = space;
      notifyListeners();
    }
  }

  void switchTo(AccountSpace space) {
    if (space.key == _active.key) return;
    if (!space.isBound) {
      signOut();
      return;
    }
    final saved = _saved[space.key];
    if (saved == null) throw StateError('未保存该账号');
    _select(saved, _saved);
  }

  void signOut() {
    if (_active.isBound) _select(AccountSpace._(_paths), _saved);
  }

  int pendingCount(AccountSpace space) {
    final local = space.isBound ? _saved[space.key] : AccountSpace._(_paths);
    if (local == null || !File(local.learningDbFile).existsSync()) return 0;
    final db = sqlite3.open(local.learningDbFile, mode: OpenMode.readOnly);
    try {
      // 避免重复统计已在冲突表中的 outbox 项。
      return db.select('''
SELECT (SELECT COUNT(*) FROM sync_outbox AS o WHERE state <> 'conflict' OR NOT EXISTS (
  SELECT 1 FROM sync_conflict AS c WHERE c.entity = o.entity AND c.record_id = o.record_id
)) + (SELECT COUNT(*) FROM sync_conflict) AS n
''').single['n']
          as int;
    } finally {
      db.close();
    }
  }

  String pendingSummary(AccountSpace space) {
    String count(String path, String sql) {
      if (!File(path).existsSync()) return '未知';
      try {
        final db = sqlite3.open(path, mode: OpenMode.readOnly);
        try {
          return db.select(sql).single.values.first.toString();
        } finally {
          db.close();
        }
      } on SqliteException {
        return '未知';
      }
    }

    final learning = count(space.learningDbFile, "SELECT COUNT(*) FROM sync_outbox WHERE state <> 'conflict'");
    final conflicts = count(space.learningDbFile, 'SELECT COUNT(*) FROM sync_conflict');
    final messages = count(space.dbFile, "SELECT COUNT(*) FROM library_activity_outbox WHERE kind='chat_message'");
    final reading = count(space.dbFile, "SELECT COUNT(*) FROM library_activity_outbox WHERE kind='reading_position'");
    var documents = '未知';
    try {
      final store = LibrarySyncStore(directory: space.directory, accountId: space.accountId);
      documents = '待处理 ${store.pendingCount} 个库，文档冲突 ${store.conflicts.length} 个，'
          '未上传文件数${store.hasLocalSources ? "未知（未重新扫描）" : "待核实"}';
    } catch (_) {
      // 清单不可读时不能视作已同步。
    }
    return '学习记录 $learning 条，学习冲突 $conflicts 条\n问答 $messages 条，阅读位置 $reading 条\n资料：$documents';
  }

  void remove(AccountSpace space) {
    if (!space.isBound || space.key == active.key) {
      throw StateError('只能移除非活跃账号');
    }
    final saved = _saved[space.key];
    if (saved == null) return;
    final dir = Directory(saved.directory);
    final staging = Directory(p.join(_paths.accountSpacesDir, '.remove-${saved.key}'));
    // 先移动整个目录；失败时不递归删除一部分仍处于使用状态的账号库。
    if (dir.existsSync()) dir.renameSync(staging.path);
    try {
      final id = saved.accountId!;
      final learningFile = p.join(staging.path, 'learning.db');
      var legacyUrl = saved.serverUrl;
      if (File(learningFile).existsSync()) {
        final db = sqlite3.open(learningFile, mode: OpenMode.readOnly);
        try {
          final rows = db.select("SELECT value FROM sync_meta WHERE key='legacy_server_url'");
          if (rows.isNotEmpty) legacyUrl = rows.first['value'] as String;
        } finally {
          db.close();
        }
      }
      _credentials.delete(legacySyncTokenTarget(legacyUrl, id));
      _credentials.delete(syncTokenTarget(saved.serverUrl, id));
      final remaining = {..._saved}..remove(saved.key);
      _persist(_active, remaining);
    } catch (_) {
      if (staging.existsSync() && !dir.existsSync()) staging.renameSync(dir.path);
      rethrow;
    }
    _saved.remove(saved.key);
    if (staging.existsSync()) staging.deleteSync(recursive: true);
    notifyListeners();
  }

  void _select(AccountSpace space, Map<String, AccountSpace> saved) {
    final next = _newSession(space);
    _ensureDirectories(next);
    _persist(next, saved);
    onDeactivate?.call();
    if (!identical(_saved, saved)) {
      _saved
        ..clear()
        ..addAll(saved);
    }
    _active = next;
    notifyListeners();
  }

  AccountSpace _newSession(AccountSpace space) => AccountSpace._(
    _paths,
    serverUrl: space.serverUrl,
    accountId: space.accountId,
    accountName: space.accountName,
  );

  void _ensureDirectories(AccountSpace space) {
    Directory(space.libraryDir).createSync(recursive: true);
    Directory(space.packageDir).createSync(recursive: true);
  }

  void _persist(AccountSpace selected, Map<String, AccountSpace> saved) {
    AtomicFile.writeStringSync(
      _paths.accountSpacesFile,
      jsonEncode({
        'version': 1,
        'active': selected.key,
        'accounts': [
          for (final space in saved.values)
            {
              'serverUrl': space.serverUrl,
              'accountId': space.accountId,
              'accountName': space.accountName,
            },
        ],
      }),
      keepBackup: true,
    );
  }

  static bool _validRegistry(String text) {
    try {
      final value = jsonDecode(text);
      if (value is! Map ||
          value['version'] != 1 ||
          value['active'] is! String) {
        return false;
      }
      final rows = value['accounts'];
      return rows is List &&
          rows.every((row) {
            if (row is! Map) return false;
            final url = row['serverUrl'];
            final id = row['accountId'];
            final name = row['accountName'];
            return url is String &&
                url.isNotEmpty &&
                url == normalizeServerUrl(url) &&
                id is String &&
                id.trim().isNotEmpty &&
                (name == null || name is String);
          });
    } on FormatException {
      return false;
    }
  }

  void _migrateLegacy() {
    final offline = _active;
    _copyLegacy(_paths.learningDbFile, (snapshot) {
      final bound = _readBinding(snapshot);
      if (bound == null) {
        if (_tableExists(snapshot, 'sync_meta')) {
          snapshot.execute('DELETE FROM sync_meta');
        }
        return offline.learningDbFile;
      }
      _ensureDirectories(bound);
      _saved[bound.key] = bound;
      final legacyUrl = snapshot.select("SELECT value FROM sync_meta WHERE key='server_url'").single['value'] as String;
      final target = syncTokenTarget(bound.serverUrl, bound.accountId!);
      final token = _credentials.read(target) ?? _credentials.read(legacySyncTokenTarget(legacyUrl, bound.accountId!));
      snapshot.execute("INSERT OR REPLACE INTO sync_meta(key,value) VALUES ('legacy_server_url',?), ('server_url',?)", [legacyUrl, bound.serverUrl]);
      if (token != null && token.isNotEmpty) {
        _credentials.write(target, token);
        _active = _newSession(bound);
      }
      return bound.learningDbFile;
    });
    // 旧文档库没有账号标记，即使学习库已配对也只能留在离线空间。
    _copyLegacy(_paths.dbFile, (_) => offline.dbFile);
  }

  AccountSpace? _readBinding(Database db) {
    if (!_tableExists(db, 'sync_meta')) return null;
    final values = {
      for (final row in db.select('SELECT key, value FROM sync_meta'))
        row['key'] as String: row['value'] as String?,
    };
    final url = normalizeServerUrl(values['server_url'] ?? '');
    final id = values['account_id'];
    if (url.isEmpty ||
        id == null ||
        id.trim().isEmpty ||
        !(values['device_id']?.trim().isNotEmpty ?? false)) {
      return null;
    }
    return AccountSpace._(
      _paths,
      serverUrl: url,
      accountId: id,
      accountName: values['account_name'],
    );
  }

  void _copyLegacy(String sourcePath, String Function(Database) destination) {
    if (!File(sourcePath).existsSync()) return;
    final staging = Directory(_paths.accountSpacesDir)
        .createTempSync('.legacy-');
    final copy = File(p.join(staging.path, p.basename(sourcePath)));
    try {
      final source = sqlite3.open(sourcePath, mode: OpenMode.readOnly);
      late final Map<String, int> expected;
      try {
        source.execute('PRAGMA busy_timeout=5000');
        final before = source
            .select('PRAGMA data_version')
            .single['data_version'];
        source.execute('BEGIN');
        expected = _tableCounts(source);
        source.execute('COMMIT');
        // VACUUM INTO 使用 SQLite 的一致快照，包含已提交但仍在 WAL 的页。
        source.execute('VACUUM INTO ?', [copy.path]);
        if (source.select('PRAGMA data_version').single['data_version'] !=
            before) {
          throw StateError('迁移过程中旧库发生写入，请重试');
        }
      } finally {
        source.close();
      }
      final snapshot = sqlite3.open(copy.path, mode: OpenMode.readWrite);
      late final String target;
      try {
        if (!mapEquals(expected, _tableCounts(snapshot)) ||
            snapshot
                .select('PRAGMA quick_check')
                .any((row) => row.values.single != 'ok')) {
          throw StateError('旧库快照核对失败');
        }
        target = destination(snapshot);
      } finally {
        snapshot.close();
      }
      if (FileSystemEntity.typeSync(target, followLinks: false) ==
          FileSystemEntityType.notFound) {
        copy.renameSync(target);
      }
    } finally {
      staging.deleteSync(recursive: true);
    }
  }

  static bool _tableExists(Database db, String name) => db.select(
    "SELECT 1 FROM sqlite_schema WHERE type='table' AND name=?",
    [name],
  ).isNotEmpty;

  static Map<String, int> _tableCounts(Database db) {
    final counts = <String, int>{};
    for (final row in db.select(
      "SELECT name FROM sqlite_schema WHERE type='table' AND name NOT GLOB 'sqlite_*'",
    )) {
      final name = row['name'] as String;
      final quoted = '"${name.replaceAll('"', '""')}"';
      counts[name] =
          db.select('SELECT COUNT(*) AS n FROM $quoted').single['n'] as int;
    }
    return counts;
  }
}
