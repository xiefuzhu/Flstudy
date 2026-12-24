import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:sqlite3/sqlite3.dart';

/// 可同步实体的表定义。所有同步表都有 `id TEXT PRIMARY KEY`、`server_version`、`deleted`、`updated_at`，
/// 业务列与同步 JSON 字段同名（snake_case），服务端原样保存在 `records.data`。
class SyncEntity {
  const SyncEntity(this.name, this.columns);

  /// 实体名同时也是本地表名。
  final String name;

  /// 业务列（不含 id 和同步元数据列）。
  final List<String> columns;
}

const kSyncEntities = <SyncEntity>[
  SyncEntity('plan_version', ['title', 'source_md', 'parsed_json', 'is_sample', 'imported_at']),
  SyncEntity('plan_state', ['version_id', 'start_day_key', 'instance_id', 'pauses_json', 'revision_from', 'revision_mapping', 'advance_days']),
  SyncEntity('todo_state', ['version_id', 'day', 'todo_id', 'done', 'done_at', 'instance_id', 'task_id']),
  SyncEntity('acceptance', ['version_id', 'day', 'task_id', 'summary', 'accepted_at', 'instance_id']),
  SyncEntity('postpone', ['day_key', 'created_at', 'instance_id']),
  SyncEntity('coding_session', ['task_id', 'day', 'day_key', 'started_at', 'ended_at', 'minutes', 'instance_id']),
  SyncEntity('code_submission', ['task_id', 'day', 'day_key', 'language', 'code', 'review_text', 'card_ids_json', 'status', 'created_at', 'instance_id']),
  SyncEntity('algorithm_record', ['version_id', 'day', 'title', 'done', 'minutes', 'note', 'done_at', 'day_key', 'instance_id', 'task_id']),
  SyncEntity('interview_record', ['version_id', 'day', 'topic', 'result', 'score', 'note', 'held_at', 'instance_id', 'task_id']),
  SyncEntity('study_time', ['day_key', 'category', 'minutes', 'created_at', 'instance_id', 'task_id']),
  SyncEntity('deck', ['name', 'description', 'sort_order', 'created_at']),
  SyncEntity('card', ['deck_id', 'front', 'back', 'tags_json', 'sort_order', 'source', 'batch_day_key', 'created_at']),
  SyncEntity('review_state', [
    'streak', 'interval_days', 'due_at_ms', 'learning_remaining', 'learning_day_key', //
    'last_reviewed_at_ms', 'total_reviews', 'lapse_count',
    'fsrs_state', 'fsrs_stability', 'fsrs_difficulty', 'fsrs_step', 'fsrs_reps', //
    'fsrs_elapsed_days', 'fsrs_scheduled_days',
  ]),
  SyncEntity('review_session', ['scope_type', 'deck_id', 'logical_day_key', 'status', 'started_at_ms']),
  SyncEntity('review_log', [
    'session_id', 'card_id', 'action_token', 'rating', 'phase', 'prev_streak', 'new_streak', //
    'prev_learning_remaining', 'new_learning_remaining', 'scheduled_due_at_ms', 'is_practice',
    'reviewed_at_ms', 'schedule_applied',
    'fsrs_state_before', 'fsrs_stability_before', 'fsrs_difficulty_before', //
    'fsrs_stability_after', 'fsrs_difficulty_after', 'fsrs_elapsed_days', 'fsrs_scheduled_days',
  ]),
  SyncEntity('card_batch', ['day_key', 'card_ids_json', 'status', 'created_at', 'instance_id', 'route_version_id', 'route_revision', 'plan_state_version', 'task_id', 'instance_revision', 'carried_from']),
];

final Map<String, SyncEntity> kSyncEntityByName = {for (final e in kSyncEntities) e.name: e};

/// 待同步操作。
class OutboxOp {
  const OutboxOp({
    required this.seq,
    required this.opId,
    required this.entity,
    required this.recordId,
    required this.kind,
    required this.payload,
    required this.state,
    required this.baseVersion,
    this.predecessorId,
    this.groupId,
  });

