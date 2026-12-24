import 'dart:convert';

import '../../core/learning_database.dart';
import '../../core/learning_day.dart';
import 'plan_import.dart';
import 'postpone_rules.dart';
import 'route_revision.dart';

/// 学习实例；`plan_state/current` 是唯一的活跃指针。
class PlanSelection {
  const PlanSelection({
    required this.versionId,
    required this.startDayKey,
    required this.instanceId,
    this.pauses = const [],
    this.advanceDays = 0,
  });
  final String versionId;
  final int startDayKey;
  final String instanceId;
  final List<PauseInterval> pauses;
  final int advanceDays;

  bool get isLegacy => instanceId == 'legacy-$versionId';
  bool get paused => pauses.any((p) => p.end == null);
}

class LearningRuleException implements Exception {
  LearningRuleException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 学习数据仓库：每个操作在一个本地事务里写业务记录并登记待同步操作。
class LearningRepository {
  LearningRepository(this.db, {DateTime Function()? now}) : _now = now ?? DateTime.now;

  final LearningDatabase db;
  final DateTime Function() _now;

  final Map<String, PlanVersion> _planCache = {};

  int get todayKey => learningDayKey(_now());

  // ---- 路线 ----

  /// 导入路线 Markdown，校验通过后保存原文和解析结果。同一内容重复导入复用同一版本。
  PlanVersion importPlan(String markdown, {int? expectedDays}) {
    final plan = parsePlanMarkdown(markdown, expectedDays: expectedDays);
    final existing = db.getRecord('plan_version', plan.id);
    if (existing == null) {
      db.upsertRecord('plan_version', {
        'id': plan.id,
        'title': plan.title,
        'source_md': markdown,
        'parsed_json': plan.parsedJson(),
        'is_sample': plan.isSample ? 1 : 0,
        'imported_at': _now().millisecondsSinceEpoch,
      });
    }
    _planCache[plan.id] = plan;
    return plan;
  }

  PlanVersion? planVersion(String id) {
    final cached = _planCache[id];
    if (cached != null) return cached;
    final r = db.getRecord('plan_version', id);
    if (r == null) return null;
    final plan = PlanVersion.fromParsedJson(id, r['parsed_json'] as String, r['source_md'] as String? ?? '');
    _planCache[id] = plan;
    return plan;
  }

  List<({String id, String title, bool isSample})> planVersions() => [
        for (final r in db.queryRecords('plan_version', orderBy: 'imported_at DESC'))
          (id: r['id'] as String, title: r['title'] as String, isSample: (r['is_sample'] as int? ?? 0) == 1),
      ];

  PlanSelection? selection() {
    final r = db.getRecord('plan_state', 'current');
    final version = r?['version_id'];
    final start = r?['start_day_key'];
    if (version is! String || start is! int) return null;
    final id = r?['instance_id'];
    if (id is String) {
      final active = _readInstance(db.getRecord('plan_state', id));
      return active?.versionId == version ? active : null;
    }
    // V1 只保存当前开始日。旧任务仍按版本归入确定性的历史实例，不改原记录或待发送操作。
    return _readInstance(db.getRecord('plan_state', 'legacy-$version')) ??
        PlanSelection(versionId: version, startDayKey: start, instanceId: 'legacy-$version');
  }

