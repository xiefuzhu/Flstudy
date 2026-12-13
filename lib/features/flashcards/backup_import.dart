import 'dart:convert';

import '../../core/learning_database.dart';
import '../../core/learning_day.dart';
import 'models.dart';

const String kBackupFormat = 'mc00flash-backup';
const int kBackupMaxVersion = 1;

class BackupFormatException implements Exception {
  BackupFormatException(this.errors);
  final List<String> errors;
  @override
  String toString() => '备份文件无效：\n${errors.take(20).join('\n')}';
}

/// 单条待导入记录。
class _Item {
  _Item(this.entity, this.id, this.row);
  final String entity;
  final String id;
  final Map<String, Object?> row;
}

/// 导入冲突：同 ID 不同内容，保留目标端现有数据，列出待处理。
class BackupConflict {
  const BackupConflict(this.entity, this.id, this.local, this.incoming);
  final String entity;
  final String id;
  final Map<String, Object?> local;
  final Map<String, Object?> incoming;
}

/// 导入预览：数量、将新增的记录、重复（相同内容可跳过）和冲突。
class BackupImportPlan {
  BackupImportPlan._(this.counts, this._items, this._toInsert, this.duplicates, this.conflicts, this.recomputedLearningKeys);

  /// 备份内各实体数量。
  final Map<String, int> counts;
  final List<_Item> _items;
  final List<_Item> _toInsert;

  /// 相同 ID 且内容相同的记录数（重复导入时跳过）。
  final int duplicates;
  final List<BackupConflict> conflicts;

  /// 按上海学习日重算后 `learningDayKey` 或当日计数发生变化的学习中卡片数。
  final int recomputedLearningKeys;

  int get newRecords => _toInsert.length;

  Map<String, int> get newByEntity {
    final m = <String, int>{};
    for (final i in _toInsert) {
      m[i.entity] = (m[i.entity] ?? 0) + 1;
    }
    return m;
  }
}

class BackupImportResult {
  const BackupImportResult({required this.inserted, required this.duplicates, required this.conflicts});
  final int inserted;
  final int duplicates;
  final int conflicts;
}