  final int seq;
  final String opId;
  final String entity;
  final String recordId;

  /// `upsert`、`delete` 或 `review`（答题：日志 + 排程状态）。
  final String kind;
  final Map<String, Object?> payload;

  /// `pending` 待发送、`inflight` 等待回执、`conflict` 等待处理、`oversize` 超限、`upgrade` 等待升级。
  final String state;
  final int baseVersion;
  final String? predecessorId;
  final String? groupId;

  /// 用于基础版本串联和冲突阻塞的记录键。答题操作串联在对应卡片的排程状态上。
  String get chainKey => kind == 'review' ? 'review_state/${payload['card_id']}' : '$entity/$recordId';
}

/// 本地学习库。与文档库 `fldoc.db` 分开，沿用 `sqlite3` 直连与 `schema_meta` 迁移写法。
class LearningDatabase {
  LearningDatabase._(this.db);

  final Database db;

  static const int schemaVersion = 6;

  static const _instanceColumns = {
    'plan_state': ['instance_id', 'pauses_json', 'revision_from', 'revision_mapping'],
    'todo_state': ['instance_id', 'task_id'],
    'acceptance': ['instance_id'],
    'postpone': ['instance_id'],
    'coding_session': ['instance_id'],
    'code_submission': ['instance_id'],
    'algorithm_record': ['instance_id', 'task_id'],
    'interview_record': ['instance_id', 'task_id'],
    'study_time': ['instance_id', 'task_id'],
    'card_batch': ['instance_id', 'route_version_id', 'route_revision', 'plan_state_version', 'task_id', 'instance_revision', 'carried_from'],
  };

  /// V4 升级为 FSRS 排程模型时新增的可空列；仅增量添加，不破坏历史记录与同步游标。
  static const _fsrsColumns = {
    'review_state': [
      'fsrs_state',
      'fsrs_stability',
      'fsrs_difficulty',
      'fsrs_step',
      'fsrs_reps',
      'fsrs_elapsed_days',
      'fsrs_scheduled_days',
    ],
    'review_log': [
      'fsrs_state_before',
      'fsrs_stability_before',
      'fsrs_difficulty_before',
      'fsrs_stability_after',
      'fsrs_difficulty_after',
      'fsrs_elapsed_days',
      'fsrs_scheduled_days',
    ],
  };

  /// V6 支持在设置中手动开启下一天（提前学习）时新增的可空列；仅增量添加，不破坏历史数据。
  static const _advanceColumns = {
    'plan_state': ['advance_days'],
  };

  static LearningDatabase open(String path) => LearningDatabase._(sqlite3.open(path)).._migrate(wal: true);

  static LearningDatabase inMemory() => LearningDatabase._(sqlite3.openInMemory()).._migrate(wal: false);

  final _changes = StreamController<Set<String>>.broadcast(sync: false);
  final _pending = <String>{};
  int _txDepth = 0;

  /// 提交后发出受影响的实体名集合。
  Stream<Set<String>> get changes => _changes.stream;