  PlanSelection? _readInstance(Map<String, Object?>? r) {
    if (r == null || r['id'] == 'current' || r['version_id'] is! String || r['start_day_key'] is! int) return null;
    final raw = r['pauses_json'];
    final pauses = <PauseInterval>[];
    if (raw is String) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final p in decoded) {
            if (p is Map && p['start'] is int && (p['end'] == null || p['end'] is int)) {
              pauses.add((start: p['start'] as int, end: p['end'] as int?));
            }
          }
        }
      } on FormatException {
        // 不合法的远端暂停数据不能阻止查看其余学习记录。
      }
    }
    final rawAdvance = r['advance_days'];
    final advanceDays = rawAdvance is int && rawAdvance > 0 ? rawAdvance : 0;
    return PlanSelection(
      versionId: r['version_id'] as String,
      startDayKey: r['start_day_key'] as int,
      instanceId: r['id'] as String,
      pauses: pauses,
      advanceDays: advanceDays,
    );
  }

  List<PlanSelection> routeInstances(String versionId) {
    final active = selection();
    return [
      if (active != null && active.versionId == versionId) active,
      for (final r in db.queryRecords('plan_state', where: "id<>'current' AND revision_from IS NULL AND version_id=?", args: [versionId], orderBy: 'updated_at DESC, id'))
        if (r['id'] != active?.instanceId) ?_readInstance(r),
    ];
  }

  bool hasLegacyProgress(String versionId) {
    const legacyEntities = ['todo_state', 'acceptance', 'algorithm_record', 'interview_record'];
    return legacyEntities.any((e) => db.queryRecords(e, where: 'version_id=? AND instance_id IS NULL', args: [versionId]).isNotEmpty) ||
        ['coding_session', 'code_submission'].any((e) => _activityRows(e, instance: _legacySelection(versionId)).isNotEmpty);
  }

  bool routeHasProgress(String versionId) => hasLegacyProgress(versionId) || routeInstances(versionId).any((i) =>
      ['todo_state', 'acceptance', 'algorithm_record', 'interview_record', 'postpone', 'coding_session', 'code_submission', 'study_time']
          .any((e) => db.queryRecords(e, where: 'instance_id=?', args: [i.instanceId]).isNotEmpty));

  PlanSelection _legacySelection(String versionId) => PlanSelection(versionId: versionId, startDayKey: todayKey, instanceId: 'legacy-$versionId');

  /// 普通选择优先续学；明确要求新开始时生成独立实例，不重写历史。
  void selectPlan(String versionId, int startDayKey, {bool startNew = false, String? instanceId}) {
    if (planVersion(versionId) == null) throw LearningRuleException('路线版本不存在');
    _validateStartDay(startDayKey);
    db.transaction(() {
      final previous = selection();
      final options = routeInstances(versionId);
      final legacy = _legacySelection(versionId);
      final chosen = instanceId != null
          ? options.where((i) => i.instanceId == instanceId).firstOrNull ??
              (instanceId == legacy.instanceId && hasLegacyProgress(versionId) ? legacy : null)
          : (startNew ? null : options.firstOrNull);
      if (instanceId != null && chosen == null) throw LearningRuleException('学习实例不存在');
      final next = chosen ?? PlanSelection(
        versionId: versionId,
        startDayKey: startDayKey,
        instanceId: !startNew && hasLegacyProgress(versionId) ? legacy.instanceId : newId('instance'),
      );
      if (previous != null && previous.instanceId != next.instanceId && !previous.paused) {
        _saveInstance(previous, [...previous.pauses, (start: todayKey, end: null)]);
      }
      _activate(next, resume: previous?.instanceId != next.instanceId);
    });
  }

  void updateStartDay(String instanceId, int startDayKey) {
    _validateStartDay(startDayKey);
    db.transaction(() {
      final active = selection();
      if (active == null || active.instanceId != instanceId) throw LearningRuleException('当前路线已切换');
      _activate(PlanSelection(
        versionId: active.versionId,
        startDayKey: startDayKey,
        instanceId: active.instanceId,
        pauses: active.pauses,
        advanceDays: active.advanceDays,
      ));
    });
  }

  /// 在设置中手动开启下一天（提前学习）。前置条件为当前到期任务全部完成验收。
  int advanceNextDay() {
    return db.transaction(() {
      final active = selection();
      final p = progress();
      if (active == null || p == null) throw LearningRuleException('尚未选择路线');
      final check = p.checkAdvanceNextDay();
      if (!check.allowed) throw LearningRuleException(check.reason!);
      final next = PlanSelection(
        versionId: active.versionId,
        startDayKey: active.startDayKey,
        instanceId: active.instanceId,
        pauses: active.pauses,
        advanceDays: active.advanceDays + 1,
      );
      _saveInstance(next, next.pauses);
      _savePointer(next);
      return check.nextDay!;
    });
  }

  void setPaused(bool paused) {
    db.transaction(() {
      final active = selection();
      if (active == null) throw LearningRuleException('尚未选择路线');
      if (active.paused == paused) return;
      if (!paused) {
        _activate(active, resume: true);
      } else {
        _saveInstance(active, [...active.pauses, (start: todayKey, end: null)]);
        _savePointer(active);
      }
    });
  }

  void _validateStartDay(int key) {
    if (key < 10000101 || key > 99991231 || learningDayKey(learningDayStartOfKey(key)) != key) {
      throw LearningRuleException('路线开始日无效');
    }
  }

  void _activate(PlanSelection next, {bool resume = false}) {
    _saveInstance(next, [
      for (final p in next.pauses)
        if (!resume || p.end != null) p else (start: p.start, end: todayKey < p.start ? p.start : todayKey),
    ]);
    _savePointer(next);
  }

  void _savePointer(PlanSelection i) {
    final prior = db.getRecord('plan_state', 'current');
    if (prior?['instance_id'] == i.instanceId && prior?['start_day_key'] == i.startDayKey && prior?['version_id'] == i.versionId) return;
    db.upsertRecord('plan_state', {'id': 'current', 'instance_id': i.instanceId, 'version_id': i.versionId, 'start_day_key': i.startDayKey});
  }

  void _saveInstance(PlanSelection i, List<PauseInterval> pauses) {
    final prior = db.getRecord('plan_state', i.instanceId);
    final encoded = jsonEncode([for (final p in pauses) {'start': p.start, 'end': p.end}]);
    final advance = i.advanceDays > 0 ? i.advanceDays : null;
    if (prior?['version_id'] == i.versionId &&
        prior?['start_day_key'] == i.startDayKey &&
        prior?['pauses_json'] == encoded &&
        prior?['advance_days'] == advance) {
      return;
    }
    db.upsertRecord('plan_state', {
      'id': i.instanceId,
      'version_id': i.versionId,
      'start_day_key': i.startDayKey,
      'pauses_json': encoded,
      'advance_days': advance,
    });
  }

  void applyRevision(RouteRevisionPreview preview, String instanceId, Set<int> approvedChanges) {
    db.revisionTransaction(() {
      final source = selection();
      if (source == null || source.instanceId != instanceId || source.versionId != preview.old.id) {
        throw LearningRuleException('当前路线已变更，请重新预览修订');
      }
      if (preview.old.id == preview.next.id) return;
      if (routeInstances(preview.next.id).any((i) => i.instanceId == instanceId)) {
        throw LearningRuleException('当前实例已使用此版本');
      }
      final next = importPlan(preview.next.sourceMarkdown);
      final links = <String, int>{};
      for (final entry in preview.matches.entries) {
        final target = next.dayAt(entry.key)!;
        final prior = preview.old.dayAt(entry.value)!;
        if (preview.changed.contains(target.day) && !approvedChanges.contains(target.day)) continue;
        links[prior.taskId] = target.day;
        final allTodos = _scopedRows('todo_state', source, day: prior.day);
        final oldByContent = <String, List<PlanTodo>>{};
        for (final todo in prior.todos) {
          oldByContent.putIfAbsent(RouteRevisionPreview.todoKey(todo), () => []).add(todo);
        }
        for (final todo in target.todos) {
          final key = RouteRevisionPreview.todoKey(todo);
          final candidates = oldByContent[key];
          if (candidates?.length != 1 || target.todos.where((t) => RouteRevisionPreview.todoKey(t) == key).length != 1) continue;
          final row = allTodos.where((row) => row['todo_id'] == candidates!.single.id).lastOrNull;
          if (row == null) continue;
          db.upsertRecord('todo_state', {...row, 'id': '$instanceId:${todo.id}', 'instance_id': instanceId,
            'version_id': next.id, 'task_id': target.taskId, 'todo_id': todo.id, 'day': target.day});
        }
        for (final entity in ['acceptance', 'algorithm_record', 'interview_record']) {
          if (entity == 'algorithm_record' && prior.algorithm != target.algorithm) continue;
          if (entity == 'interview_record' && prior.interview != target.interview) continue;
          final row = _scopedRows(entity, source, day: prior.day).lastOrNull;
          if (row == null) continue;
          final id = switch (entity) {
            'algorithm_record' => 'alg-$instanceId-${target.taskId}',
            'interview_record' => 'iv-$instanceId-${target.taskId}',
            _ => '$instanceId:${target.taskId}',
          };
          db.upsertRecord(entity, {...row, 'id': id, 'instance_id': instanceId,
            'version_id': next.id, 'task_id': target.taskId, 'day': target.day});
        }
      }
      db.upsertRecord('plan_state', {
        'id': 'revision-$instanceId-${next.id}', 'instance_id': instanceId,
        'version_id': next.id, 'start_day_key': source.startDayKey,
        'revision_from': source.versionId, 'revision_mapping': jsonEncode(links),
      });
      _activate(PlanSelection(versionId: next.id, startDayKey: source.startDayKey,
        instanceId: instanceId, pauses: source.pauses, advanceDays: source.advanceDays));
    });
  }

  // ---- 进度 ----

  PlanSelection _readScope(String versionId) => routeInstances(versionId).firstOrNull ?? _legacySelection(versionId);

  List<Map<String, Object?>> _scopedRows(String entity, PlanSelection scope, {int? day}) => db.queryRecords(
    entity,
    where: 'version_id=? AND (instance_id=?${scope.isLegacy ? ' OR instance_id IS NULL' : ''})${day == null ? '' : ' AND day=?'}',
    args: [scope.versionId, scope.instanceId, ?day],
    // 老行排在前，让实例中的新状态覆盖同一任务的旧状态。
    orderBy: 'day, instance_id, updated_at, id',
  );

  Set<int> acceptedDays(String versionId) => {for (final r in acceptances(versionId)) r['day'] as int};

  List<Map<String, Object?>> acceptances(String versionId) => _scopedRows('acceptance', _readScope(versionId));

  List<({String title, int day, String summary})> revisionAcceptances() {
    final active = selection();
    if (active == null) return const [];
    final versions = db.queryRecords('plan_state', where: 'instance_id=? AND revision_from IS NOT NULL', args: [active.instanceId])
        .map((row) => row['revision_from'] as String).toSet();
    return [
      for (final version in versions)
        if (version != active.versionId)
          for (final row in _scopedRows('acceptance', PlanSelection(versionId: version, startDayKey: active.startDayKey, instanceId: active.instanceId)))
            (title: planVersion(version)?.dayAt(row['day'] as int)?.title ?? version,
              day: row['day'] as int, summary: row['summary'] as String? ?? ''),
    ];
  }

  List<Map<String, Object?>> _postpones(PlanSelection sel) {
    final legacyPointer = db.getRecord('plan_state', 'current')?['instance_id'] == null && selection()?.instanceId == sel.instanceId;
    return db.queryRecords('postpone', where: legacyPointer ? 'instance_id IS NULL' : 'instance_id=?',
        args: legacyPointer ? const [] : [sel.instanceId], orderBy: 'day_key');
  }

  int get unassignedPostpones => db.queryRecords('postpone', where: 'instance_id IS NULL').length;

  List<int> postponeDayKeys() {
    final sel = selection();
    return sel == null ? const [] : [for (final r in _postpones(sel)) r['day_key'] as int];
  }

  LearningProgress? progress() {
    final sel = selection();
    if (sel == null) return null;
    final plan = planVersion(sel.versionId);
    if (plan == null) return null;
    return computeProgress(
      totalDays: plan.totalDays,
      startDayKey: sel.startDayKey,
      todayKey: todayKey,
      postponeDayKeys: [for (final r in _postpones(sel)) r['day_key'] as int],
      acceptedDays: {for (final r in _scopedRows('acceptance', sel)) r['day'] as int},
      pauses: sel.pauses,
      advanceDays: sel.advanceDays,
    );
  }

  // ---- Todo ----

  Map<String, bool> todoStates(String versionId, int day) => {
        for (final r in _scopedRows('todo_state', _readScope(versionId), day: day))
          r['todo_id'] as String: (r['done'] as int? ?? 0) == 1,
      };

  void setTodo(String versionId, int day, String todoId, bool done) {
    final sel = _writableRoute(versionId, day);
    db.upsertRecord('todo_state', {
      'id': sel == null ? todoId : '${sel.instanceId}:$todoId',
      'instance_id': sel?.instanceId,
      'task_id': sel == null ? null : planVersion(versionId)?.dayAt(day)?.taskId,
      'version_id': versionId,
      'day': day,
      'todo_id': todoId,
      'done': done ? 1 : 0,
      'done_at': done ? _now().millisecondsSinceEpoch : null,
    });
  }

  // ---- 验收 ----

  /// 确认验收：只能验收实际任务，全部 Todo 勾完（[allTodosDone] 由调用方结合闪卡推导状态给出）。
  void accept({required String versionId, required int day, required String summary, required bool allTodosDone}) {
    final plan = planVersion(versionId);
    final p = progress();
    final sel = selection();
    if (plan == null || p == null || sel?.versionId != versionId) throw LearningRuleException('尚未选择路线');
    if (p.paused) throw LearningRuleException('请先恢复路线');
    if (!p.canAccept(day)) {
      throw LearningRuleException(day > p.plannedDay ? '后续课程只能预览，不能提前验收' : '只能验收当前任务');
    }
    if (!allTodosDone) throw LearningRuleException('还有未完成的 Todo');
    if (summary.trim().isEmpty) throw LearningRuleException('请填写结果摘要');
    final task = plan.dayAt(day)!;
    db.upsertRecord('acceptance', {
      'id': '${sel!.instanceId}:${task.taskId}',
      'instance_id': sel.instanceId,
      'version_id': versionId,
      'day': day,
      'task_id': task.taskId,
      'summary': summary.trim(),
      'accepted_at': _now().millisecondsSinceEpoch,
    });
  }

  // ---- 推迟 ----

  void postponeToday() {
    db.transaction(() {
      final p = progress();
      final sel = selection();
      if (p == null || sel == null) throw LearningRuleException('尚未选择路线');
      final check = p.checkPostpone();
      if (!check.allowed) throw LearningRuleException(check.reason!);
      final key = p.todayKey;
      final legacyPointer = db.getRecord('plan_state', 'current')?['instance_id'] == null;
      final instance = legacyPointer ? null : sel.instanceId;
      db.upsertRecord('postpone', {'id': postponeId(key, instanceId: instance), 'instance_id': instance,
        'day_key': key, 'created_at': _now().millisecondsSinceEpoch});
    });
  }

  void undoPostpone() {
    final key = todayKey;
    final sel = selection();
    final row = sel == null ? null : _postpones(sel).where((r) => r['day_key'] == key).firstOrNull;
    if (row == null) throw LearningRuleException('今天没有推迟记录');
    db.deleteRecord('postpone', row['id'] as String);
  }

  static String postponeId(int dayKey, {String? instanceId}) => 'pp-$dayKey${instanceId == null ? '' : ':$instanceId'}';

  PlanSelection? _writableRoute(String versionId, int day) {
    final sel = selection();
    if (sel == null) return null; // 兼容无活跃路线的旧记录写入。
    if (sel.versionId != versionId) throw LearningRuleException('当前路线已切换');
    final p = progress();
    if (p?.paused == true) throw LearningRuleException('请先恢复路线');
    if (p != null && day > p.plannedDay) throw LearningRuleException('后续课程只能预览，不能提前学习');
    return sel;
  }

  // ---- 编码、算法、面试、用时 ----

  void addCodingSession({required String taskId, required int day, required DateTime start, required DateTime end, PlanSelection? owner, int? activeSeconds}) {
    final scope = owner ?? selection();
    final elapsed = activeSeconds ?? end.difference(start).inSeconds;
    final minutes = elapsed > 0 && elapsed < 60 ? 1 : (elapsed / 60).round();
    db.upsertRecord('coding_session', {
      'id': newId('cs'),
      'instance_id': scope?.instanceId,
      'task_id': taskId,
      'day': day,
      'day_key': learningDayKey(start),
      'started_at': start.millisecondsSinceEpoch,
      'ended_at': end.millisecondsSinceEpoch,
      'minutes': minutes,
    });
  }

  int codingMinutes(int dayKey) => _sumMinutes(_activityRows('coding_session', instance: selection(), where: 'day_key=?', args: [dayKey]));

  List<Map<String, Object?>> codingSessions() => _activityRows('coding_session', instance: selection(), orderBy: 'started_at DESC');

  String addCodeSubmission({required String taskId, required int day, required String language, required String code}) {
    final id = newId('sub');
    db.upsertRecord('code_submission', {
      'id': id,
      'instance_id': selection()?.instanceId,
      'task_id': taskId,
      'day': day,
      'day_key': todayKey,
      'language': language,
      'code': code,
      'review_text': null,
      'card_ids_json': '[]',
      'status': 'pending',
      'created_at': _now().millisecondsSinceEpoch,
    });
    return id;
  }

  void updateCodeSubmission(String id, {required String status, String? reviewText, List<String>? cardIds}) {
    final r = db.getRecord('code_submission', id);
    if (r == null) return;
    db.upsertRecord('code_submission', {
      ...r,
      'status': status,
      'review_text': reviewText ?? r['review_text'],
      'card_ids_json': cardIds ?? r['card_ids_json'],
    });
  }

  List<Map<String, Object?>> codeSubmissions() => _activityRows('code_submission', instance: selection(), orderBy: 'created_at DESC');

  Map<int, Map<String, Object?>> algorithmRecords(String versionId) => {
        for (final r in _scopedRows('algorithm_record', _readScope(versionId))) r['day'] as int: r,
      };

  void setAlgorithmDone(String versionId, PlanDay day, {required bool done, int minutes = 0, String note = ''}) {
    if (day.algorithm == null) throw LearningRuleException('Day ${day.day} 没有算法安排');
    final sel = _writableRoute(versionId, day.day);
    db.upsertRecord('algorithm_record', {
      'id': 'alg-${sel?.instanceId ?? versionId}-${day.taskId}',
      'instance_id': sel?.instanceId,
      'task_id': day.taskId,
      'version_id': versionId,
      'day': day.day,
      'title': day.algorithm,
      'done': done ? 1 : 0,
      'minutes': minutes,
      'note': note,
      'done_at': done ? _now().millisecondsSinceEpoch : null,
      'day_key': todayKey,
    });
  }

  int algorithmMinutes(int dayKey) {
    final sel = selection();
    if (sel == null) return _sumMinutes(db.queryRecords('algorithm_record', where: 'done=1 AND day_key=?', args: [dayKey]));
    return _sumMinutes(algorithmRecords(sel.versionId).values.where((r) => r['done'] == 1 && r['day_key'] == dayKey));
  }

  Map<int, Map<String, Object?>> interviewRecords(String versionId) => {
        for (final r in _scopedRows('interview_record', _readScope(versionId))) r['day'] as int: r,
      };

  /// 登记模拟面试结果（面试由专人线下辅助，应用只登记）。
  void recordInterview(String versionId, PlanDay day, {required String result, int? score, String note = ''}) {
    final sel = _writableRoute(versionId, day.day);
    db.upsertRecord('interview_record', {
      'id': 'iv-${sel?.instanceId ?? versionId}-${day.taskId}',
      'instance_id': sel?.instanceId,
      'task_id': day.taskId,
      'version_id': versionId,
      'day': day.day,
      'topic': day.interview,
      'result': result,
      'score': score,
      'note': note,
      'held_at': _now().millisecondsSinceEpoch,
    });
  }

  void addStudyTime(String category, int minutes) {
    if (minutes <= 0) return;
    final sel = selection();
    final day = progress()?.actualDay;
    db.upsertRecord('study_time', {
      'id': newId('st'),
      'instance_id': sel?.instanceId,
      'task_id': sel == null || day == null ? null : planVersion(sel.versionId)?.dayAt(day)?.taskId,
      'day_key': todayKey,
      'category': category,
      'minutes': minutes,
      'created_at': _now().millisecondsSinceEpoch,
    });
  }

  int studyMinutes(int dayKey, {String? category}) {
    final sel = selection();
    final legacyPointer = db.getRecord('plan_state', 'current')?['instance_id'] == null;
    final scoped = sel == null ? '' : (legacyPointer ? ' AND (instance_id=? OR instance_id IS NULL)' : ' AND instance_id=?');
    return _sumMinutes(db.queryRecords(
      'study_time',
      where: 'day_key=?${category == null ? '' : ' AND category=?'}$scoped',
      args: [dayKey, ?category, ?sel?.instanceId],
    ));
  }

  List<Map<String, Object?>> _activityRows(String entity, {required PlanSelection? instance,
    String where = '1=1', List<Object?> args = const [], String? orderBy}) {
    if (instance == null) return db.queryRecords(entity, where: where, args: args, orderBy: orderBy);
    final legacy = instance.isLegacy;
    final tasks = legacy ? planVersion(instance.versionId)?.days.map((d) => d.taskId).toSet() : null;
    return db.queryRecords(entity,
      where: '($where) AND (instance_id=?${legacy ? ' OR instance_id IS NULL' : ''})',
      args: [...args, instance.instanceId], orderBy: orderBy,
    ).where((r) => r['instance_id'] != null || (tasks?.contains(r['task_id']) ?? false)).toList();
  }

  int _sumMinutes(Iterable<Map<String, Object?>> rows) => rows.fold(0, (s, r) => s + (r['minutes'] as int? ?? 0));
}