/// 解析并校验 mc00Flash 完整备份，生成导入预览。不写库。
BackupImportPlan planBackupImport(LearningDatabase db, String jsonText) {
  final errors = <String>[];
  Object? decoded;
  try {
    decoded = jsonDecode(jsonText);
  } on FormatException catch (e) {
    throw BackupFormatException(['JSON 解析失败：${e.message}']);
  }
  if (decoded is! Map) throw BackupFormatException(['顶层应为对象']);
  final doc = decoded.cast<String, Object?>();
  if (doc['format'] != kBackupFormat) errors.add('format 应为 $kBackupFormat');
  final version = doc['version'];
  if (version is! int || version < 1 || version > kBackupMaxVersion) errors.add('不支持的备份版本：$version');
  List<Map<String, Object?>> list(String key) {
    final v = doc[key];
    if (v is! List) {
      errors.add('缺少 $key 数组');
      return const [];
    }
    final out = <Map<String, Object?>>[];
    for (var i = 0; i < v.length; i++) {
      final e = v[i];
      if (e is Map) {
        out.add(e.cast<String, Object?>());
      } else {
        errors.add('$key[$i] 不是对象');
      }
    }
    return out;
  }

  final decks = list('decks');
  final cards = list('cards');
  final states = list('reviewStates');
  final sessions = list('sessions');
  final logs = list('logs');
  if (errors.isNotEmpty) throw BackupFormatException(errors);

  T? req<T>(Map<String, Object?> m, String key, String where) {
    final v = m[key];
    if (v is T) return v;
    errors.add('$where 缺少或类型错误：$key');
    return null;
  }

  T? opt<T>(Map<String, Object?> m, String key, String where) {
    final v = m[key];
    if (v == null || v is T) return v as T?;
    errors.add('$where 字段类型错误：$key');
    return null;
  }

  Set<String> ids(List<Map<String, Object?>> rows, String key, String name) {
    final s = <String>{};
    for (var i = 0; i < rows.length; i++) {
      final id = req<String>(rows[i], key, '$name[$i]');
      if (id == null) continue;
      if (!s.add(id)) errors.add('$name 重复 ID：$id');
    }
    return s;
  }

  final deckIds = ids(decks, 'id', 'decks');
  final cardIds = ids(cards, 'id', 'cards');
  ids(states, 'cardId', 'reviewStates');
  final sessionIds = ids(sessions, 'id', 'sessions');
  ids(logs, 'id', 'logs');
  final tokens = <String>{};

  final items = <_Item>[];
  for (var i = 0; i < decks.length; i++) {
    final d = decks[i];
    final w = 'decks[$i]';
    final id = req<String>(d, 'id', w);
    final name = req<String>(d, 'name', w);
    final created = req<int>(d, 'createdAtMs', w);
    if (id == null || name == null || created == null) continue;
    items.add(_Item('deck', id, {
      'name': name,
      'description': opt<String>(d, 'description', w) ?? '',
      'sort_order': opt<int>(d, 'sortOrder', w) ?? 0,
      'created_at': created,
    }));
  }
  for (var i = 0; i < cards.length; i++) {
    final c = cards[i];
    final w = 'cards[$i]';
    final id = req<String>(c, 'id', w);
    final deckId = req<String>(c, 'deckId', w);
    final front = req<String>(c, 'front', w);
    final back = req<String>(c, 'back', w);
    final created = req<int>(c, 'createdAtMs', w);
    final tags = opt<String>(c, 'tagsJson', w) ?? '[]';
    if (id == null || deckId == null || front == null || back == null || created == null) continue;
    if (!deckIds.contains(deckId)) errors.add('$w 引用了不存在的卡组：$deckId');
    try {
      if (jsonDecode(tags) is! List) errors.add('$w tagsJson 不是数组');
    } on FormatException {
      errors.add('$w tagsJson 格式错误');
    }
    items.add(_Item('card', id, {
      'deck_id': deckId,
      'front': front,
      'back': back,
      'tags_json': tags,
      'sort_order': opt<int>(c, 'sortOrder', w) ?? 0,
      'source': 'import',
      'batch_day_key': null,
      'created_at': created,
    }));
  }
  // 按卡片分组的历史，用于按上海学习日重放学习中卡片的当日计数。
  final logsByCard = <String, List<Map<String, Object?>>>{};
  for (var i = 0; i < logs.length; i++) {
    final l = logs[i];
    final w = 'logs[$i]';
    final id = req<String>(l, 'id', w);
    final sessionId = req<String>(l, 'sessionId', w);
    final cardId = req<String>(l, 'cardId', w);
    final token = req<String>(l, 'actionToken', w);
    final rating = req<String>(l, 'rating', w);
    final phase = req<String>(l, 'phase', w);
    final at = req<int>(l, 'reviewedAtMs', w);
    if ([id, sessionId, cardId, token, rating, phase, at].contains(null)) continue;
    if (!cardIds.contains(cardId)) errors.add('$w 引用了不存在的卡片：$cardId');
    if (!sessionIds.contains(sessionId)) errors.add('$w 引用了不存在的会话：$sessionId');
    if (!tokens.add(token!)) errors.add('$w actionToken 重复：$token');
    if (Rating.tryParse(rating) == null) errors.add('$w rating 无效：$rating');
    logsByCard.putIfAbsent(cardId!, () => []).add(l);
    items.add(_Item('review_log', id!, {
      'session_id': sessionId,
      'card_id': cardId,
      'action_token': token,
      'rating': rating,
      'phase': phase,
      'prev_streak': opt<int>(l, 'prevStreak', w) ?? 0,
      'new_streak': opt<int>(l, 'newStreak', w) ?? 0,
      'prev_learning_remaining': opt<int>(l, 'prevLearningRemaining', w) ?? 0,
      'new_learning_remaining': opt<int>(l, 'newLearningRemaining', w) ?? 0,
      'scheduled_due_at_ms': opt<int>(l, 'scheduledDueAtMs', w),
      'is_practice': (l['isPractice'] == true || l['isPractice'] == 1) ? 1 : 0,
      'reviewed_at_ms': at,
      'schedule_applied': 1,
    }));
  }
  var recomputed = 0;
  for (var i = 0; i < states.length; i++) {
    final s = states[i];
    final w = 'reviewStates[$i]';
    final cardId = req<String>(s, 'cardId', w);
    final due = req<int>(s, 'dueAtMs', w);
    final last = req<int>(s, 'lastReviewedAtMs', w);
    if (cardId == null || due == null || last == null) continue;
    if (!cardIds.contains(cardId)) errors.add('$w 引用了不存在的卡片：$cardId');
    var remaining = opt<int>(s, 'learningRemaining', w) ?? 0;
    final oldKey = opt<int>(s, 'learningDayKey', w);
    int? newKey;
    if (remaining > 0) {
      newKey = learningDayKey(DateTime.fromMillisecondsSinceEpoch(last));
      final replayed = _replayLearningRemaining(logsByCard[cardId] ?? const [], newKey);
      if (replayed != null) remaining = replayed;
      if (newKey != oldKey || remaining != (s['learningRemaining'] as int? ?? 0)) recomputed++;
    }
    items.add(_Item('review_state', cardId, {
      'streak': opt<int>(s, 'streak', w) ?? 0,
      'interval_days': opt<int>(s, 'intervalDays', w) ?? 0,
      'due_at_ms': due, // 原样保留绝对到期时间
      'learning_remaining': remaining,
      'learning_day_key': newKey,
      'last_reviewed_at_ms': last,
      'total_reviews': opt<int>(s, 'totalReviews', w) ?? 0,
      'lapse_count': opt<int>(s, 'lapseCount', w) ?? 0,
    }));
  }
  for (var i = 0; i < sessions.length; i++) {
    final s = sessions[i];
    final w = 'sessions[$i]';
    final id = req<String>(s, 'id', w);
    final started = req<int>(s, 'startedAtMs', w);
    if (id == null || started == null) continue;
    final deckId = opt<String>(s, 'deckId', w);
    if (deckId != null && !deckIds.contains(deckId)) errors.add('$w 引用了不存在的卡组：$deckId');
    items.add(_Item('review_session', id, {
      'scope_type': opt<String>(s, 'scopeType', w) ?? 'deck',
      'deck_id': deckId,
      'logical_day_key': learningDayKey(DateTime.fromMillisecondsSinceEpoch(started)),
      'status': s['status'] == 'active' ? 'imported' : (opt<String>(s, 'status', w) ?? 'completed'),
      'started_at_ms': started,
    }));
  }
  if (errors.isNotEmpty) throw BackupFormatException(errors);

  // 依赖顺序：卡组 → 卡片 → 复习状态 → 会话 → 历史，补传时卡片和复习状态在同一批。
  const order = ['deck', 'card', 'review_state', 'review_session', 'review_log'];
  items.sort((a, b) => order.indexOf(a.entity).compareTo(order.indexOf(b.entity)));

  final toInsert = <_Item>[];
  final conflicts = <BackupConflict>[];
  var dup = 0;
  for (final it in items) {
    final existing = db.recordPayload(it.entity, it.id);
    if (existing == null) {
      toInsert.add(it);
      continue;
    }
    if (_sameContent(existing, it.row)) {
      dup++;
    } else {
      conflicts.add(BackupConflict(it.entity, it.id, existing, it.row));
    }
  }
  return BackupImportPlan._(
    {
      'decks': decks.length,
      'cards': cards.length,
      'reviewStates': states.length,
      'sessions': sessions.length,
      'logs': logs.length,
    },
    items,
    toInsert,
    dup,
    conflicts,
    recomputed,
  );
}