  void _migrate({required bool wal}) {
    if (wal) {
      db.execute('PRAGMA journal_mode=WAL;');
      db.execute('PRAGMA synchronous=NORMAL;');
    }
    db.execute('PRAGMA busy_timeout=5000;');
    db.execute('CREATE TABLE IF NOT EXISTS schema_meta (key TEXT PRIMARY KEY, value TEXT);');
    final rs = db.select("SELECT value FROM schema_meta WHERE key='schema_version'");
    final current = rs.isEmpty ? 0 : int.tryParse(rs.first['value'] as String? ?? '') ?? 0;
    if (current >= schemaVersion) return;
    transaction(() {
      if (current < 1) {
        final buf = StringBuffer();
        for (final e in kSyncEntities) {
          buf.writeln('CREATE TABLE IF NOT EXISTS ${e.name} (id TEXT PRIMARY KEY, '
              '${e.columns.join(', ')}, '
              'server_version INTEGER NOT NULL DEFAULT 0, deleted INTEGER NOT NULL DEFAULT 0, updated_at INTEGER);');
        }
        buf.writeln('''
CREATE INDEX IF NOT EXISTS idx_todo_day ON todo_state(version_id, day);
CREATE INDEX IF NOT EXISTS idx_card_deck ON card(deck_id, sort_order);
CREATE INDEX IF NOT EXISTS idx_card_batch_day ON card(batch_day_key);
CREATE INDEX IF NOT EXISTS idx_review_due ON review_state(due_at_ms);
CREATE UNIQUE INDEX IF NOT EXISTS uq_review_log_token ON review_log(action_token);
CREATE INDEX IF NOT EXISTS idx_review_log_card ON review_log(card_id, reviewed_at_ms);
CREATE TABLE IF NOT EXISTS sync_meta (key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE IF NOT EXISTS sync_outbox (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  op_id TEXT NOT NULL UNIQUE,
  entity TEXT NOT NULL, record_id TEXT NOT NULL,
  kind TEXT NOT NULL, payload TEXT NOT NULL,
  state TEXT NOT NULL DEFAULT 'pending',
  created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_outbox_record ON sync_outbox(entity, record_id);
CREATE TABLE IF NOT EXISTS sync_conflict (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  entity TEXT NOT NULL, record_id TEXT NOT NULL,
  local_json TEXT, server_json TEXT, server_version INTEGER NOT NULL,
  message TEXT, source TEXT NOT NULL DEFAULT 'sync', created_at INTEGER NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS uq_conflict_record ON sync_conflict(entity, record_id);
''');
        db.execute(buf.toString());
      }
      // 只增加可空列；不改写旧主键、版本、游标、待同步操作或冲突数据。
      for (final entry in _instanceColumns.entries) {
        final entity = entry.key;
        if (!_tableExists(entity)) continue;
        final existing = db.select('PRAGMA table_info($entity)').map((r) => r['name']).toSet();
        for (final column in entry.value) {
          if (!existing.contains(column)) db.execute('ALTER TABLE $entity ADD COLUMN $column');
        }
        db.execute('CREATE INDEX IF NOT EXISTS idx_${entity}_instance ON $entity(instance_id)');
      }
      for (final entry in _fsrsColumns.entries) {
        final entity = entry.key;
        if (!_tableExists(entity)) continue;
        final existing = db.select('PRAGMA table_info($entity)').map((r) => r['name']).toSet();
        for (final column in entry.value) {
          if (!existing.contains(column)) db.execute('ALTER TABLE $entity ADD COLUMN $column');
        }
      }
      for (final entry in _advanceColumns.entries) {
        final entity = entry.key;
        if (!_tableExists(entity)) continue;
        final existing = db.select('PRAGMA table_info($entity)').map((r) => r['name']).toSet();
        for (final column in entry.value) {
          if (!existing.contains(column)) db.execute('ALTER TABLE $entity ADD COLUMN $column');
        }
      }
      if (current < 5) _migrateOutbox();
      db.execute(
        "INSERT OR REPLACE INTO schema_meta(key, value) VALUES('schema_version', ?)",
        [schemaVersion.toString()],
      );
    });
  }

