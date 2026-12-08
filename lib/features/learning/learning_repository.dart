import '../../core/learning_database.dart';
import '../../core/learning_day.dart';
import 'plan_import.dart';
import 'postpone_rules.dart';

/// 当前路线选择（同步记录 `plan_state/current`）。
class PlanSelection {
  const PlanSelection({required this.versionId, required this.startDayKey});
  final String versionId;
  final int startDayKey;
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
  PlanVersion importPlan(String markdown, {int? expectedDays = kPlanTotalDays}) {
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
    if (r == null || r['version_id'] == null) return null;
    return PlanSelection(versionId: r['version_id'] as String, startDayKey: r['start_day_key'] as int);
  }

  /// 选择路线和开始日。
  void selectPlan(String versionId, int startDayKey) {
    if (planVersion(versionId) == null) throw LearningRuleException('路线版本不存在');
    db.upsertRecord('plan_state', {'id': 'current', 'version_id': versionId, 'start_day_key': startDayKey});
  }

  // ---- 进度 ----

  Set<int> acceptedDays(String versionId) => {
        for (final r in db.queryRecords('acceptance', where: 'version_id=?', args: [versionId])) r['day'] as int,
      };

  List<Map<String, Object?>> acceptances(String versionId) =>
      db.queryRecords('acceptance', where: 'version_id=?', args: [versionId], orderBy: 'day');

  List<int> postponeDayKeys() => [for (final r in db.queryRecords('postpone', orderBy: 'day_key')) r['day_key'] as int];

  LearningProgress? progress() {
    final sel = selection();
    if (sel == null) return null;
    final plan = planVersion(sel.versionId);
    if (plan == null) return null;
    return computeProgress(
      totalDays: plan.totalDays,
      startDayKey: sel.startDayKey,
      todayKey: todayKey,
      postponeDayKeys: postponeDayKeys(),
      acceptedDays: acceptedDays(sel.versionId),
    );
  }

  // ---- Todo ----

  Map<String, bool> todoStates(String versionId, int day) => {
        for (final r in db.queryRecords('todo_state', where: 'version_id=? AND day=?', args: [versionId, day]))
          r['todo_id'] as String: (r['done'] as int? ?? 0) == 1,
      };

  void setTodo(String versionId, int day, String todoId, bool done) {
    final p = progress();
    // 允许修改已到期范围内的 Todo；后续课程只能预览。
    if (p != null && day > p.plannedDay) throw LearningRuleException('后续课程只能预览，不能提前学习');
    db.upsertRecord('todo_state', {
      'id': todoId,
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
    if (plan == null || p == null) throw LearningRuleException('尚未选择路线');
    if (!p.canAccept(day)) {
      throw LearningRuleException(day > p.plannedDay ? '后续课程只能预览，不能提前验收' : '只能验收当前任务');
    }
    if (!allTodosDone) throw LearningRuleException('还有未完成的 Todo');
    if (summary.trim().isEmpty) throw LearningRuleException('请填写结果摘要');
    final task = plan.dayAt(day)!;
    db.upsertRecord('acceptance', {
      'id': task.taskId,
      'version_id': versionId,
      'day': day,
      'task_id': task.taskId,
      'summary': summary.trim(),
      'accepted_at': _now().millisecondsSinceEpoch,
    });
  }

  // ---- 推迟 ----

  void postponeToday() {
    final p = progress();
    if (p == null) throw LearningRuleException('尚未选择路线');
    final check = p.checkPostpone();
    if (!check.allowed) throw LearningRuleException(check.reason!);
    final key = todayKey;
    db.upsertRecord('postpone', {'id': postponeId(key), 'day_key': key, 'created_at': _now().millisecondsSinceEpoch});
  }

  void undoPostpone() {
    final key = todayKey;
    final r = db.getRecord('postpone', postponeId(key));
    if (r == null) throw LearningRuleException('今天没有推迟记录');
    if (!canUndoPostpone(postponeDayKey: key, todayKey: todayKey)) throw LearningRuleException('只能在当天换日前撤销');
    db.deleteRecord('postpone', postponeId(key));
  }

  static String postponeId(int dayKey) => 'pp-$dayKey';

  // ---- 编码、算法、面试、用时 ----

  void addCodingSession({required String taskId, required int day, required DateTime start, required DateTime end}) {
    final minutes = (end.difference(start).inSeconds / 60).round();
    db.upsertRecord('coding_session', {
      'id': newId('cs'),
      'task_id': taskId,
      'day': day,
      'day_key': learningDayKey(start),
      'started_at': start.millisecondsSinceEpoch,
      'ended_at': end.millisecondsSinceEpoch,
      'minutes': minutes,
    });
  }

  int codingMinutes(int dayKey) => _sumMinutes('coding_session', dayKey);

  List<Map<String, Object?>> codingSessions() => db.queryRecords('coding_session', orderBy: 'started_at DESC');

  String addCodeSubmission({required String taskId, required int day, required String language, required String code}) {
    final id = newId('sub');
    db.upsertRecord('code_submission', {
      'id': id,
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
      'card_ids_json': ?cardIds,
    });
  }

  List<Map<String, Object?>> codeSubmissions() => db.queryRecords('code_submission', orderBy: 'created_at DESC');

  Map<int, Map<String, Object?>> algorithmRecords(String versionId) => {
        for (final r in db.queryRecords('algorithm_record', where: 'version_id=?', args: [versionId])) r['day'] as int: r,
      };

  void setAlgorithmDone(String versionId, PlanDay day, {required bool done, int minutes = 0, String note = ''}) {
    if (day.algorithm == null) throw LearningRuleException('Day ${day.day} 没有算法安排');
    final p = progress();
    if (p != null && day.day > p.plannedDay) throw LearningRuleException('后续算法训练只能预览');
    db.upsertRecord('algorithm_record', {
      'id': 'alg-$versionId-d${day.day}',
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
    final rs = db.queryRecords('algorithm_record', where: 'done=1 AND day_key=?', args: [dayKey]);
    return rs.fold(0, (s, r) => s + (r['minutes'] as int? ?? 0));
  }

  Map<int, Map<String, Object?>> interviewRecords(String versionId) => {
        for (final r in db.queryRecords('interview_record', where: 'version_id=?', args: [versionId])) r['day'] as int: r,
      };

  /// 登记模拟面试结果（面试由专人线下辅助，应用只登记）。
  void recordInterview(String versionId, PlanDay day, {required String result, int? score, String note = ''}) {
    db.upsertRecord('interview_record', {
      'id': 'iv-$versionId-d${day.day}',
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
    db.upsertRecord('study_time', {
      'id': newId('st'),
      'day_key': todayKey,
      'category': category,
      'minutes': minutes,
      'created_at': _now().millisecondsSinceEpoch,
    });
  }

  int studyMinutes(int dayKey, {String? category}) {
    final rs = db.queryRecords(
      'study_time',
      where: category == null ? 'day_key=?' : 'day_key=? AND category=?',
      args: [dayKey, ?category],
    );
    return rs.fold(0, (s, r) => s + (r['minutes'] as int? ?? 0));
  }

  int _sumMinutes(String entity, int dayKey) {
    final rs = db.queryRecords(entity, where: 'day_key=?', args: [dayKey]);
    return rs.fold(0, (s, r) => s + (r['minutes'] as int? ?? 0));
  }
}