/// 确认导入：一个本地事务写入新记录并登记待同步；失败整体回滚。冲突项保留目标端数据并登记待处理。
BackupImportResult commitBackupImport(LearningDatabase db, BackupImportPlan plan) {
  return db.transaction(() {
    var inserted = 0;
    var duplicates = 0;
    var conflicts = 0;
    // 预览与确认之间可能收到远端推送。事务内对所有项重新判重，避免覆盖新增或已删除的记录。
    for (final it in plan._items) {
      final record = db.getRecord(it.entity, it.id, includeDeleted: true);
      if (record == null) {
        db.upsertRecord(it.entity, {'id': it.id, ...it.row});
        inserted++;
        continue;
      }
      final local = record['deleted'] == 1 ? null : db.recordPayload(it.entity, it.id);
      if (local != null && _sameContent(local, it.row)) {
        duplicates++;
        continue;
      }
      conflicts++;
      db.recordConflict(
        entity: it.entity,
        recordId: it.id,
        local: local,
        server: it.row,
        serverVersion: record['server_version'] as int,
        message: '备份导入：同 ID 内容不同，已保留本机数据',
        source: 'import',
      );
    }
    return BackupImportResult(inserted: inserted, duplicates: duplicates, conflicts: conflicts);
  });
}

bool _sameContent(Map<String, Object?> a, Map<String, Object?> b) {
  for (final k in b.keys) {
    final av = a[k];
    final bv = b[k];
    if (av == bv) continue;
    if (av is num && bv is num && av == bv) continue;
    if (av is bool || bv is bool) {
      if ((av == true || av == 1) == (bv == true || bv == 1)) continue;
    }
    return false;
  }
  return true;
}

/// 按上海学习日重放 [dayKey] 当天的非抽背答题，得到学习中卡片的剩余次数。
/// 跨过换日点的学习中卡片按规则回到 4 次，所以从当天第一条答题开始以 4 次计。
int? _replayLearningRemaining(List<Map<String, Object?>> logs, int dayKey) {
  final day = [
    for (final l in logs)
      if (l['isPractice'] != true && l['isPractice'] != 1 &&
          learningDayKey(DateTime.fromMillisecondsSinceEpoch(l['reviewedAtMs'] as int)) == dayKey)
        l,
  ]..sort((a, b) => (a['reviewedAtMs'] as int).compareTo(b['reviewedAtMs'] as int));
  if (day.isEmpty) return null;
  var remaining = kDailyLearningReps;
  var learning = false;
  for (final l in day) {
    final remembered = l['rating'] == 'remembered';
    final phase = l['phase'];
    if (phase == 'review' && !learning) {
      if (remembered) continue; // 复习通过不进入学习
      learning = true;
      remaining = kDailyLearningReps;
      continue;
    }
    learning = true;
    if (remembered) {
      remaining -= 1;
      if (remaining <= 0) {
        learning = false;
        remaining = kDailyLearningReps;
      }
    } else {
      remaining = kDailyLearningReps;
    }
  }
  return learning ? remaining : null;
}