  void _migrateOutbox() {
    db.execute('''
ALTER TABLE sync_outbox ADD COLUMN base_version INTEGER NOT NULL DEFAULT 0;
ALTER TABLE sync_outbox ADD COLUMN predecessor_id TEXT;
ALTER TABLE sync_outbox ADD COLUMN group_id TEXT;
ALTER TABLE sync_outbox ADD COLUMN chain_key TEXT NOT NULL DEFAULT '';
CREATE INDEX idx_outbox_chain ON sync_outbox(chain_key, seq);
CREATE INDEX idx_outbox_group ON sync_outbox(group_id) WHERE group_id IS NOT NULL;
CREATE INDEX idx_outbox_prev ON sync_outbox(predecessor_id) WHERE predecessor_id IS NOT NULL;
ALTER TABLE sync_conflict ADD COLUMN group_id TEXT;
DROP INDEX IF EXISTS uq_conflict_record;
CREATE UNIQUE INDEX uq_conflict_record ON sync_conflict(entity, record_id, source);
''');
    // 旧队列保持原有 op_id 和顺序。历史操作没有单独保存版本，按迁移时已知的远端基线恢复。
    final last = <String, String>{};
    for (final row in db.select('SELECT * FROM sync_outbox ORDER BY seq')) {
      final op = _readOp(row);
      final entity = op.kind == 'review' ? 'review_state' : op.entity;
      final id = op.kind == 'review' ? op.payload['card_id'] as String : op.recordId;
      final base = serverVersionOf(entity, id);
      db.execute('UPDATE sync_outbox SET chain_key=?, base_version=?, predecessor_id=? WHERE seq=?',
          [op.chainKey, base, last[op.chainKey], op.seq]);
      last[op.chainKey] = op.opId;
    }
  }

  String? _revisionGroup;

  /// 路线版本、继承记录、修订映射与活跃指针必须一起提交。
  void revisionTransaction(void Function() body) {
    if (_revisionGroup != null) throw StateError('不能嵌套路线修订');
    _revisionGroup = newId('revision');
    try {
      transaction(body);
    } finally {
      _revisionGroup = null;
    }
  }

  // ---- 事务与变更通知 ----

  /// 在一个本地事务中执行 [body]；嵌套调用合并到外层事务。异常时整体回滚。
  T transaction<T>(T Function() body) {
    if (_txDepth > 0) {
      _txDepth++;
      try {
        return body();
      } finally {
        _txDepth--;
      }
    }
    db.execute('BEGIN IMMEDIATE');
    _txDepth = 1;
    try {
      final r = body();
      db.execute('COMMIT');
      _txDepth = 0;
      _flushChanges();
      return r;
    } catch (_) {
      _txDepth = 0;
      try {
        db.execute('ROLLBACK');
      } catch (_) {}
      _pending.clear();
      rethrow;
    }
  }

  void markChanged(String entity) {
    _pending.add(entity);
    if (_txDepth == 0) _flushChanges();
  }

  void _flushChanges() {
    if (_pending.isEmpty) return;
    final s = Set<String>.of(_pending);
    _pending.clear();
    if (!_changes.isClosed) _changes.add(s);
  }

  // ---- 通用记录读写 ----

  /// 读取一条未删除记录（同步表的业务列 + id + server_version）。
  Map<String, Object?>? getRecord(String entity, String id, {bool includeDeleted = false}) {
    _entity(entity);
    final rs = db.select(
      'SELECT * FROM $entity WHERE id=?${includeDeleted ? '' : ' AND deleted=0'}',
      [id],
    );
    return rs.isEmpty ? null : Map<String, Object?>.of(rs.first);
  }

  List<Map<String, Object?>> queryRecords(String entity, {String where = '1=1', List<Object?> args = const [], String? orderBy}) {
    _entity(entity);
    final rs = db.select(
      'SELECT * FROM $entity WHERE deleted=0 AND ($where)${orderBy == null ? '' : ' ORDER BY $orderBy'}',
      args,
    );
    return [for (final r in rs) Map<String, Object?>.of(r)];
  }

  /// 写入（插入或覆盖）业务记录，并在同一事务里登记待同步操作。
  void upsertRecord(String entity, Map<String, Object?> row, {bool enqueue = true}) {
    final e = _entity(entity);
    final id = row['id'] as String;
    transaction(() {
      final existing = db.select('SELECT server_version FROM $entity WHERE id=?', [id]);
      final sv = existing.isEmpty ? 0 : existing.first['server_version'] as int;
      final values = <Object?>[id, for (final c in e.columns) _sqlValue(row[c]), sv, 0, _nowMs()];
      db.execute(_upsertSql(e), values);
      if (enqueue) enqueueOp(entity: entity, recordId: id, kind: 'upsert', payload: recordPayload(entity, id)!);
      markChanged(entity);
    });
  }

  /// 软删除（可同步的删除标记）。
  void deleteRecord(String entity, String id, {bool enqueue = true}) {
    _entity(entity);
    transaction(() {
      db.execute('UPDATE $entity SET deleted=1, updated_at=? WHERE id=?', [_nowMs(), id]);
      if (enqueue) enqueueOp(entity: entity, recordId: id, kind: 'delete', payload: const {});
      markChanged(entity);
    });
  }

  /// 记录的同步载荷（业务列）。
  Map<String, Object?>? recordPayload(String entity, String id) {
    final e = _entity(entity);
    final r = getRecord(entity, id, includeDeleted: true);
    if (r == null) return null;
    bool isOptionalAdded(String col) =>
        (_instanceColumns[entity]?.contains(col) ?? false) ||
        (_fsrsColumns[entity]?.contains(col) ?? false) ||
        (_advanceColumns[entity]?.contains(col) ?? false);
    return {
      for (final c in e.columns)
        if (r[c] != null || !isOptionalAdded(c)) c: r[c],
    };
  }

  bool _tableExists(String name) =>
      db.select("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", [name]).isNotEmpty;

  /// 应用服务端版本（拉取或回执），不登记待同步操作。
  void applyServerRecord(String entity, String id, int version, bool deleted, Map<String, Object?>? data) {
    final e = kSyncEntityByName[entity];
    if (e == null) return; // 未知实体：新版本服务端扩展的数据，旧客户端忽略
    transaction(() {
      if (deleted && data == null) {
        db.execute(
          'UPDATE $entity SET deleted=1, server_version=?, updated_at=? WHERE id=?',
          [version, _nowMs(), id],
        );
      } else {
        final d = data ?? const {};
        final values = <Object?>[id, for (final c in e.columns) _sqlValue(d[c]), version, deleted ? 1 : 0, _nowMs()];
        db.execute(_upsertSql(e), values);
      }
      markChanged(entity);
    });
  }

  void setServerVersion(String entity, String id, int version) {
    if (!kSyncEntityByName.containsKey(entity)) return;
    db.execute('UPDATE $entity SET server_version=? WHERE id=?', [version, id]);
  }

  int serverVersionOf(String entity, String id) {
    _entity(entity);
    final rs = db.select('SELECT server_version FROM $entity WHERE id=?', [id]);
    return rs.isEmpty ? 0 : rs.first['server_version'] as int;
  }

  // ---- 待同步队列 ----

  /// 登记待同步操作。同一记录尚未发送的操作合并为最新内容（不会合并已发送未确认的操作，以免破坏幂等）。
  void enqueueOp({required String entity, required String recordId, required String kind, required Map<String, Object?> payload}) {
    final json = jsonEncode(payload);
    final baseEntity = kind == 'review' ? 'review_state' : entity;
    final baseId = kind == 'review' ? payload['card_id'] as String : recordId;
    final key = '$baseEntity/$baseId';
    final prior = db.select('SELECT * FROM sync_outbox WHERE chain_key=? ORDER BY seq DESC LIMIT 1', [key]).firstOrNull;
    // 不把新修订合并进上一组，也不覆盖已经发出的请求。
    if (kind != 'review' && prior != null && prior['kind'] != 'review' &&
        prior['group_id'] == _revisionGroup && (prior['state'] == 'pending' || prior['state'] == 'oversize')) {
      // 413 明确拒绝了整个请求，允许直接缩短过大的内容后重新提交。
      db.execute("UPDATE sync_outbox SET kind=?, payload=?, state='pending' WHERE seq=?", [kind, json, prior['seq']]);
    } else {
      db.execute(
        'INSERT INTO sync_outbox(op_id,entity,record_id,kind,payload,state,created_at,base_version,predecessor_id,group_id,chain_key) '
        'VALUES(?,?,?,?,?,?,?,?,?,?,?)',
        [newId('op'), entity, recordId, kind, json, 'pending', _nowMs(), serverVersionOf(baseEntity, baseId),
          prior?['op_id'], _revisionGroup, key],
      );
    }
    markChanged('sync_outbox');
  }

  static OutboxOp _readOp(Row r) => OutboxOp(
    seq: r['seq'] as int,
    opId: r['op_id'] as String,
    entity: r['entity'] as String,
    recordId: r['record_id'] as String,
    kind: r['kind'] as String,
    payload: (jsonDecode(r['payload'] as String) as Map).cast<String, Object?>(),
    state: r['state'] as String,
    baseVersion: r['base_version'] as int,
    predecessorId: r['predecessor_id'] as String?,
    groupId: r['group_id'] as String?,
  );

  List<OutboxOp> outbox({int limit = 200, Set<String> states = const {'pending', 'inflight'}}) => db.select(
    'SELECT * FROM sync_outbox WHERE state IN (${states.map((_) => '?').join(',')}) ORDER BY seq LIMIT ?',
    [...states, limit],
  ).map(_readOp).toList();

  /// 在限量前排除已阻塞链，以及任何依赖这些链的修订。原子组独占一个请求。
  List<OutboxOp> readyBatch({int limit = 100}) {
    final rows = db.select('''
WITH RECURSIVE blocked(chain_key) AS (
  SELECT chain_key FROM sync_outbox WHERE state NOT IN ('pending','inflight')
  UNION
  SELECT member.chain_key FROM blocked
    JOIN sync_outbox held ON held.chain_key = blocked.chain_key AND held.group_id IS NOT NULL
    JOIN sync_outbox member ON member.group_id = held.group_id
)
SELECT * FROM sync_outbox WHERE chain_key NOT IN (SELECT chain_key FROM blocked)
ORDER BY seq LIMIT ?
''', [limit]);
    if (rows.isEmpty) return [];
    final group = rows.first['group_id'];
    if (group == null) return rows.takeWhile((row) => row['group_id'] == null).map(_readOp).toList();
    return db.select('SELECT * FROM sync_outbox WHERE group_id=? ORDER BY seq', [group]).map(_readOp).toList();
  }

  /// 只有自己的成功回执才可以推进后继操作的基线。已落后的答题分支永久只记历史。
  void acknowledge(OutboxOp op, int version) {
    db.execute('UPDATE sync_outbox SET base_version=?, predecessor_id=NULL WHERE predecessor_id=?',
        [version, op.opId]);
    removeOp(op.seq);
  }

  int outboxCount() => db.select("SELECT COUNT(*) AS n FROM sync_outbox WHERE state<>'conflict'").first['n'] as int;

  /// 某记录（按 chainKey）是否还有未确认或冲突中的本地操作。
  bool hasLocalOps(String entity, String recordId) {
    if (entity == 'review_state') {
      return db.select('SELECT 1 FROM sync_outbox WHERE chain_key=? LIMIT 1', ['$entity/$recordId']).isNotEmpty;
    }
    return db.select('SELECT 1 FROM sync_outbox WHERE entity=? AND record_id=? LIMIT 1', [entity, recordId]).isNotEmpty;
  }

  void markOpsInflight(Iterable<int> seqs) {
    for (final s in seqs) {
      db.execute("UPDATE sync_outbox SET state='inflight' WHERE seq=? AND state='pending'", [s]);
    }
  }

  void removeOp(int seq) {
    db.execute('DELETE FROM sync_outbox WHERE seq=?', [seq]);
    markChanged('sync_outbox');
  }

  void setOpState(int seq, String state) {
    db.execute('UPDATE sync_outbox SET state=? WHERE seq=?', [state, seq]);
    markChanged('sync_outbox');
  }

  // ---- 冲突 ----

  void recordConflict({
    required String entity,
    required String recordId,
    required Map<String, Object?>? local,
    required Map<String, Object?>? server,
    required int serverVersion,
    String? message,
    String source = 'sync',
    String? groupId,
  }) {
    db.execute(
      'INSERT OR REPLACE INTO sync_conflict(entity, record_id, local_json, server_json, server_version, message, source, created_at, group_id) '
      'VALUES(?,?,?,?,?,?,?,?,?)',
      [entity, recordId, jsonEncode(local), jsonEncode(server), serverVersion, message, source, _nowMs(), groupId],
    );
    markChanged('sync_conflict');
  }

  List<Map<String, Object?>> conflicts() =>
      [for (final r in db.select('SELECT * FROM sync_conflict ORDER BY id')) Map<String, Object?>.of(r)];

  void refreshSyncConflict(String entity, String recordId, int version, Map<String, Object?>? remote) {
    db.execute(
      "UPDATE sync_conflict SET server_json=?, server_version=? "
      "WHERE entity=? AND record_id=? AND source='sync' AND server_version<?",
      [jsonEncode(remote), version, entity, recordId, version],
    );
    if (db.updatedRows > 0) markChanged('sync_conflict');
  }

  void deleteConflict(String entity, String recordId, {String source = 'sync'}) {
    db.execute('DELETE FROM sync_conflict WHERE entity=? AND record_id=? AND source=?', [entity, recordId, source]);
    markChanged('sync_conflict');
  }

  // ---- 元数据 ----

  String? meta(String key) {
    final rs = db.select('SELECT value FROM sync_meta WHERE key=?', [key]);
    return rs.isEmpty ? null : rs.first['value'] as String?;
  }

  void setMeta(String key, String? value) {
    if (value == null) {
      db.execute('DELETE FROM sync_meta WHERE key=?', [key]);
    } else {
      db.execute('INSERT OR REPLACE INTO sync_meta(key, value) VALUES(?,?)', [key, value]);
    }
    markChanged('sync_meta');
  }

  /// 解除绑定：清空本地学习库和待同步队列。
  void wipeAll() {
    transaction(() {
      for (final e in kSyncEntities) {
        db.execute('DELETE FROM ${e.name}');
        markChanged(e.name);
      }
      db.execute('DELETE FROM sync_outbox');
      db.execute('DELETE FROM sync_conflict');
      db.execute('DELETE FROM sync_meta');
      markChanged('sync_outbox');
      markChanged('sync_meta');
    });
  }

  void close() {
    try {
      db.execute('PRAGMA wal_checkpoint(PASSIVE);');
    } catch (_) {}
    unawaited(_changes.close());
    db.close();
  }

  /// 按主键插入或更新。不用 `INSERT OR REPLACE`：它会在其他唯一约束（如 action_token）冲突时静默删除别的行。
  static String _upsertSql(SyncEntity e) {
    final cols = ['id', ...e.columns, 'server_version', 'deleted', 'updated_at'];
    return 'INSERT INTO ${e.name} (${cols.join(', ')}) VALUES (${List.filled(cols.length, '?').join(', ')}) '
        'ON CONFLICT(id) DO UPDATE SET ${cols.skip(1).map((c) => '$c=excluded.$c').join(', ')}';
  }

  SyncEntity _entity(String name) {
    final e = kSyncEntityByName[name];
    if (e == null) throw ArgumentError('未知同步实体: $name');
    return e;
  }
}

Object? _sqlValue(Object? v) => switch (v) {
      bool b => b ? 1 : 0,
      Map() || List() => jsonEncode(v),
      _ => v,
    };

int _nowMs() => DateTime.now().millisecondsSinceEpoch;

final _rand = Random.secure();

/// 生成全局唯一 ID（时间戳 + 随机数），用于记录 ID、操作 ID 和答题标记。
String newId(String prefix) {
  final t = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
  final r = List.generate(10, (_) => _rand.nextInt(36).toRadixString(36)).join();
  return '$prefix-$t$r';
}
